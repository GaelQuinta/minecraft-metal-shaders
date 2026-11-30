// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Inject exact ray and guide textures, then enter the same denoising path as
// the game. It also advances the previous sunlight and sky each frame.
static bool denoiseFixtureFrame(GiPixel *s, id<MTLCommandBuffer> cb, const GiPixelParams *p, bool reset, const GiScene *scene) {
	GiPixelParams frame = *p;
	frame.settings.y = 0;
	frame.settings.z = 2;
	frame.control.w = reset;
	return giPixelDenoise(s, cb, &frame, scene) == s->output && s->denoisedLast == 3;
}

// Two textured, differently lit surfaces share an image edge. Verify that both
// temporal reprojection and the spatial passes respect the original geometry.
static void filterUpload(Enc *e, id<MTLTexture> t, const void *data, size_t bpp) {
	size_t width=t.width, height=t.height, pitch=(width*bpp+255)&~(size_t)255;
	id<MTLBuffer> staging=[e->ctx->device newBufferWithLength:pitch*height options:MTLResourceStorageModeShared];
	for(size_t y=0;y<height;y++)
		memcpy((char *)staging.contents + pitch*y,(const char *)data + width*bpp*y,width*bpp);
	id<MTLBlitCommandEncoder> blit=[mc_frame_cmd(e) blitCommandEncoder];
	[blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:pitch*height
	          sourceSize:MTLSizeMake(width,height,1) toTexture:t destinationSlice:0 destinationLevel:0
	   destinationOrigin:MTLOriginMake(0,0,0)];
	[blit endEncoding];
	[staging release];
}
// One spatial pass over an irregular block face with a bright incident sample.
// A camera roll rotates the face's projected tangent. Energy must be conserved
// through that rotation and at the silhouette, including the end of a thin strip.
static void filterTangentSupport(GiPixel *s, Enc *e, GiPixelParams p) {
	int w = s->w, h = s->h, count = w * h, center = w/2 + w*(h/2);
	check(w >= 8 && h >= 8 && giFilterBuild(s), "allocate grazing spatial fixture");
	GiComputeFilter *f = &s->filter;
	_Float16 *light = calloc(count*4,sizeof(*light)), *moments = calloc(count*2,sizeof(*moments));
	uint32_t *keys = calloc(count*2,sizeof(*keys));
	for (int i=0; i<count; i++) {
		int x = i%w, y = i/w;
		bool valid = x < w-2 || y%5 != 2;
		light[4*i+3] = valid;
		keys[2*i] = valid ? 0x8000u | (127u << 16) | (64u << 23) : 0; // +X face
		keys[2*i+1] = 1; // cardinal-world plane at zero
		moments[2*i+1] = 8;
	}
	light[4*center] = 1;
	// Keep the blue impulse valid at any supported fixture resolution.
	int blue = w-1+w*(h-2);
	keys[2*blue] = keys[2*center]; light[4*blue+2] = light[4*blue+3] = 1;
	filterUpload(e,f->color[0],light,8); filterUpload(e,f->surface[0],keys,8); filterUpload(e,f->moments[0],moments,4);
	const simd_float3 directions[] = {{1,0,0},{0,1,0},{.70710678f,.70710678f,0},{0,0,1}};
	for (int orientation=0; orientation<4; orientation++) {
		p.view = matrix_identity_float4x4;
		simd_float3 face = directions[orientation];
		simd_float3 up = orientation == 3 ? (simd_float3){0,1,0} : (simd_float3){0,0,1};
		p.view.columns[0].xyz = face;
		p.view.columns[1].xyz = simd_normalize(simd_cross(up,face));
		p.view.columns[2].xyz = simd_cross(face,p.view.columns[1].xyz);
		p.screen.z = w; p.screen.w = h;
		uint32_t step = 1, separateHand = 0;
		id<MTLComputeCommandEncoder> encoder = [mc_frame_cmd(e) computeCommandEncoder];
		[encoder setComputePipelineState:f->spatial];
		[encoder setBytes:&p length:sizeof(p) atIndex:0]; [encoder setBytes:&step length:sizeof(step) atIndex:1];
		[encoder setBytes:&separateHand length:sizeof(separateHand) atIndex:4];
		id<MTLTexture> textures[] = {f->color[0], f->surface[0], f->moments[0], s->normal, s->depth, s->diffuse, f->scratch, f->color[1]};
		[encoder setTextures:textures withRange:NSMakeRange(0,8)];
		[encoder dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
		[encoder endEncoding];
		float *out = pixels(e,f->scratch);
		double red = 0, blueEnergy = 0;
		for (int i=0;i<count;i++) {red+=out[4*i];blueEnergy+=out[4*i+2];}
		check(fabs(red-1)<.001 && fabs(blueEnergy-1)<.001,"grazing exchange conserves each color across clipped neighborhoods");
		float across=out[4*(center+1)], along=out[4*(center+w)];
		if (orientation==0) check(along>.1 && across<.001,"vertical grazing face filters along the edge");
		if (orientation==1) check(across>.1 && along<.001,"camera roll rotates the filter");
		if (orientation==2) check(out[4*(center+w-1)]>.05 && out[4*(center+w+1)]<.001,"diagonal projected tangent");
		if (orientation==3) check(across>.04 && fabsf(across-along)<.001,"front-facing block keeps equal axial weights");
		free(out);
	}
	free(keys); free(moments); free(light);
}
// Exercise a real grazing X plane. Subpixel projection jitter changes its
// depth by several percent while the world face and its incident light stay put.
static void filterGrazingFace(GiPixel *s, Enc *enc, GiPixelParams p) {
	int w = s->w, h = s->h, count = w * h;
	if (w < 20 || h < 3) return;
	int column = w / 2 + 5, center = column + (h / 2) * w;
	_Float16 *raw = calloc(count * 4, sizeof(*raw)), *material = calloc(count * 4, sizeof(*material));
	_Float16 *normals = calloc(count * 4, sizeof(*normals)), *motion = calloc(count * 2, sizeof(*motion));
	float *depths = calloc(count, sizeof(*depths));
	uint8_t *reactive = calloc(count, 1);
	for (int i = 0; i < count * 4; i++) material[i] = 1;
	filterUpload(enc, s->diffuse, material, 8);
	simd_float4x4 projection = p.projection;
	// Keep the receiver nearly edge-on even at small test resolutions.
	projection.columns[0].x = fmaxf(projection.columns[0].x,
	                                (2.f * (column + .5f) / w - 1) / .075f);
	simd_float4x4 previous = projection;
	float plane = 4.f * (2.f * (column + .5f) / w - 1) / projection.columns[0].x;
	float previousCamera = 0, previousHeight = 0, gridX = p.grid.x, gridY = p.grid.y;
	simd_int4 savedOrigin = s->sceneOrigin;
	p.screen.z = w; p.screen.w = h;
	enum { dim = 90, off = dim + 1, replace = 96, edit = replace + 1,
	       tilt = replace + 2, untilt = replace + 4, frames = untilt + 1 };
	float steadyAge = INFINITY, edgeAge = INFINITY, movingAge = 0, freshAge = 0, leakage = 0;
	float dimAge = 0, dimLight = 0, darkAge = 0, darkLight = 0;
	for (int step = 0; step < 2 * frames; step++) {
		int frame = step % frames;
		if (frame == 0) { previous = projection; previousCamera = previousHeight = 0; }
		float jitter = (frame > replace || (frame & 1) ? .3f : -.3f) / w;
		float camera = frame < 30 ? 0 : .001f * fminf(frame - 30, 18);
		// A slow walking bob moves the sample along the wall. The receiver stays
		// on the same world plane while the projection crosses trace texels.
		float bob = sinf((frame - 48) * (2.f * M_PI / 20));
		float height = frame < 48 ? 0 : 20.f * bob / (projection.columns[1].y * h);
		// Cross the 256-block coordinate seam while the same face is visible.
		int rebase = frame >= 16 && frame != edit;
		s->sceneOrigin.x = (step < frames ? 255 : -257) + rebase;
		p.grid.x = gridX + rebase - camera;
		p.grid.y = gridY - height;
		p.projection = projection;
		p.projection.columns[2].x = -jitter;
		p.invViewProj = simd_inverse(p.projection);
		simd_float4x4 translation = matrix_identity_float4x4;
		translation.columns[3].x = camera - previousCamera;
		translation.columns[3].y = height - previousHeight;
		p.prevViewProj = simd_mul(previous, translation);
		p.control.z = frame;
		bool tilted = frame >= tilt && frame < untilt;
		for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
			int i = x + y * w;
			float sx = floorf((x + .5f) * p.screen.x / w) + .5f;
			float sy = floorf((y + .5f) * p.screen.y / h) + .5f;
			float ndcX = 2 * sx / p.screen.x - 1, ndcY = 2 * sy / p.screen.y - 1;
			bool front = x <= w/2 + 1 || (x == column+1 && (frame & 1));
			float dirX = (ndcX - jitter) / projection.columns[0].x;
			float di = front ? 3.f : (plane + (frame >= replace ? .125f : 0) - camera) / dirX;
			simd_float4 position = {dirX*di, ndcY*di/projection.columns[1].y, -di, 1};
			simd_float4 clip = simd_mul(p.projection, position);
			simd_float4 old = simd_mul(p.prevViewProj, position);
			depths[i] = clip.z / clip.w;
			normals[4*i] = front ? 0 : -1;
			normals[4*i+1] = !front && tilted ? .001f : 0;
			normals[4*i+2] = front ? 1 : 0;
			motion[2*i] = (old.x / old.w - ndcX) * .5f * w;
			motion[2*i+1] = (old.y / old.w - ndcY) * .5f * h;
			reactive[i] = frame == edit ? 255 : 0;
			bool lampChanged = !front && (frame == dim || frame == off);
			// The source-power guide limits evidence independently of incidence.
			material[4*i+3] = lampChanged ? (frame == dim ? .984375 : .5) : 1;
			raw[4*i] = !front && !lampChanged && (frame < replace || tilted);
			raw[4*i+1] = !front && (frame == replace || frame == untilt);
			raw[4*i+2] = front || frame == edit;
			raw[4*i+3] = 1;
		}
		filterUpload(enc,s->raw,raw,8); filterUpload(enc,s->normal,normals,8);
		filterUpload(enc,s->depth,depths,4); filterUpload(enc,s->motion,motion,4);
		filterUpload(enc,s->reactive,reactive,1);
		if (frame >= dim && frame <= off+1) filterUpload(enc,s->diffuse,material,8);
		check(denoiseFixtureFrame(s,mc_frame_cmd(enc),&p,frame==0, NULL), "grazing plane reconstruction");
		if (frame == 28 || frame == 46 || frame == 88 || frame == dim || frame == off || frame >= replace) {
			float *history = pixels(enc, s->filter.color[s->filter.read]);
			if (frame == 28) steadyAge = fminf(steadyAge, history[4*center+3]);
			if (frame == 46) edgeAge = fminf(edgeAge, history[4*(center+1)+3]);
			if (frame == 88) {
				check(fabsf(motion[2*center+1]) > .5, "walking motion exceeds half a trace texel");
				movingAge = history[4*center+3];
			}
			if (frame == dim) { dimAge = history[4*center+3]; dimLight = history[4*center]; }
			if (frame == off) { darkAge = history[4*center+3]; darkLight = history[4*center]; }
			if (frame >= replace && frame != tilt+1) freshAge = fmaxf(freshAge, history[4*center+3]);
			if (frame == tilt+1) check(history[4*center+3] > 1.5, "the same tilted model retains valid history");
			// The first dimmed frame deliberately retains three old estimates.
			for (int i = center; frame != dim && i <= center + (frame < replace); i++)
				for (int c = 0; c < 3; c++)
					if (!raw[4*i+c]) leakage = fmaxf(leakage, history[4*i+c]);
			free(history);
		}
		previous = p.projection; previousCamera = camera; previousHeight = height;
	}
	printf("COMPUTE-GRAZING static_age=%.1f disoccluded_moving_age=%.1f replaced_age=%.1f wrong_light=%.6f\n",
	       steadyAge, edgeAge, freshAge, leakage);
	check(steadyAge > 20 && edgeAge > 8 && freshAge == 1 && leakage == 0,
	      "retain a grazing plane through jitter and movement, reject a replacement plane");
	printf("COMPUTE-GRAZING-POWER moving_age=%.1f dimmed_age=%.1f dimmed_red=%.4f extinguished_red=%.6f\n",
	       movingAge, dimAge, dimLight, darkLight);
	check(movingAge > 36 && dimAge == 4 && fabsf(dimLight - .75f) < .002 && darkAge == 1 && darkLight == 0,
	      "longer grazing history still responds immediately to a fading and extinguished source");
	free(raw);free(material);free(normals);free(motion);free(depths);free(reactive);
	s->sceneOrigin = savedOrigin;
	s->reset = 1;
}

// A camera turn can expose a different part of the same planar wall while
// the old and current center rays have indistinguishable normal and depth.
static void turnedWallHistory(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth, GiPixelParams p) {
	int w = depth.width, h = depth.height;
	float *zd = calloc(w*h, sizeof(*zd));
	p.grid.z = -8;
	p.sun = p.sky = (simd_float4){0};
	p.settings.z = 2;
	p.control.w = 1;
	simd_float4x4 oldVP = p.projection;
	for (int view = 0; view < 2; view++) {
		float turn = view ? 68 * M_PI / 180 : 0;
		float c = cosf(turn), sn = sinf(turn);
		p.view = (simd_float4x4){.columns={{c,0,-sn,0},{0,1,0,0},{sn,0,c,0},{0,0,0,1}}};
		simd_float4x4 vp = simd_mul(p.projection,p.view);
		p.invViewProj = simd_inverse(vp);
		p.prevViewProj = oldVP;
		for (int y=0; y<h; y++) for(int x=0; x<w; x++) {
			float viewX = ((x+.5f)*2/w - 1) / p.projection.columns[0].x;
			float invDistance = c - sn*viewX;
			zd[x+y*w] = fmaxf(0, p.projection.columns[3].z * invDistance - p.projection.columns[2].z);
		}
		filterUpload(enc,s->rasterDepth,zd,4);
		filterUpload(enc,depth,zd,4);
		check(mc_gipixel_resolve(s,g,enc,scene,depth,&p)==3,"native turned wall");
		finish(enc);
		if (!view) {
			// Mark the old, visible patch red. The newly revealed patch receives no light.
			_Float16 redHistory[4] = {4,0,0,80};
			fill(enc,s->filter.color[s->filter.read],redHistory,8);
			finish(enc);
		} else {
			int pixel = 4 * ((s->h/2)*s->w+s->w/2);
			float *raw = pixels(enc,s->raw), *history = pixels(enc,s->filter.color[s->filter.read]);
			printf("COMPUTE-CUT valid=%.1f rawRed=%.6f historyRed=%.6f age=%.1f reset=%d\n",raw[pixel+3],raw[pixel],history[pixel],history[pixel+3],s->lastReset);
			check(raw[pixel+3] == 1 && raw[pixel] < .001 && history[pixel] < .001 && history[pixel+3]==1,
			      "a wall outside the previous view cannot inherit the old screen-center lighting");
			free(raw);free(history);
		}
		oldVP = vp; p.control.w = 0; p.control.z++;
	}
	free(zd);
}

static void filterEdges(GiPixel *s, Enc *e, GiPixelParams params, float z) {
	filterTangentSupport(s, e, params);
	filterGrazingFace(s, e, params);
	int w=s->w,h=s->h,count=w*h;
	_Float16 *rgba=calloc(count*4,sizeof(*rgba)),*albedo=calloc(count*4,sizeof(*albedo));
	_Float16 *normals=calloc(count*4,sizeof(*normals)),*motion=calloc(count*2,sizeof(*motion));
	uint8_t *reactive=calloc(count,sizeof(*reactive));
	float *depth=calloc(count,sizeof(*depth));
	params.screen.z=w;params.screen.w=h;
	params.prevViewProj=simd_inverse(params.invViewProj);
	params.movers=(simd_uint4){0};
	for(int i=0;i<count;i++) {
		float tint=(i%w+i/w)&1 ? .25 : .75;
		for(int c=0;c<3;c++) albedo[4*i+c]=tint;
		albedo[4*i+3]=1;
	}
	filterUpload(e,s->diffuse,albedo,8);
	// The first eight frames observe unbiased, alternating 0x and 2x samples. The
	// red wall and blue model translate together by two pixels. Their depths then
	// swap, and the local reactive mask ends all remaining samples on the left.
	for(int frame=0;frame<=11;frame++) {
		int split=w/2+(frame>=8?2:0);
		for(int i=0;i<count;i++) {
			int x=i%w,y=i/w;
			bool left=x<split;
			float shade=frame<8 ? 2*((x+y+frame)&1) : 1;
			float tint=albedo[4*i];
			memset(rgba+4*i,0,8);
			bool green=frame>=9 && !left;
			rgba[4*i+(left?0:green?1:2)] = (frame>=10 && left ? 0 : shade*tint);
			rgba[4*i+3] = frame==11 && left ? 0 : 1;
			normals[4*i+2]=1;
			normals[4*i+3]=left?0:1;
			depth[i]=frame>=9 && !left ? z*1.8f : z;
			motion[2*i]=frame==8?-2:0;
			reactive[i]=frame>=10 && left ? 255 : 0;
		}
		filterUpload(e,s->raw,rgba,8);filterUpload(e,s->normal,normals,8);filterUpload(e,s->depth,depth,4);
		filterUpload(e,s->motion,motion,4);filterUpload(e,s->reactive,reactive,1);
		check(denoiseFixtureFrame(s,mc_frame_cmd(e),&params,frame==0, NULL),"compute filter dispatch");
		float *result=pixels(e,s->output);
		if (frame>=7) {
			double maxError=0,leak=0;
			for(int y=2;y<h-2;y++) for(int x=3;x<w-3;x++) {
				int i=x+y*w;
				bool left=x<split;
				int color=left?0:frame>=9?1:2;
				for(int c=0;c<3;c++) {
					float expected=(c==color && !(frame>=10 && left))?albedo[4*i+c]:0;
					maxError=fmax(maxError,fabs(result[4*i+c]-expected));
					if(expected==0) leak=fmax(leak,result[4*i+c]);
				}
				if(frame==11 && left) check(result[4*i+3]==0,"invalid receivers clear coverage");
			}
			printf("COMPUTE-FILTER frame=%d max_RGB_error=%.6g cross_surface=%.6g\n",frame,maxError,leak);
			check(maxError<.002 && leak==0,"preserve albedo detail, edited lighting and reprojected silhouettes");
		}
		free(result);
	}
	// Four adjacent surfaces have equal depth and normal. Their class alone must
	// protect history across an edge. Seed a bright frame and inspect the temporal
	// count in the alpha channel before spatial reconstruction can hide rejection.
	for (int i = 0; i < count; i++) {
		unsigned k = (4 * (i % w)) / w;
		for (int c = 0; c < 3; c++) {
			albedo[4 * i + c] = 1;
			normals[4 * i + c] = c == 2 ? 1 : 0;
		}
		albedo[4 * i + 3] = 1;
		normals[4 * i + 3] = k;
		motion[2 * i] = motion[2 * i + 1] = 0;
		reactive[i] = 0;
		depth[i] = z;
	}
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->depth, depth, 4);
	filterUpload(e, s->motion, motion, 4);
	filterUpload(e, s->reactive, reactive, 1);
	for (int frame = 0; frame < 4; frame++) {
		for (int i = 0; i < count; i++) {
			unsigned c = (4 * (i % w)) / w;
			float v = frame == 0 ? 1 : .25;
			rgba[4 * i] = v;
			rgba[4 * i + 1] = 0;
			rgba[4 * i + 2] = 0;
			rgba[4 * i + 3] = !(frame == 2 && c == 3);
			normals[4 * i + 3] = (frame == 2 && c == 2) ? 1 : c;
		}
		filterUpload(e, s->raw, rgba, 8);
		filterUpload(e, s->normal, normals, 8);
		check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "all four temporal classes");
		float *temporal = pixels(e, s->filter.color[s->filter.read]);
		for (int k = 0; k < 4; k++) {
			int i = ((2 * k + 1) * w / 8) + (h / 2) * w;
			float expected = frame == 0	  ? 1
							 : frame == 1 ? 2
							 : frame == 2 ? (k == 2	  ? 1
											 : k == 3 ? 0
													  : 3)
										  : (k >= 2 ? 1 : 4);
			check(fabsf(temporal[4 * i + 3] - expected) < .0001,
				  "matching class reuses history, changed class and returning invalid start fresh");
		}
		free(temporal);
	}
	printf(
		"COMPUTE-CLASS terrain, entity, far, and plant histories advance; invalid/changed class histories restart\n");
	// A few pixels observe a rare bright path to a small skylight. Integrating
	// the denoised result over each separate planar surface must return all the
	// light that survived temporal reconstruction, including at the image edges.
	for (int i=0; i<count; i++) {
		for (int c=0; c<4; c++) albedo[4*i+c]=1;
		normals[4*i+3]=(i%w>=w/2);
		motion[2*i]=0; reactive[i]=0; depth[i]=z;
	}
	filterUpload(e,s->diffuse,albedo,8); filterUpload(e,s->normal,normals,8);
	filterUpload(e,s->depth,depth,4); filterUpload(e,s->motion,motion,4); filterUpload(e,s->reactive,reactive,1);
	for (int frame=0; frame<40; frame++) {
		for (int i=0; i<count; i++) {
			bool sample=((i*73 + frame*191) % 337)==0;
			rgba[4*i]=sample && i%w<w/2 ? 4 : 0;
			rgba[4*i+1]=0; rgba[4*i+2]=sample && i%w>=w/2 ? 8 : 0;
			rgba[4*i+3]=1;
		}
		filterUpload(e,s->raw,rgba,8);
		check(denoiseFixtureFrame(s,mc_frame_cmd(e),&params,frame==0, NULL),"sparse irradiance reconstruction");
		if (frame==3 || frame==15 || frame==39) {
			float *temporal=pixels(e,s->filter.color[s->filter.read]),*filtered=pixels(e,s->output);
			double a[2]={},b[2]={};
			for (int i=0; i<count; i++) {
				int side=i%w>=w/2, channel=side*2;
				a[side]+=temporal[4*i+channel]; b[side]+=filtered[4*i+channel];
				check(filtered[4*i+2-channel]==0,"sparse energy stays on the original surface");
			}
			printf("COMPUTE-ENERGY frame=%d red=%.6f blue=%.6f\n",frame,b[0]/a[0],b[1]/a[1]);
			check(fabs(b[0]/a[0]-1)<.003 && fabs(b[1]/a[1]-1)<.003,"spatial reconstruction conserves sparse light");
			free(temporal); free(filtered);
		}
	}
	// Give both walls identical raw rays and identical movement reactivity. Only
	// the left wall sees a source power drop. Its history must respond immediately;
	// the neighboring unchanged light should retain its accumulated samples.
	float previousJitter = 0;
	for (int frame = 0; frame <= 40; frame++) {
		// Alternate the projection by one trace pixel in total. A stationary
		// receiver must reproject by that amount without triggering the motion cap.
		float jitter = frame & 1 ? 1.f / w : -1.f / w;
		params.projection.columns[2].w = -1;
		params.projection.columns[2].x = -jitter;
		params.projection.columns[2].y = 0;
		for (int i = 0; i < count; i++) {
			motion[2*i] = frame ? .5f * (previousJitter - jitter) * w : 0;
			bool powerDrop = frame == 40 && i % w < w / 2;
			albedo[4*i + 3] = powerDrop ? .5 : 1;
			reactive[i] = frame == 40 ? 38 : 0;
			for (int c = 0; c < 3; c++) rgba[4*i + c] = frame == 40 ? .125 : 1;
			rgba[4*i + 3] = 1;
		}
		filterUpload(e, s->raw, rgba, 8);
		filterUpload(e, s->diffuse, albedo, 8);
		filterUpload(e, s->reactive, reactive, 1);
		filterUpload(e, s->motion, motion, 4);
		check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "receiver-local source power");
		previousJitter = jitter;
	}
	float *powerHistory = pixels(e, s->filter.color[s->filter.read]);
	int fading = 4 * ((h / 2) * w + w / 4);
	int steady = 4 * ((h / 2) * w + 3 * w / 4);
	check(powerHistory[fading + 3] == 1 && fabsf(powerHistory[fading] - .125f) < .001f,
	      "nearby source fading receives the new raw radiance");
	check(powerHistory[steady + 3] > 32 && powerHistory[steady] > .95f,
	      "unchanged source retains its accumulated light");
	printf("COMPUTE-POWER fading_history=%.2f steady_history=%.2f\n",
	       powerHistory[fading + 3], powerHistory[steady + 3]);
	free(powerHistory);

	// Keep the projection fixed and give the same steady wall a genuine two-pixel
	// displacement. The selected history length must now fall to the moving limit.
	for (int i = 0; i < count; i++) motion[2*i] = 2;
	filterUpload(e, s->motion, motion, 4);
	check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, 0, NULL), "physical receiver motion");
	float *movingHistory = pixels(e, s->filter.color[s->filter.read]);
	// The existing movement reactivity (38/255) also shortens the 32-sample limit.
	check(movingHistory[steady + 3] <= 32 && movingHistory[steady + 3] > 25,
	      "real motion shortens history while raster jitter alone does not");
	printf("COMPUTE-MOTION moving_history=%.2f\n", movingHistory[steady + 3]);
	free(movingHistory);

	// Both jitter phases stay on the same side of each four-texel shadow stripe.
	for (int i = 0; i < count; i++) {
		for (int c = 0; c < 3; c++) rgba[4*i+c] = ((i % w) & 7) < 4 ? .125 : 1;
		rgba[4*i+3] = albedo[4*i+3] = 1;
		normals[4*i] = normals[4*i+1] = normals[4*i+3] = 0;
		normals[4*i+2] = 1;
		reactive[i] = 0;
		motion[2*i+1] = 0;
	}
	filterUpload(e, s->raw, rgba, 8);
	filterUpload(e, s->normal, normals, 8);
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->reactive, reactive, 1);
	for (int frame = 0; frame < 96; frame++) {
		float jitter = (frame & 1 ? .375f : -.375f) / w;
		params.projection.columns[2].x = -jitter;
		for (int i = 0; i < count; i++) motion[2*i] = frame ? .5f * (previousJitter-jitter) * w : 0;
		filterUpload(e, s->motion, motion, 4);
		check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "jittered stationary shadow");
		previousJitter = jitter;
	}
	float *shadow = pixels(e, s->filter.color[s->filter.read]);
	double contrast = 0;
	int edges = 0;
	for (int x = 11; x < w-8; x += 8) {
		int at = 4 * (x + w*(h/2));
		contrast += shadow[at+4] - shadow[at];
		edges++;
	}
	free(shadow);
	contrast /= MAX(1, edges);
	printf("COMPUTE-SHADOW-EDGE temporal_contrast=%.5f input_contrast=.87500\n", contrast);
	check(contrast > .80, "stationary subpixel phases preserve a sharp irradiance footprint");
	// A red and a blue light cast adjacent equal-luminance regions on the same wall.
	const float red = 1.f, low = .05f, blue = low + (red-low)*.2126f/.0722f;
	for (int i = 0; i < count; i++) {
		bool redSide = ((i % w) & 7) < 4;
		rgba[4*i] = redSide ? red : low;
		rgba[4*i+1] = low;
		rgba[4*i+2] = redSide ? low : blue;
		for (int c = 0; c < 4; c++) albedo[4*i+c] = 1;
		motion[2*i] = motion[2*i+1] = 0;
	}
	filterUpload(e, s->raw, rgba, 8);
	filterUpload(e, s->diffuse, albedo, 8);
	filterUpload(e, s->motion, motion, 4);
	for (int frame = 0; frame < 80; frame++)
		check(denoiseFixtureFrame(s, mc_frame_cmd(e), &params, frame == 0, NULL), "equal-luminance color edge");
	float *colored = pixels(e, s->output);
	double redContrast = 0, blueContrast = 0;
	edges = 0;
	for (int x = 11; x < w-8; x += 8) {
		int at = 4 * (x + w*(h/2));
		redContrast += (colored[at] - colored[at+4]) / (red-low);
		blueContrast += (colored[at+6] - colored[at+2]) / (blue-low);
		edges++;
	}
	free(colored);
	printf("COMPUTE-COLOR-EDGE red_fraction=%.5f blue_fraction=%.5f\n", redContrast/edges, blueContrast/edges);
	check(redContrast/edges > .90 && blueContrast/edges > .90, "separate equal-luminance colored illumination");

	free(rgba);free(albedo);free(normals);free(motion);free(reactive);free(depth);
	s->reset=1;
}

// Dark colored texels alternate on one continuous, uniformly lit face. A
// filtered signal leaking out of a bright channel must stay bounded after
// reconstruction with the much darker material guide of its neighbor.
static void checkDarkMaterialEdges(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                   id<MTLTexture> depth, GiPixelParams p, bool raisedGuide) {
	const simd_float3 colors[] = {{.15,.22,.32},{.009,.004,.002},{.002,.03,.48},
	                              {0,.5,.0005},{.21,0,.31},{.5,.15,0}};
	const simd_float3 incident = {.4,.7,.9};
	const uint16_t code = (5u << 11u) | 2047u;
	unsigned w = (unsigned)scene.width, h = (unsigned)scene.height;
	_Float16 *material = calloc(4*w*h,sizeof(*material));
	_Float16 *albedo = calloc(4*s->w*s->h,sizeof(*albedo));
	_Float16 *reflected = calloc(4*s->w*s->h,sizeof(*reflected));
	for (unsigned y=0; y<h; y++) for (unsigned x=0; x<w; x++) {
		size_t at = 4*(x+w*y);
		simd_float3 color = colors[(x/3 + 3*(y/5)) % 6];
		for (int c=0; c<3; c++) material[at+c] = color[c];
		memcpy(material+at+3,&code,sizeof(code));
	}
	for (unsigned y=0; y<s->h; y++) for (unsigned x=0; x<s->w; x++) {
		unsigned rx = (x+.5)*w/s->w, ry = (y+.5)*h/s->h;
		size_t at = 4*(x+s->w*y);
		for (int c=0; c<3; c++) {
			albedo[at+c] = fmaxf((float)material[4*(rx+w*ry)+c], raisedGuide ? .125f : 0.f);
			reflected[at+c] = (float)albedo[at+c]*incident[c];
		}
		albedo[at+3] = reflected[at+3] = 1;
	}
	filterUpload(enc,s->material,material,8);
	filterUpload(enc,s->raw,reflected,8);
	filterUpload(enc,s->diffuse,albedo,8);
	id<MTLTexture> filtered = nil;
	for (unsigned frame=0; frame<64; frame++) {
		p.control.w = frame == 0;
		p.control.z = frame;
		filtered = giPixelDenoise(s,mc_frame_cmd(enc),&p, &g->current);
		finish(enc);
	}
	giPixelCompose(s,mc_frame_cmd(enc),&p,scene,depth,testGpu,
	               giCompositePipeline(s,scene.pixelFormat,false,false),filtered,&g->current,false);
	float *result = pixels(enc,scene);
	double error = 0, energy = 0;
	for (unsigned y=4; y+4<h; y++) for (unsigned x=4; x+4<w; x++) for (int c=0;c<3;c++) {
		size_t k = 4*(x+w*y)+c;
		double expected = (float)material[k]*incident[c], delta = result[k]-expected;
		error += delta*delta;
		energy += expected*expected;
	}
	double rms = sqrt(error/energy);
	printf("DARK-MATERIAL-EDGES backend=%d relative_RMS=%.5f\n",s->denoisedLast,rms);
	check(rms < (s->denoisedLast == 2 ? .50 : .15), "preserve dark patterned materials under uniform light");
	free(material);
	free(albedo);
	free(reflected);
	free(result);
}

// Verify the complete demodulate, denoise and remodulate path against a
// known uniform incident light, including a perfectly black color channel.
static void checkDarkReflectance(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene,
                                 id<MTLTexture> depth, GiPixelParams p, GiCell *cells, GiParams *gp, float z, int method) {
	// At the fixture camera distance the raster plane is the +Z face of layer six.
	// Publish the full face so every measured texel can receive traced lighting.
	int side = gp->info[0];
	memset(cells, 0, side*side*side*sizeof(*cells));
	for (int y = 0; y < side; y++) for (int x = 0; x < side; x++)
		cells[giIndex(x,y,6,side)] = (GiCell){.albedo = {.5,.5,.5,1}};
	publish(g, cells, gp);
	const float incident[3] = {.4f, .7f, .9f};
	const float colors[][3] = {{.2f,.4f,.7f}, {.009f,.005f,.002f},
	                           {.0003f,.001f,.003f}, {0,.0005f,.01f}};
	const _Float16 normal[4] = {0,0,1,0}, motion[2] = {0}, exposure = 1;
	const uint8_t zero = 0;
	const uint16_t encoded = (5u << 11u) | 2047u;
	p.screen = (simd_float4){scene.width, scene.height, s->w, s->h};
	p.prevViewProj = simd_inverse(p.invViewProj);
	p.movers = (simd_uint4){0};
	p.settings.y = 1;
	p.settings.z = method;
	clearDepth(enc, depth, z);
	fill(enc, s->rasterDepth, &z, 4);
	fill(enc, s->depth, &z, 4);
	fill(enc, s->normal, normal, 8);
	fill(enc, s->motion, motion, 4);
	fill(enc, s->reactive, &zero, 1);
	if (s->mask) fill(enc, s->mask, &zero, 1);
	if (s->exposure) fill(enc, s->exposure, &exposure, 2);

	double worstError = 0;
	for (unsigned i = 0; i < sizeof(colors)/sizeof(colors[0]); i++) {
		_Float16 guide[4] = {0,0,0,1}, reflected[4] = {0,0,0,1}, material[4] = {0};
		for (int c = 0; c < 3; c++) {
			material[c] = guide[c] = colors[i][c];
			reflected[c] = (float)guide[c] * incident[c];
		}
		memcpy(&material[3], &encoded, sizeof(encoded));
		fill(enc, s->material, material, 8);
		fill(enc, s->diffuse, guide, 8);
		fill(enc, s->raw, reflected, 8);
		id<MTLTexture> filtered = nil;
		for (unsigned frame = 0; frame < 64; frame++) {
			p.control.w = frame == 0;
			p.control.z = frame;
			filtered = giPixelDenoise(s, mc_frame_cmd(enc), &p, &g->current);
			finish(enc);
		}
		int expectedBackend = method == 0 ? 1 : method == 1 && s->denoiser ? 2 : 3;
		check(s->denoisedLast == expectedBackend, "dark-material test uses requested denoiser");
		giPixelCompose(s, mc_frame_cmd(enc), &p, scene, depth, testGpu,
		               giCompositePipeline(s, scene.pixelFormat, false, false), filtered, &g->current, false);
		float *output = pixels(enc, scene);
		size_t center = 4 * (scene.width/2 + scene.width * (scene.height/2));
		for (int c = 0; c < 3; c++) {
			double expected = (float)guide[c] * incident[c];
			double measured = output[center+c];
			check(isfinite(measured), "dark-material response is finite");
			if (expected == 0) check(measured == 0, "zero reflectance absorbs all incident light");
			else worstError = fmax(worstError, fabs(measured/expected - 1));
		}
		free(output);
	}
	printf("DARK-REFLECTANCE backend=%d max_relative_error=%.6f\n", s->denoisedLast, worstError);
	check(worstError < .01, "dark materials preserve constant diffuse illumination");
	checkDarkMaterialEdges(s,g,enc,scene,depth,p,method == 1 && s->denoiser);
}

// Alternate nearly one raster pixel of projection jitter on a stationary wall.
// At the upper edge the previous subpixel center can be outside the viewport.
static void checkProjectionBoundary(GiPixel *s, GiState *g, Enc *e, id<MTLTexture> scene,
                                    id<MTLTexture> depth, GiPixelParams p, int surfaceClass) {
	p.settings.z = 2;
	simd_float4x4 previous = p.projection, base = p.projection;
	float edgeAge[2] = {0}, interiorAge[2] = {0}, turned = 0;
	for (int frame = 0; frame <= 32; frame++) {
		p.projection = base;
		p.projection.columns[2].y = (frame & 1 ? .96f : -.96f) / scene.height;
		p.invViewProj = simd_inverse(simd_mul(p.projection, p.view));
		simd_float4x4 old = previous;
		if (frame == 32) old.columns[2].y = -12.f / scene.height;
		p.prevViewProj = simd_mul(old, p.view);
		p.control.z = frame + 1;
		p.control.w = frame == 0;
		check(mc_gipixel_resolve(s,g,e,scene,depth,&p) == 3, "resolve jitter at the frame boundary");
		float *history = pixels(e,s->filter.color[s->filter.read]);
		int x = s->w / 2;
		if (!frame) {
			float *normal = pixels(e, s->normal);
			check(normal[4*(x + s->w*(s->h-1)) + 3] == surfaceClass, "edge belongs to the expected near or distant terrain");
			free(normal);
		}
		float top = history[4*(x + s->w*(s->h-1)) + 3];
		if (frame >= 24 && frame < 32) {
			edgeAge[frame & 1] += top / 4;
			interiorAge[frame & 1] += history[4*(x + s->w*(s->h/2)) + 3] / 4;
		}
		if (frame == 32) turned = top;
		free(history);
		previous = p.projection;
	}
	printf("EDGE class=%d top_age=[%.2f %.2f] inner_age=[%.2f %.2f] real_cut=%.2f\n", surfaceClass,
	       edgeAge[0], edgeAge[1], interiorAge[0], interiorAge[1], turned);
	check(edgeAge[0] == interiorAge[0] && edgeAge[1] == interiorAge[1] && edgeAge[0] > 20,
	      "stationary edge history matches the interior under projection jitter");
	check(turned == 1, "a newly exposed offscreen surface resets on a real view change");
}

// Illumination at a bright texel must survive when projection jitter lands
// every reduced-grid observation on a black channel of the same surface.
static void checkPrimaryTexture(GiPixel *s, GiState *g, Enc *e, GiPixelParams p,
								id<MTLTexture> scene, id<MTLTexture> depth) {
	const int w = scene.width, h = scene.height, length = w * h;
	_Float16 *material = malloc(length * 4 * sizeof(*material));
	bool *observed = calloc(length, sizeof(*observed));
	float *reference = NULL;
	for (int y = 0; y < s->h; y++) for (int x = 0; x < s->w; x++) {
		int sx = floorf((x + .5f) * w / s->w), sy = floorf((y + .5f) * h / s->h);
		observed[sx + w * sy] = true;
	}
	for (int pattern = 0; pattern < 3; pattern++) {
		for (int i = 0; i < length; i++) {
			material[4*i] = .375; material[4*i+1] = .625; material[4*i+2] = .25;
			if (observed[i] && pattern == 1) material[4*i] = material[4*i+1] = material[4*i+2] = 0;
			if (observed[i] && pattern == 2) material[4*i + ((i/w + i%w)/2)%3] = 0;
			uint16_t payload = (5u << 11) | 2047u;
			memcpy(material + 4*i+3, &payload, sizeof(payload));
		}
		filterUpload(e, s->material, material, 8);
		for (int frame = 0; frame < 16; frame++) {
			p.control.z = 13 + frame; p.control.w = frame == 0;
			check(mc_gipixel_resolve(s, g, e, scene, depth, &p) == 3, "trace colored diffuse illumination through the compute denoiser");
			finish(e);
		}
		float *result = pixels(e, scene);
		if (!pattern) { reference = result; continue; }
		double error = 0, energy = 0;
		float black = 0;
		for (int y = h/5; y < 4*h/5; y++) for (int x = w/5; x < 4*w/5; x++) {
			int i = x + y*w;
			for (int c = 0; c < 3; c++) {
				int k = 4*i+c;
				if (!material[k]) black = fmaxf(black, fabsf(result[k]));
				if (observed[i]) continue;
				double delta = result[k] - reference[k];
				error += delta*delta;
				energy += reference[k]*reference[k];
			}
		}
		check(energy > .1, "the unchanged bright texels see diffuse illumination");
		printf("PRIMARY-TEXTURE pattern=%d relative_rgb_error=%.6f black_peak=%.6f\n", pattern, sqrt(error/energy), black);
		check(sqrt(error/energy) < .002 && black < .0005, "black texels retain their color and supply light to bright neighbors");
		free(result);
	}
	free(reference); free(material); free(observed);
}

// A long, settled estimate should follow a gradual lighting change even when
// no single frame crosses the renderer's cut threshold.
static void steadyLightResponse(GiPixel *s, GiState *g, Enc *e, GiPixelParams p, float z) {
	const _Float16 white[4]={1,1,1,1}, normal[4]={0,0,1,0}, still[2]={0,0};
	const uint8_t zero=0;
	fill(e,s->normal,normal,8); fill(e,s->depth,&z,4); fill(e,s->diffuse,white,8);
	fill(e,s->raw,white,8); fill(e,s->motion,still,4); fill(e,s->reactive,&zero,1);
	p.screen.zw=(simd_float2){s->w,s->h};
	p.prevViewProj=simd_inverse(p.invViewProj);
	p.movers=(simd_uint4){0}; p.settings.y=1; p.settings.z=2;
	p.lightDir=(simd_float4){0,1,0,0}; p.sun.xyz=(simd_float3){1,1,1};
	int center=4*(s->w/2+s->w*(s->h/2));
	float age=0, lag=0, turning=0, edited=0;
	for(int frame=0;frame<=426;frame++) {
		@autoreleasepool {
			p.control.w=frame==0; p.control.z=frame;
			float value=frame<335 ? 1 : fmaxf(.55f,1-.005f*(frame-334));
			p.sky.xyz=(simd_float3){value,value,value};
			if(frame>=335) {
				_Float16 raw[4]={value,value,value,1};
				fill(e,s->raw,raw,8);
			}
			if(frame==425) p.lightDir.xyz=(simd_float3){sinf(.003),cosf(.003),0};
			if(frame==426) {
				const uint8_t changed=255;const _Float16 unlit[4]={0,0,0,1};
				fill(e,s->raw,unlit,8);fill(e,s->reactive,&changed,1);
			}
			giPixelDenoise(s,mc_frame_cmd(e),&p,&g->current);
			if(frame==333 || frame==408 || frame>=425) {
				float *history=pixels(e,s->filter.color[s->filter.read]);
				if(frame==333) age=history[center+3];
				if(frame==408) lag=fabsf(history[center]-value)/value;
				if(frame==425) turning=history[center+3];
				if(frame==426) edited=fmaxf(history[center],fabsf(history[center+3]-1));
				free(history);
			} else if(!(frame%12)) finish(e);
		}
	}
	printf("STEADY-LIGHT settled_age=%.1f sky_ramp_relative_lag=%.4f rotating_sun_age=%.1f edit_error=%.4f\n",age,lag,turning,edited);
	check(age>=319 && lag<.075 && turning<=8.1 && edited==0,
	      "fixed planes converge, follow daylight and reject edited light immediately");
}
