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

static double expectedMoving(simd_float3 receiver, MovingTestSource source) {
	simd_float3 offset = source.position.xyz - receiver;
	double d = simd_length(offset);
	double level = fmax(0, fmin(1, (source.position.w - fmax(d, source.shape.x)) / 15.0));
	double curve = (2.2 * pow(level, 7) + .55 * pow(level, 2.4)) / 2.75;
	return .8 * curve * fmax(offset.z / d, 0) * fmin(1, fmax(0, source.position.w - 2 - d));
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
	[testMoving release];
	testMoving = nil;
}
