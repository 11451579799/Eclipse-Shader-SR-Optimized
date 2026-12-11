#include "/lib/settings.glsl"
#include "/lib/res_params.glsl"

uniform float viewWidth;
uniform float viewHeight;
uniform int frameCounter;
uniform mat4 gbufferProjectionInverse;

#define ECLIPSE_RTGI_FILTER
#include "/lib/rtgi_buffers.glsl"

layout(local_size_x = 8, local_size_y = 8) in;

#ifdef ECLIPSE_RTGI_ACTIVE

const vec2 workGroupsRender = vec2(0.33333334, 0.33333334);
uniform mat4 gbufferModelView;
uniform mat4 gbufferProjection;

vec4 rtgiFilterSurface(ivec2 tile, bool evenFrame) {
	return evenFrame ? imageLoad(rtgiSurface0, tile) : imageLoad(rtgiSurface1, tile);
}

vec4 rtgiFilterHistory(ivec2 tile, bool evenFrame) {
	return imageLoad(rtgiHistory, rtgiDiffuseHistoryPixel(tile, evenFrame, false, imageSize(rtgiHistory)));
}

struct RtgiFilterGuide {
	ivec2 renderSize;
	ivec2 tileSize;
	ivec2 pixel;
	vec3 normal;
	vec2 slope;
	float depth;
	float tolerance;
	bool evenFrame;
	bool samplesWorldSky;
};

float rtgiFilterTap(RtgiFilterGuide guide, ivec2 tile, out vec4 light, out float historyConfidence) {
	light = vec4(0.0);
	historyConfidence = 0.0;
	if (!rtgiContains(tile, guide.tileSize)) return 0.0;
	vec4 geometry = rtgiFilterSurface(tile, guide.evenFrame);
	if (geometry.w <= 0.0 || abs(geometry.w - guide.depth) > 0.10 + guide.depth * 0.16
		|| (geometry.z < 0.0) != guide.samplesWorldSky) return 0.0;
	vec2 offset = vec2(rtgiTilePixel(tile, guide.renderSize) - guide.pixel);
	float planeWeight = 1.0 - rtgiDepthError(guide.depth, geometry.w, guide.slope, offset) / guide.tolerance;
	float normalWeight = dot(guide.normal, rtgiDecodeNormal(geometry.xy));
	if (planeWeight <= 0.0 || normalWeight < 0.90) return 0.0;

	light = rtgiFilterHistory(tile, guide.evenFrame);
	historyConfidence = smoothstep(2.0, 10.0, abs(geometry.z));
	return planeWeight * planeWeight * normalWeight;
}

void main() {
	ivec2 renderSize = rtgiRenderSize();
	ivec2 tileSize = rtgiTileSize(renderSize);
	ivec2 tile = ivec2(gl_GlobalInvocationID.xy);
	if (!rtgiContains(tile, tileSize)) return;

	bool evenFrame = rtgiEvenFrame();
	vec4 surface = rtgiFilterSurface(tile, evenFrame);
	#ifdef ECLIPSE_RTGI_SOFT_SHADOWS
		// The top half stores indirect RGB and contact occlusion. The bottom
		// half exposes the current direct estimate to hardware interpolation.
		ivec2 directSlot = rtgiHistoryPixel(tile, evenFrame, textureSize(texRtgiDirect, 0));
		vec4 direct = surface.w > 0.0 ? rtgiUnpackDirect(texelFetch(texRtgiDirect, directSlot, 0)) : vec4(0.0);
		imageStore(rtgiDenoised, tile + ivec2(0, imageSize(rtgiDenoised).y / 2), direct);
	#endif
	if (surface.w <= 0.0) {
		imageStore(rtgiLight, tile, vec4(0.0));
		return;
	}

	vec4 center = rtgiFilterHistory(tile, evenFrame);
	vec3 normal = rtgiDecodeNormal(surface.xy);
	ivec2 pixel = rtgiTilePixel(tile, renderSize);
	vec2 viewport = rtgiViewportSize();
	vec2 uv = (vec2(pixel) + 0.5 - rtgiJitterPixels()) / viewport;
	vec3 direction = (gbufferProjectionInverse * vec4(uv * 2.0 - 1.0, 0.0, 1.0)).xyz;
	vec2 slope = rtgiDepthSlope(direction * (-surface.w / direction.z),
		mat3(gbufferModelView) * normal, viewport, gbufferProjection);
	RtgiFilterGuide guide = RtgiFilterGuide(renderSize, tileSize, pixel, normal, slope,
		surface.w, rtgiDepthTolerance(surface.w), evenFrame, surface.z < 0.0);
	float sampleCount = abs(surface.z);
	const ivec2 offsets[8] = ivec2[8](ivec2(1, 0), ivec2(-1, 0), ivec2(0, 1), ivec2(0, -1),
		ivec2(1, 1), ivec2(1, -1), ivec2(-1, 1), ivec2(-1, -1));
	vec3 neighbors[8];
	float weights[8];
	float lumas[8];
	vec3 topLuminance = vec3(0.0);
	int accepted = 0;
	float rebuildWeight = 1.0 - smoothstep(1.0, 7.0, sampleCount);
	float contactTotal = 2.0 * center.a;
	float contactWeight = 2.0;
	for (int i = 0; i < 8; ++i) {
		vec4 light;
		float confidence;
		float weight = rtgiFilterTap(guide, tile + offsets[i], light, confidence) * (i < 4 ? 0.75 : 0.5);
		contactTotal += light.a * weight;
		contactWeight += weight;
		neighbors[i] = light.rgb;
		// Newly revealed receivers borrow from stable neighbors on the same plane.
		weights[i] = weight * (1.0 + rebuildWeight * confidence);
		float luma = rtgiLuminance(light.rgb);
		lumas[i] = luma;
		if (weight > 0.12) {
			topLuminance = max(topLuminance, vec3(luma, min(luma, topLuminance.x), min(luma, topLuminance.y)));
			++accepted;
		}
	}

	// Bound lone bright samples in the reconstruction. Relax the bound as
	// repeated observations make a sample more reliable.
	float limit = accepted >= 6 ? 2.0 * topLuminance.z + 0.025 : 65504.0;
	float rebuild = guide.samplesWorldSky ? rtgiRebuildWeight(sampleCount) : 0.0;
	// With wider support, rare bright diffuse returns survive the local clamp.
	float clipStrength = (1.0 - smoothstep(3.0, 14.0, sampleCount)) * (1.0 - 0.45 * rebuild);
	center.rgb *= mix(1.0, min(1.0, limit / max(rtgiLuminance(center.rgb), 1e-5)), clipStrength);
	vec3 total = vec3(0.0);
	float totalWeight = 0.0;
	for (int i = 0; i < 8; ++i) {
		neighbors[i] *= mix(1.0, min(1.0, limit / max(lumas[i], 1e-5)), clipStrength);
		total += neighbors[i] * weights[i];
		totalWeight += weights[i];
	}
	// Contact only uses the local footprint.
	float contact = contactTotal / contactWeight;
	float centerWeight = mix(1.0, 1.65, smoothstep(1.0, 20.0, sampleCount));
	if (rebuild > 0.0) {
		// Accumulate continuous support on the receiving plane. The wide pass
		// finishes this footprint vertically, and the 3×3 already covers ±1.
		guide.tolerance = min(guide.tolerance, 0.035 + guide.depth * 0.007);
		for (int x = -rtgiRebuildRadius; x <= rtgiRebuildRadius; ++x) {
			if (abs(x) <= 1) continue;
			vec4 light;
			float confidence;
			float weight = rtgiFilterTap(guide, tile + ivec2(x, 0), light, confidence);
			weight *= rtgiRebuildKernel[abs(x)] * rebuild * (1.0 + rebuildWeight * confidence);
			light.rgb *= mix(1.0, min(1.0, limit / max(rtgiLuminance(light.rgb), 1e-5)), clipStrength);
			total += light.rgb * weight;
			totalWeight += weight;
		}
	}
	// The trace has finished reading last frame's source lighting. Reuse
	// this image until the opaque composite publishes the next frame's sources.
	imageStore(rtgiLight, tile, vec4((total + center.rgb * centerWeight) / (totalWeight + centerWeight), contact));
}

#else

const ivec3 workGroups = ivec3(0, 0, 0);
void main() {}

#endif
