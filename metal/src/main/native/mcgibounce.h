// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Bounced light at a lower rate than direct light: mcopt.shade.ptgi.test.bounceScale, a test switch off by default
// (100). Its value is the share of the trace grid's texels that trace bounced light each frame: 50 (one in 2, a
// checkerboard), 25 (one in 4, a 2x2 lattice), 11 (one in 9, 3x3) or 6 (one in 16, 4x4); the lattice turns each frame
// so that every texel traces bounce once per cycle. Direct light (the lights and sun sampled at the receiver, and what
// its first path segment reaches: open sky, an emitter's face) keeps the full grid.
//
// While it is on, giPixelTrace encodes the path kernel twice in the trace's encoder: the bounce pass (GI_RAY_BOUNCE_PASS,
// function constant 80) over the lattice only, with its threads packed so that a SIMD group's lanes all trace, and then
// the direct pass (GI_RAY_BOUNCE_SPLIT, 79) over every texel. The bounce pass hands its first bounce to bounce sample
// reuse (mcgireservoirs.h, which the switch turns on), and the reuse pass's lattice-aware variant (79 as well) gives each
// texel off the lattice the bounce of the lattice texels around it on its surface. With the light cache (mcgicache.h) the
// bounce pass reads and feeds the cache's bounce part at its first bounce vertices (refreshing by the tiles of its packed
// threads) and the reuse pass adds each receiver's bounce to the deposit the direct pass recorded. Not with the
// remembered bounces, light subpaths, path reuse, the reference image or reservoirs kept between frames: the switch then
// does nothing. With the young paths' skip (its switch's bit 2) the lattice turns every second frame (moverBounds[80].w is
// then the cycle negated, giBounceFrame) and the bounce pass does not skip. Off, nothing is compiled, allocated or encoded. Shaders: ptgi_transport_types.metal (the lattice),
// ptgi_pixel.metal, ptgi_integrator.metal (segments), ptgi_reservoirs.metal.
// Timing (mcgitiming.h): both passes are dispatched in the trace's own encoder, and the reuse pass in its own, both stamped
// as GI_TIME_TRACE, so the readout's trace covers the bounce pass, the direct pass and the reuse, each counted once.

// The switch, from Java each frame (and the fixtures): the share in percent; 100 or more, or 0, is off.
void mc_gipixel_bounce_scale(GiPixel *s, int percent) {
	if (!s) return;
	s->bounceCycle = percent <= 0 || percent >= 100 ? 0 : percent >= 50 ? 2 : percent >= 25 ? 4 : percent >= 11 ? 9 : 16;
}
// The bounce pass's threads: one per lattice texel (giBounceTexel).
static MTLSize giBounceGrid(int w, int h, uint32_t cycle) {
	if (cycle < 4) return MTLSizeMake((NSUInteger)(w + 1) / 2, (NSUInteger)h, 1);
	NSUInteger side = cycle >= 16 ? 4 : cycle >= 9 ? 3 : 2;
	return MTLSizeMake(((NSUInteger)w + side - 1) / side, ((NSUInteger)h + side - 1) / side, 1);
}
// The bounce pass's light that was no sample, at the trace grid's size beside the reuse's images.
static bool giBounceResidual(GiPixel *s) {
	struct GiReservoirs *r = s->reservoirs;
	if (!r || !r->traced) return false;
	if (!r->residual)
		r->residual = giPixelTexture(s, MTLPixelFormatRGBA16Float, s->w, s->h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
		                             @"GI bounce light that was no sample");
	return r->residual != nil;
}
