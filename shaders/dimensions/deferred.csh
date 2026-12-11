#include "/lib/settings.glsl"
#include "/lib/SSBOs.glsl"
#include "/lib/res_params.glsl"
layout (local_size_x = 1, local_size_y = 1, local_size_z = 1) in;

const ivec3 workGroups = ivec3(1, 1, 1);

uniform vec2 texelSize;
uniform sampler2D colortex6;
uniform float frameTime;
uniform float far;
uniform float near;
uniform int frameCounter;
uniform sampler2D depthtex2;


float luma(vec3 color) {
	return dot(color,vec3(0.21, 0.72, 0.07));
}
float ld(float depth) {
    return (2.0 * near) / (far + near - depth * (far - near));		// (-depth * (far - near)) = (2.0 * near)/ld - far - near
}
//Low discrepancy 2D sequence, integration error is as low as sobol but easier to compute : http://extremelearning.com.au/unreasonable-effectiveness-of-quasirandom-sequences/
vec2 R2_samples(int n){
	vec2 alpha = vec2(0.75487765, 0.56984026);
	return fract(alpha * n);
}

void main() {
    //////////////////////////////
    /// --- EXPOSURE STUFF --- ///
    //////////////////////////////

	vec2 clampedRes = max(1.0/texelSize,vec2(1920.0,1080.));
	float logLumaSum = 0.0;
	float logLumaSquaredSum = 0.0;
	float avgB = 0.0;
	vec2 resScale = vec2(1920.,1080.)/clampedRes;
	const int maxITexp = 50;
	for (int i = 0; i < maxITexp; i++){
			vec2 ij = R2_samples((frameCounter%2000)*maxITexp+i);
			vec2 tc = 0.5 + (ij-0.5) * 0.7;
			vec3 sp = texture(colortex6, tc/16. * resScale+vec2(0.375*resScale.x+4.5*texelSize.x,.0)).rgb;
			float logLuma = log2(max(luma(sp), 1e-8));
			logLumaSum += logLuma;
			logLumaSquaredSum += logLuma * logLuma;
			avgB += log(max(min(dot(sp,vec3(0.07,0.22,0.71)),8e-2), 1e-8));
	}

	float meanLogLuma = logLumaSum / maxITexp;
	float avgExp = exp2(0.5 * meanLogLuma);
	avgB = exp(avgB/maxITexp);

	// Keep the scene statistic stable, but derive the target from this frame's
	// log-average so temporal smoothing happens in exposure space, not twice.
	float avgBrightness = clamp(mix(avgExp,avgBrightnessSSBO,0.95),0.00003051757,65000.0);

	float avgL2 = clamp(mix(avgB,avgL2SSBO,0.985),0.00003051757,65000.0);
	float targetrodExposure = max(0.012/log2(avgL2+1.002)-0.1,0.0)*1.2;

	float currCenterDepth = ld(texture(depthtex2, vec2(0.5)*RENDER_SCALE).r);
	float centerDepth = mix(sqrt(rodExposureDepthSSBO.y/65000.0), currCenterDepth, clamp(DoF_Adaptation_Speed*exp(-0.016/frameTime+1.0)/(6.0+currCenterDepth*far),0.0,1.0));
	centerDepth = centerDepth * centerDepth * 65000.0;

	#ifdef AUTO_EXPOSURE
		// Log-luminance spread measures how much contrast is already in the view.
		float spread = sqrt(max(logLumaSquaredSum / maxITexp - meanLogLuma * meanLogLuma, 0.0));
		// The bloom meter averages each sample footprint, compressing the measured spread.
		float targetContrast = AUTO_EXPOSURE_CONTRAST * smoothstep(0.25, 0.75, spread);
		float targetExposure = (EXPOSURE_DARKENING * 0.35) / log(avgExp + 1.0 + EXPOSURE_BRIGHTENING * 0.05);
		// Leave headroom for the lifted highlights when the view has strong contrast.
		targetExposure = max(targetExposure * EXPOSURE_MULTIPLIER * exp2(-0.15 * targetContrast), 1e-8);
		float previousExposure = max(exposureSSBO, 1e-8);
		float dt = clamp(frameTime, 0.0, 0.1) * max(Exposure_Speed, 0.0);
		float brightenRate = mix(4.0, 1.65, smoothstep(0.0, 0.6, AUTO_EXPOSURE_CONTRAST));
		float exposureRate = targetExposure < previousExposure ? 4.0 : brightenRate;
		bool resetExposure = frameCounter < 2 || exposureSSBO <= 0.0;
		float exposureBlend = resetExposure ? 1.0 : 1.0 - exp(-dt * exposureRate);
		float contrastBlend = resetExposure ? 1.0 : 1.0 - exp(-dt * 2.5);
		exposureSSBO = exp2(mix(log2(previousExposure), log2(targetExposure), exposureBlend));
		exposureContrastSSBO = mix(exposureContrastSSBO, targetContrast, contrastBlend);
		float rodExposure = targetrodExposure;
	#else
		exposureSSBO = Manual_exposure_value;
		exposureContrastSSBO = 0.0;
		float rodExposure = clamp(log(Manual_exposure_value * 2.0 + 1.0) - 0.1, 0.0, 2.0);
	#endif

    //Exposure values
    avgBrightnessSSBO = avgBrightness;
    avgL2SSBO = avgL2;
    rodExposureDepthSSBO = vec2(rodExposure, centerDepth);
}
