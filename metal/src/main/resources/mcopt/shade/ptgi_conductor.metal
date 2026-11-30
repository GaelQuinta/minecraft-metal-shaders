// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Isotropic GGX for opaque labPBR conductor texels. The renderer uses the
// linear base color as conductor F0, matching the terrain material pass.
static float3 giConductorFresnel(float3 f0, float cosVH) {
	float x = 1.0 - saturate(cosVH);
	return f0 + (1.0 - f0) * (x * x * x * x * x);
}
static float giGgxRoot(float cosine, float alpha2) { return sqrt(alpha2 + (1.0 - alpha2) * cosine * cosine); }
// Returns pi times the BRDF. The renderer's calibrated sun / local light
// expressions already include N.L and use Lambertian reflectance as unity.
static float3 giConductorResponse(float3 n, float3 v, float3 l, float3 f0, float alpha, thread float &pdf) {
	float nv = dot(n, v), nl = dot(n, l);
	pdf = 0;
	if (min(nv, nl) <= 0)
		return 0;
	float3 h = normalize(v + l);
	float nh = saturate(dot(n, h)), vh = saturate(dot(v, h));
	float a2 = alpha * alpha;
	float denom = (1.0 - nh * nh) + a2 * nh * nh;
	float dPi = a2 / (denom * denom);
	float vRoot = giGgxRoot(nv, a2), lRoot = giGgxRoot(nl, a2);
	pdf = dPi / (2.0 * M_PI_F * (nv + vRoot));
	return giConductorFresnel(f0, vh) * (0.5 * dPi / (nl * vRoot + nv * lRoot));
}
// Sample the visible GGX distribution by stretching the view and sampling a
// spherical cap (Dupuy and Benyoub, 2023). An outgoing direction below the
// physical surface contributes zero. Resampling it would bias reflected power.
static float3 giConductorSample(float3 n, float3 v, float alpha, float2 u) {
	float3 t = abs(n.y) < .99 ? normalize(cross(float3(0, 1, 0), n)) : float3(1, 0, 0);
	float3 b = cross(n, t);
	float3 view = normalize(float3(alpha * dot(t, v), alpha * dot(b, v), dot(n, v)));
	float phi = 2.0 * M_PI_F * u.x;
	float z = (1.0 - u.y) * (1.0 + view.z) - view.z;
	float r = sqrt(max(0.0, 1.0 - z * z));
	float3 h = view + float3(r * cos(phi), r * sin(phi), z);
	h = normalize(float3(alpha * h.xy, max(h.z, 1e-7)));
	return reflect(-v, t * h.x + b * h.y + n * h.z);
}
