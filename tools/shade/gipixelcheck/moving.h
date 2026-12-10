// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Use the same 64-entry ring ABI as DynLights, including IDs in the grid's high word.
typedef struct {
	simd_float4 position, color, volume, shape;
} MovingTestSource;
typedef struct {
	simd_uint4 info;
	simd_float4 grid, params, irradiance;
	MovingTestSource lights[64];
	simd_uint2 cells[16 * 12 * 16];
	float powerChange[64];
} MovingTestFrame;
_Static_assert(sizeof(MovingTestFrame) == 28992, "dynamic light ring ABI");

static void movingMask(MovingTestFrame *frame, uint32_t low, uint32_t high) {
	frame->info.x = __builtin_popcount(low) + __builtin_popcount(high);
	for (size_t i = 0; i < 16 * 12 * 16; i++)
		frame->cells[i] = (simd_uint2){low, high};
}

// dynlight.metal's shadeDlCurve, the placed-light response a moving light's level goes through (in the raster and in GI's
// ptgi_emitters.metal and ptgi_mirror_paths.metal alike): keep it the same as the shader's.
static double expectedDlCurve(double level) {
	return .76 * pow(level, 9) + .24 * pow(fmax(level, 1e-3), 3.2);
}

static double expectedMoving(simd_float3 receiver, MovingTestSource source) {
	simd_float3 offset = source.position.xyz - receiver;
	double d = simd_length(offset);
	double level = fmax(0, fmin(1, (source.position.w - fmax(d, source.shape.x)) / 15.0));
	double curve = expectedDlCurve(level);
	return .8 * curve * fmax(offset.z / d, 0) * fmin(1, fmax(0, source.position.w - 2 - d));
}

// The camera's own light and a colored placed source have separate visibility.
static void handAndPlacedLight(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                               GiPixelParams p, GiCell *cells, GiParams *gp, float z, MovingTestFrame *frame) {
	const int side = gp->info[0];
	const simd_float3 placedPosition = {16.5, 8.5, 12.5}, placedPower = {.88, .546, 1.29};
	p.settings = (simd_float4){0, 1, 0, 3};
	p.sky = p.sun = (simd_float4){0};
	p.moving = (simd_float4){2.4, 1.2, .48, 1};
	MovingTestSource *hand = &frame->lights[0];
	*hand = (MovingTestSource){.position = {0, 0, 0, 14}, .shape = {1.5, 1, 0, 0}, .volume = {0, 0, 0, -1}};
	for (int shutter = 0; shutter <= 1; shutter++) {
		memset(cells, 0, side * side * side * sizeof(*cells));
		for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) {
			cells[giIndex(x, y, 6, side)].albedo[3] = 1;
			if (shutter) cells[giIndex(14, y, x, side)].albedo[3] = 1;
		}
		memcpy(cells[giIndex(16, 8, 12, side)].emission, &placedPower, 3 * sizeof(float));
		publish(g, cells, gp);
		for (int step = 0; step <= 2; step++) {
			float power = 1 - .5f * step;
			movingMask(frame, power > 0, 0);
			p.moving.w = power > 0;
			hand->color.xyz = (simd_float3){power, power, power};
			p.control = (simd_uint4){1, 2, 12157 + step, 1};
			check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 1, "trace competing placed and held lights");
			float *raw = pixels(enc, s->raw);
			double maxError = 0;
			for (int y = s->h/4; y < 3*s->h/4; y++) for (int x = s->w/4; x < 3*s->w/4; x++) {
				int rx = (x + .5f) * p.screen.x / s->w, ry = (y + .5f) * p.screen.y / s->h;
				simd_float4 q = simd_mul(p.invViewProj, (simd_float4){(rx+.5f)*2/p.screen.x-1, (ry+.5f)*2/p.screen.y-1, z, 1});
				simd_float3 receiver = q.xyz/q.w;
				receiver.z += .003f;
				simd_float3 delta = placedPosition - (receiver - p.grid.xyz);
				float d2 = simd_length_squared(delta);
				simd_float3 value = p.moving.xyz * (power * expectedMoving(receiver, *hand));
				if (!shutter) value += .8f * placedPower * (delta.z / (d2 * sqrtf(d2)));
				for (int k = 0; k < 3; k++) maxError = fmax(maxError, fabs(raw[4*(x+y*s->w)+k] - value[k]));
			}
			free(raw);
			printf("HELD-COMPETITION shutter=%d hand=%.1f max_rgb_error=%.7f\n", shutter, power, maxError);
			check(maxError < .00005, "one primary path keeps each visible source's RGB and follows putting away the torch");
		}
	}
	// The shutter hides the placed source. Only the held lamp emits red, so
	// its current contribution can be checked while another mobile joins or leaves.
	frame->lights[33] = (MovingTestSource){.position = {0, 0, -2, 14}, .color = {0, 1, 0, 1},
	                                      .shape = {.75, 0, 0, 0}, .volume = {0, 0, 0, -1}};
	p.settings.z = 2;
	double fullRed = 0;
	for (int f = 0; f < 36; f++) {
		bool other = f >= 12 && f < 32;
		float power = f < 22 || f >= 28 ? 1 : f == 22 ? .5 : 0;
		movingMask(frame, power > 0, other ? 2 : 0);
		hand->color.xyz = (simd_float3){power, power, power};
		p.moving.w = power > 0 ? 2 : other;
		p.control = (simd_uint4){1, 2, 47111 + f, f == 0};
		check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "compute with changing held and mobile lights");
		check(s->separatedHand == (power > 0), "ordinary moving lights keep the usual filter inputs");
		double red = readMean(enc, s->output, 0, 0);
		if (f == 0) fullRed = readMean(enc, s->raw, 0, 0);
		check(fullRed > .005 && fabs(red - fullRed * power) < .00002,
		      "changing source membership, dimming and removal retain the current hand radiance");
	}
	p.settings.z = 1;
	p.control.z++;
	int automatic = mc_gipixel_resolve(s, g, enc, scene, depth, &p);
	check(automatic == (s->denoiser ? 2 : 3) && s->separatedHand == !s->denoiser,
	      "only the compute backend separates the held light");
	check(fabs(readMean(enc, s->raw, 0, 0) - fullRed) < .00002, "automatic retains full physical raw radiance");
}

static void movingLightsTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                             GiPixelParams p, GiCell *cells, GiParams *gp, float z) {
	int n = gp->info[0];
	memset(cells, 0, n * n * n * sizeof(*cells));
	for (int y = 0; y < n; y++) for (int x = 0; x < n; x++)
		cells[giIndex(x,y,6,n)].albedo[3] = 1;
	publish(g, cells, gp);
	testMoving = [enc->ctx->device newBufferWithLength:sizeof(MovingTestFrame) options:MTLResourceStorageModeShared];
	check(testMoving != nil, "allocate moving source ring");
	MovingTestFrame *frame = testMoving.contents;
	memset(frame, 0, sizeof(*frame));
	frame->grid = (simd_float4){-64, -48, -64, .125};
	frame->params.y = 1;
	p.moving = (simd_float4){1, 1, 1, 1};
	p.settings = (simd_float4){0, 1, 0, 0};
	p.control = (simd_uint4){1, 1, 621, 1};
	p.sky = p.sun = (simd_float4){0};
	const int ids[] = {0, 33, 46};
	const simd_float3 colors[] = {{1,0,0},{0,1,0},{0,0,1}};
	const simd_float3 positions[] = {{10.5,9.5,10.5},{8.5,10.5,11.5},{12,7.5,9}};
	double reference[3] = {};
	for (int i = 0; i < 3; i++) {
		MovingTestSource *source = frame->lights + ids[i];
		source->position.xyz = positions[i] + p.grid.xyz;
		source->position.w = 15;
		source->color.xyz = colors[i];
		source->shape = (simd_float4){.75,0,0,1};
		int count = 0;
		for (int y = s->h/3; y < 2*s->h/3; y++) for (int x = s->w/4; x < 3*s->w/4; x++) {
			int rx = (x+.5f)*p.screen.x/s->w, ry = (y+.5f)*p.screen.y/s->h;
			simd_float4 h = simd_mul(p.invViewProj, (simd_float4){(rx+.5f)/p.screen.x*2-1,(ry+.5f)/p.screen.y*2-1,z,1});
			simd_float3 receiver = h.xyz/h.w;
			receiver.z += .003f;
			reference[i] += expectedMoving(receiver,*source);
			count++;
		}
		reference[i] /= count;
	}
	for (int active = 1; active <= 3; active++) {
		movingMask(frame, 1, (active > 1 ? 2u : 0u) | (active > 2 ? 1u << 14 : 0u));
		double measured[3] = {};
		int frames = active == 3 ? 24 : 1;
		for (int f = 0; f < frames; f++) {
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) == 1, "moving lights trace");
			for (int i = 0; i < 3; i++) measured[i] += readMean(enc,s->raw,i,0) / frames;
		}
		for (int i = 0; i < 3; i++) {
			double truth = i < active ? reference[i] : 0;
			printf("MOVING sources=%d channel=%d measured=%.7f reference=%.7f\n",active,i,measured[i],truth);
			check(fabs(measured[i] - truth) < .0001 + truth * (active == 3 ? .025 : .003),
			      "grid and one-ray weighted selection preserve point-light energy");
		}
	}
	// Isolate the high-word green lamp. A source may move without changing its
	// output. MetalFX and the compute fallback consume different diffuse alpha.
	movingMask(frame, 0, 2);
	p.settings.z = 2;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "trace a steady moving source with compute");
	check(readMean(enc, s->diffuse, 3, 0) == 1., "steady moving light preserves power confidence");
	frame->powerChange[33] = 1;
	check(mc_gipixel_resolve(s, g, enc, scene, depth, &p) == 3, "trace fading high-word source with compute");
	double confidence = readMean(enc, s->diffuse, 3, 0);
	check(confidence < .95, "compute receives an influence-weighted power change at the receiver");
	p.settings.z = 1;
	int automatic = mc_gipixel_resolve(s, g, enc, scene, depth, &p);
	double autoAlpha = readMean(enc, s->diffuse, 3, 0);
	check(automatic == (s->denoiser ? 2 : 3), "automatic selects the available denoiser");
	check(fabs(autoAlpha - (s->denoiser ? 1. : confidence)) < 1e-4,
	      "automatic supplies the guide expected by the active backend");
	printf("SOURCE-POWER high_word_id=33 compute_confidence=%.5f automatic_method=%d automatic_alpha=%.5f\n",
	       confidence, automatic, autoAlpha);
	frame->powerChange[33] = 0;
	p.settings.z = 0;
	// Place a blue emitter behind two live red/green lamps. A shutter between the
	// two groups can hide a bright candidate without disturbing the other lights.
	movingMask(frame,1,2);
	GiCell *placed = cells+giIndex(11,10,14,n);
	placed->emission[2]=2.4;
	placed->emission[3]=1;
	placed->albedo[3]=1;
	p.settings.w=2;
	double mixedTarget[3]={reference[0],reference[1],0};
	// Small trace grids cover fewer independent spatial sample phases per frame.
	const unsigned receiverPixels = (3*s->w/4 - s->w/4) * (2*s->h/3 - s->h/3);
	const unsigned frames = MAX(48u, (98304u + receiverPixels - 1) / MAX(1u, receiverPixels));
	for (int mode=0; mode<3; mode++) {
		p.moving.w = mode>0;
		if (mode==2) for(int y=0;y<n;y++)for(int x=0;x<n;x++) cells[giIndex(x,y,13,n)].albedo[3]=1;
		publish(g,cells,gp);
		double measured[3]={};
		for (unsigned f=0; f<frames; f++) {
			p.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==1,"joint sampled lights");
			for(int c=0;c<3;c++) measured[c]+=readMean(enc,s->raw,c,0)/frames;
		}
		if (mode==0) {
			check(measured[2]>.015,"blue area reference");
			mixedTarget[2]=measured[2];
		} else {
			if (mode==2) mixedTarget[2]=0;
			for(int c=0;c<3;c++) {
				printf("JOINT_LIGHT shutter=%d channel=%d radiance=%.7f reference=%.7f\n",mode==2,c,measured[c],mixedTarget[c]);
				check(fabs(measured[c]-mixedTarget[c])<.0001+.035*mixedTarget[c],"mixed estimator preserves visible source energy");
			}
		}
	}
	memset(placed,0,sizeof(*placed));
	for(int y=0;y<n;y++)for(int x=0;x<n;x++) cells[giIndex(x,y,13,n)].albedo[3]=0;
	p.settings.w=0;
	for (int y = 0; y < n; y++) for (int x = 0; x < n; x++)
		cells[giIndex(x,y,8,n)].albedo[3] = 1;
	publish(g,cells,gp);
	check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) == 1, "moving lights shutter");
	for (int i = 0; i < 3; i++) check(readMean(enc,s->raw,i,0) < 1e-6, "solid wall shadows all moving sources");
	// A red donor behind the camera filters a white moving light before it returns to the receiver.
	for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
		cells[giIndex(x,y,8,n)].albedo[3] = 0;
		GiCell *donor = cells + giIndex(x,y,15,n);
		donor->albedo[0] = .8;
		donor->albedo[3] = 1;
	}
	publish(g,cells,gp);
	movingMask(frame,1,0);
	frame->lights[0].color.xyz = (simd_float3){1,1,1};
	p.settings.x = 1;
	p.control.x = 8;
	check(mc_gipixel_resolve(s,g,enc,scene,depth,&p) == 1, "moving light reflected from red wall");
	double red = readMean(enc,s->raw,0,0), green = readMean(enc,s->raw,1,0);
	printf("MOVING white lamp red wall red=%.7f green=%.7f direct=%.7f\n",red,green,reference[0]);
	check(red > green + .002 && fabs(green - reference[0]) < .002, "indirect path carries red from offscreen material");
	handAndPlacedLight(s, g, enc, scene, depth, p, cells, gp, z, frame);
	[testMoving release];
	testMoving = nil;
}
