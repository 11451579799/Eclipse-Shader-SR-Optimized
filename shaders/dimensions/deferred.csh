#include "/lib/settings.glsl"
#include "/lib/SSBOs.glsl"
#include "/lib/res_params.glsl"

layout(local_size_x = 1) in;
const ivec3 workGroups = ivec3(1, 1, 1);

uniform float frameTime;
uniform float far;
uniform float near;
uniform sampler2D depthtex2;

void main() {
	float depth = texture(depthtex2, vec2(0.5) * RENDER_SCALE).r;
	float centerDepth = (2.0 * near) / (far + near - depth * (far - near));
	float previousDepth = sqrt(rodExposureDepthSSBO.y / 65000.0);
	float blend = clamp(DoF_Adaptation_Speed * exp(1.0 - 0.016 / max(frameTime, 1e-6))
		/ (6.0 + centerDepth * far), 0.0, 1.0);
	float focus = mix(previousDepth, centerDepth, blend);
	rodExposureDepthSSBO.y = focus * focus * 65000.0;
}
