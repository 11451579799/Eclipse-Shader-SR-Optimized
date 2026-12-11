#include "/lib/settings.glsl"
#include "/lib/SSBOs.glsl"

layout(local_size_x = 64) in;
const ivec3 workGroups = ivec3(1, 1, 1);

uniform sampler2D colortex5;
uniform float frameTime;
uniform int frameCounter;

shared uint histogram[64];
shared uint luminanceSum[64];
shared float rodLogSum[64];

void main() {
	uint lane = gl_LocalInvocationIndex;
	histogram[lane] = 0u;
	luminanceSum[lane] = 0u;
	barrier();

	// Meter the same linear HDR image the tone mapper reads, including when upscaled.
	ivec2 extent = textureSize(colortex5, 0);
	const vec3 luminanceWeights = vec3(0.2126, 0.7152, 0.0722);
	float rodLog = 0.0;
	for (uint i = lane; i < 768u; i += 64u) {
		vec2 cell = vec2(i % 32u, i / 32u);
		vec2 jitter = fract(vec2(0.75487765, 0.56984026) * float(i));
		vec2 uv = (cell + 0.15 + 0.7 * jitter) / vec2(32.0, 24.0);
		vec3 color = max(texelFetch(colortex5, ivec2(uv * vec2(extent)), 0).rgb, vec3(0.0));
		float ev = clamp(log2(max(dot(color, luminanceWeights), exp2(-16.0))), -16.0, 15.999);
		uint bin = uint((ev + 16.0) * 2.0);
		float radius = length(uv - 0.5);
		uint weight = 1u + uint(round(3.0 * (1.0 - smoothstep(0.08, 0.55, radius))));
		atomicAdd(histogram[bin], weight);
		atomicAdd(luminanceSum[bin], uint(round((ev + 16.0) * 512.0)) * weight);
		rodLog += log(clamp(dot(color, vec3(0.07, 0.22, 0.71)), 1e-8, 0.08));
	}
	rodLogSum[lane] = rodLog;
	barrier();
	if (lane != 0u) return;

	float total = 0.0;
	rodLog = 0.0;
	for (int i = 0; i < 64; ++i) {
		total += float(histogram[i]);
		rodLog += rodLogSum[i];
	}

	// Trim both tails so isolated emissives and very dark pixels cannot drive exposure.
	float lower = 0.10 * total;
	float upper = 0.90 * total;
	float cumulative = 0.0;
	float meteredEV = 0.0;
	float shadowEV = -16.0;
	float highlightEV = -16.0;
	for (int i = 0; i < 64; ++i) {
		float count = float(histogram[i]);
		if (count == 0.0) continue;
		float ev = float(luminanceSum[i]) / (count * 512.0) - 16.0;
		float next = cumulative + count;
		meteredEV += ev * max(0.0, min(next, upper) - max(cumulative, lower));
		if (cumulative < lower) shadowEV = ev;
		if (cumulative < upper) highlightEV = ev;
		cumulative = next;
	}
	float brightness = exp2(0.5 * meteredEV / (upper - lower));
	float dt = clamp(frameTime, 0.0, 0.25);
	bool reset = frameCounter < 2 || !(exposureSSBO > 0.0) || isinf(exposureSSBO);
	avgBrightnessSSBO = reset ? brightness : mix(avgBrightnessSSBO, brightness, 1.0 - exp(-3.0 * dt));
	float rodLuma = clamp(exp(rodLog / 768.0), 0.00003051757, 0.08);
	avgL2SSBO = reset ? rodLuma : mix(avgL2SSBO, rodLuma, 1.0 - exp(-0.9 * dt));

	#ifdef AUTO_EXPOSURE
		float target = (EXPOSURE_DARKENING * 0.35) / log(1.0 + brightness + EXPOSURE_BRIGHTENING * 0.05);
		// Let broad highlights pull exposure down by at most two thirds of a stop.
		float targetEV = log2(clamp(target, 1e-8, 8.0));
		targetEV -= clamp(highlightEV + targetEV - 0.75, 0.0, 0.67);
		targetEV += log2(EXPOSURE_MULTIPLIER);
		float contrast = AUTO_EXPOSURE_CONTRAST * smoothstep(0.6, 3.0, highlightEV - shadowEV);
		if (reset) {
			exposureSSBO = exp2(targetEV);
			exposureContrastSSBO = contrast;
		} else {
			float previousEV = log2(exposureSSBO);
			float rate = targetEV < previousEV ? 5.5 : 2.2;
			float blend = 1.0 - exp(-rate * dt * Exposure_Speed);
			exposureSSBO = exp2(mix(previousEV, targetEV, blend));
			exposureContrastSSBO = mix(exposureContrastSSBO, contrast, 1.0 - exp(-2.5 * dt * Exposure_Speed));
		}
		rodExposureDepthSSBO.x = max(0.012 / log2(avgL2SSBO + 1.002) - 0.1, 0.0) * 1.2;
	#else
		exposureSSBO = Manual_exposure_value;
		exposureContrastSSBO = 0.0;
		rodExposureDepthSSBO.x = clamp(log(Manual_exposure_value * 2.0 + 1.0) - 0.1, 0.0, 2.0);
	#endif
}
