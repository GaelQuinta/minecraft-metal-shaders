// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Included by mcgipixel.m after GiPixel: the one call the resolve makes into the GI test capture (mcgicapture.h).
#pragma once
#import "mcgicapture.h"

static void giCaptureResolve(GiPixel *s, GiState *gi, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             const GiPixelParams *p) {
	mc_gicap_resolve(&(GiCaptureInputs){gi, enc, scene, depth, s->material, s->rasterDepth, s->replaced, p, s->actors, s->far,
	                                    s->allocW, s->allocH, s->renderW, s->renderH, s->scaleNumerator, s->scaleDenominator,
	                                    s->w, s->h, s->denoisedLast});
}
