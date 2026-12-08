// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Clouds dim the traced sun, a look test switch (mcopt.shade.ptgi.test.look.cloudSun, off by default; PTGI_ISOLATION.md).
// The raster's direct sun is multiplied by the clouds' shadow, shadeCloudShadow (shade_clouds.metal): the cumulus's
// transmittance toward the light from its shadow map, at the receiver. With the switch the trace does the same at each path
// vertex it lights with the sun (bounces in the diffuse kernel and the polished-mirror kernel's paths and hits): the diffuse
// and mirror ray pipelines are built with function constant 55 (ray flag 24, GI_RAY_LOOK_CLOUD_SUN), which binds the
// frame's packed ShadeLook at buffer 20 and the cloud shadow map (resource 12) at texture 27 and calls the author's function
// with them (ptgi_look.metal). Off, the flag is never set: every pipeline, binding and frame is the one built before.
extern id<MTLTexture> mc_gi_cloud_shadow(void);

// Java, every frame: the frame's packed ShadeLook, or null (switch off, or outside the Overworld). Returns 1 while on.
int mc_gipixel_cloud_sun(GiPixel *s, const void *look, int lookSize) {
	if (!s) return 0;
	if (!look || lookSize <= 0 || lookSize > (int)sizeof(s->cloudSunLook)) {
		s->cloudSunOn = false;
		return 0;
	}
	memcpy(s->cloudSunLook, look, (size_t)lookSize);
	s->cloudSunLookSize = (uint32_t)lookSize;
	s->cloudSunOn = true;
	return 1;
}

// On only with a cloud shadow map to read and a cloud shadow to apply: with the clouds' shadow strength (ShadeLook.clouds0.z, at
// byte 536) at 0, shadeCloudShadow returns 1 everywhere (no clouds, their shadows off, or the sun too low: CloudParams folds the
// sun's height into it), so the pipelines without the constant give the same frames without its cost.
static bool giLookCloudSunOn(GiPixel *s) {
	if (!s->cloudSunOn || mc_gi_cloud_shadow() == nil || s->cloudSunLookSize < 540) return false;
	float strength;
	memcpy(&strength, s->cloudSunLook + 536, sizeof strength);
	return strength > 0;
}

// The pipeline's bindings, before the diffuse and mirror kernels are encoded (harmless for a pipeline without them).
static void giLookCloudSunBind(GiPixel *s, id<MTLComputeCommandEncoder> c) {
	if (!giLookCloudSunOn(s)) return;
	[c setBytes:s->cloudSunLook length:s->cloudSunLookSize atIndex:20];
	[c setTexture:mc_gi_cloud_shadow() atIndex:27];
}
