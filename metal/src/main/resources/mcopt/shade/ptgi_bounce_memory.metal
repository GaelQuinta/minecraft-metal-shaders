// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// GI_TRY_BOUNCE_REUSE: each traced texel remembers up to three secondary hit points where its
// bounce path found light, reprojected with the surface, and borrows one from a neighbour each
// frame. The first bounce direction is drawn from a mixture of the ordinary proposal and
// von Mises-Fisher lobes aimed at those points, and divided by the exact mixture density.
// Whatever is remembered, the expected light is unchanged; only its variance moves.
//
// What is remembered comes from earlier paths, so the draw that uses it must be uniform given
// those paths. The ordinary direction is an R2 sequence over the path index, and given what
// earlier paths found its next point is not uniform. With the switch set, time is cut into
// epochs of GI_BOUNCE_EPOCH frames. The sampling memory is frozen for an epoch: what its paths
// learn goes to a second, learning memory that becomes the sampling one at the next epoch. The
// R2 sequence continues within an epoch, shifted by a rotation drawn afresh for each epoch, so
// every draw is uniform given all earlier epochs and stratified with the rest of its own.
//
// Light sampling and its MIS weights keep the ordinary density (giContinuationPdf). Weights that
// sum to one stay exact whichever density the direction was drawn from.
struct GiBounceMemory {
	float3 point[4]; // grid-local secondary hit; the fourth is this frame's guest from a neighbour
	float rank[4];   // running luminance times cosine of the light found there; zero is empty
	float others;    // running estimate of the bounced light that arrives outside every lobe
};
constant float GI_BOUNCE_RADIUS = 1., GI_BOUNCE_RATE = .25, GI_BOUNCE_OTHERS_RATE = .125, GI_BOUNCE_LOBES = .3;
constant float GI_BOUNCE_LOG_LOW = -30., GI_BOUNCE_LOG_SPAN = 50.;
constant uint GI_BOUNCE_EPOCH = 8; // a power of two
static bool giBounceEpochStart(uint frame) { return (frame & (GI_BOUNCE_EPOCH - 1u)) == 0; }
static GiBounceMemory giNoBounceMemory() {
	return {{0, 0, 0, 0}, {0, 0, 0, 0}, 0};
}
// Eight logarithmic bits; zero is none.
static float giBounceLevel(uint code) {
	return code ? exp2(GI_BOUNCE_LOG_LOW + float(code - 1u) * (GI_BOUNCE_LOG_SPAN / 254.)) : 0.;
}
static uint giBounceCode(float value) {
	float level = log2(max(value, 1e-37)) - GI_BOUNCE_LOG_LOW;
	return value > 0 && level >= 0 ? uint(clamp(1.5 + level * (254. / GI_BOUNCE_LOG_SPAN), 1., 255.)) : 0u;
}
// Ten bits per axis across the traced volume. The fourth word holds the three ranks and the others.
static GiBounceMemory giRecallBounce(uint4 stored, uint side) {
	GiBounceMemory m = giNoBounceMemory();
	for (uint k = 0; k < 3; k++) {
		uint code = (stored.a >> (8u * k)) & 255u;
		if (!code || !(stored[k] >> 31u)) continue;
		uint3 q = uint3(stored[k], stored[k] >> 10u, stored[k] >> 20u) & 1023u;
		m.point[k] = (float3(q) + .5) * (float(side) / 1024.);
		m.rank[k] = giBounceLevel(code);
	}
	m.others = giBounceLevel(stored.a >> 24u);
	return m;
}
// The three strongest of the slots and the guest survive.
static uint4 giStoreBounce(GiBounceMemory m, uint side) {
	uint4 stored = 0;
	uint weakest = 3;
	for (uint k = 0; k < 3; k++) if (m.rank[k] < m.rank[weakest]) weakest = k;
	for (uint k = 0, slot = 0; k < 4; k++) {
		if (k == weakest) continue;
		uint code = giBounceCode(m.rank[k]);
		if (code) {
			uint3 q = uint3(clamp(m.point[k] * (1024. / float(side)), 0., 1023.));
			stored[slot] = q.x | (q.y << 10u) | (q.z << 20u) | (1u << 31u);
			stored.a |= code << (8u * slot);
		}
		slot++;
	}
	stored.a |= giBounceCode(m.others) << 24u;
	return stored;
}
// One nearby texel a frame offers its strongest point at half its standing there.
static void giBorrowBounce(thread GiBounceMemory &m, GiBounceMemory near) {
	m.others = max(m.others, .5 * near.others);
	uint best = 0;
	for (uint k = 1; k < 3; k++) if (near.rank[k] > near.rank[best]) best = k;
	if (near.rank[best] <= 0) return;
	for (uint k = 0; k < 3; k++)
		if (m.rank[k] > 0 && distance(m.point[k], near.point[best]) < GI_BOUNCE_RADIUS) return;
	m.point[3] = near.point[best];
	m.rank[3] = .5 * near.rank[best];
}
// Each lobe covers about one block around its point, and its share follows the light it is expected
// to carry: rank times solid angle. A point behind the receiver gets no lobe. The lobes together take
// at most GI_BOUNCE_LOBES of the paths, less when much of the light was found outside them, since a
// path drawn from the ordinary proposal there counts 1/(1 - lobes) times.
struct GiBounceMixture {
	float3 axis[4];
	float kappa[4], share[4], scale[4];
	float lobes;
};
static GiBounceMixture giBounceMixture(GiBounceMemory m, float3 origin, float3 normal) {
	GiBounceMixture x = {};
	float total = 0;
	for (uint k = 0; k < 4; k++) {
		float3 to = m.point[k] - origin;
		float d = length(to);
		if (m.rank[k] <= 0 || d < .05 || dot(to, normal) <= .02 * d) continue;
		x.axis[k] = to / d;
		x.kappa[k] = clamp(d * d / (GI_BOUNCE_RADIUS * GI_BOUNCE_RADIUS), 1., 1000.);
		x.share[k] = 2. * m.rank[k] / x.kappa[k];
		total += x.share[k];
	}
	if (!(total > 0) || !isfinite(total)) return {};
	x.lobes = GI_BOUNCE_LOBES * total / (total + m.others);
	for (uint k = 0; k < 4; k++) {
		x.share[k] *= x.lobes / total;
		x.scale[k] = x.kappa[k] / (2. * GI_PI * (1. - exp(-2. * x.kappa[k])));
	}
	return x;
}
static float giBounceLobePdf(GiBounceMixture x, float3 d) {
	float pdf = 0;
	for (uint k = 0; k < 4; k++)
		if (x.share[k] > 0) pdf += x.share[k] * x.scale[k] * exp(x.kappa[k] * (dot(x.axis[k], d) - 1.));
	return pdf;
}
// One uniform pair picks the component and samples it, so this frame's spread over texels carries
// into the lobes. pdf returns the ordinary density for MIS; weight divides by the mixture.
static float3 giBounceDirection(GiBounceMixture x, float3 origin, float3 normal, float2 sample, GiPortalGuide guide,
                                thread float &pdf, thread float &weight, thread uint &lobe) {
	float3 d;
	lobe = 4;
	if (sample.x < x.lobes) {
		// Rounding can leave the sum of shares just short of the lobes: the last lobe takes the rest.
		float begin = 0, last = 0;
		for (uint k = 0; k < 4; k++) {
			if (x.share[k] <= 0) continue;
			lobe = k;
			last = begin;
			if (sample.x < begin + x.share[k]) break;
			begin += x.share[k];
		}
		begin = last;
		float kappa = x.kappa[lobe];
		float u = saturate((sample.x - begin) / x.share[lobe]), angle = 2. * GI_PI * sample.y;
		float w = clamp(1. + log(max(u + (1. - u) * exp(-2. * kappa), 1e-37)) / kappa, -1., 1.);
		float3 axis = x.axis[lobe];
		float3 t = normalize(cross(abs(axis.y) < .9 ? float3(0, 1, 0) : float3(1, 0, 0), axis));
		float r = sqrt(max(1. - w * w, 0.));
		d = axis * w + t * (r * cos(angle)) + cross(axis, t) * (r * sin(angle));
	} else {
		float unused;
		d = giGuidedDirection(origin, normal, float2((sample.x - x.lobes) / (1. - x.lobes), sample.y), guide, pdf, unused);
	}
	pdf = giContinuationPdf(origin, normal, d, guide);
	float mixture = (1. - x.lobes) * pdf + giBounceLobePdf(x, d);
	weight = mixture > 0 ? max(dot(normal, d), 0.) / (GI_PI * mixture) : 0;
	return d;
}
// The path's R2 point, shifted in fixed point by a rotation drawn afresh for each epoch.
static float2 giBounceSample(uint2 xy, uint pixel, uint index, uint frame) {
	uint2 at = uint2(giScreenSample(xy, pixel, index) * 16777216.);
	uint epoch = frame / GI_BOUNCE_EPOCH;
	uint2 rotation = uint2(giHash(epoch ^ 0x6a09e667u), giHash(giHash(epoch) ^ 0xbb67ae85u)) >> 8u;
	return float2((at + rotation) & 0xffffffu) * (1. / 16777216.);
}
// A point within a lobe's radius moves that slot's rank towards what the path found. A slot at the
// point a lobe aimed for (aim.w > 0) fades when the path found something else. A new point takes the
// weakest slot it outranks. Light found elsewhere, as the path's estimate, feeds the others.
static void giLearnBounce(thread GiBounceMemory &m, float4 hit, float value, float estimate, float4 aim) {
	bool matched = false;
	for (uint k = 0; k < 4; k++) {
		if (m.rank[k] <= 0) continue;
		if (!matched && hit.w > 0 && distance(hit.xyz, m.point[k]) < GI_BOUNCE_RADIUS) {
			m.rank[k] = mix(m.rank[k], value, GI_BOUNCE_RATE);
			matched = true;
		} else if (aim.w > 0 && distance(aim.xyz, m.point[k]) < GI_BOUNCE_RADIUS) {
			m.rank[k] *= 1. - GI_BOUNCE_RATE;
		}
	}
	if (!matched && hit.w > 0 && value > 0 && isfinite(value)) {
		uint weakest = 0;
		for (uint k = 1; k < 4; k++) if (m.rank[k] < m.rank[weakest]) weakest = k;
		if (value > m.rank[weakest]) {
			m.point[weakest] = hit.xyz;
			m.rank[weakest] = value;
			matched = true;
		}
	}
	m.others = mix(m.others, matched || !isfinite(estimate) ? 0. : estimate, GI_BOUNCE_OTHERS_RATE);
}
