// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Build this table off the render thread. Each receiver tile has a distribution over occupied emitter bins.
// Tiles span 8 blocks at widths up to 64 and 16 blocks at width 96. The worst case is 512 × 512 bins (4 MiB).
typedef struct {
	double flux, prefix;
	simd_double3 fluxPosition, minimum, maximum;
	uint32_t count, column, first, cursor;
} GiEmitterBin;
static uint32_t giEmitterTile(const GiLight *light, uint32_t tiles, uint32_t shift) {
	simd_uint3 pos =
	    simd_make_uint3((uint32_t)light->position.x, (uint32_t)light->position.y, (uint32_t)light->position.z) >>
	    shift;
	return pos.x + tiles * (pos.y + tiles * pos.z);
}
// The six directional receiver distributions share the same within-bin CDFs.
// Record the centroid and axial extent of opaque surfaces actually visible from
// a tile. In particular, a boundary wall belongs to the tile on its air side.
typedef struct {
	simd_float3 sum;
	float minimum, maximum;
	uint32_t count;
} GiReceiverPatch;

static void giRecordPatch(GiReceiverPatch *patches, simd_int3 air, int axis, int sign, int shift, int tiles) {
	simd_int3 tile = air >> shift;
	uint32_t row = tile.x + tiles*(tile.y + tile.z*tiles);
	GiReceiverPatch *patch = patches + row*6 + 2*axis + (sign>0);
	simd_float3 position = __builtin_convertvector(air,simd_float3)+.5f;
	position[axis] -= .5f*sign;
	float projected = sign*position[axis];
	if (!patch->count) patch->minimum = patch->maximum = projected;
	patch->minimum = fminf(patch->minimum,projected);
	patch->maximum = fmaxf(patch->maximum,projected);
	patch->sum += position;
	patch->count++;
}

static GiReceiverPatch *giReceiverPatches(GiGrid grid, uint32_t n, uint32_t shift, uint32_t tiles) {
	size_t cells = (size_t)n*n*n;
	uint8_t *solid = malloc(cells);
	GiReceiverPatch *patches = calloc(tiles*tiles*tiles*6,sizeof(*patches));
	if (!solid || !patches) { free(solid); free(patches); return NULL; }
	for (size_t i=0; i<cells; i++) {
		float kind = giGridCell(grid,(uint32_t)i)->albedo[3];
		solid[i] = kind==1 ? 1 : kind<0 ? 2 : 0;
	}
	int stride[3]={1,(int)n,(int)(n*n)};
	for (int z=0; z<n; z++) for (int y=0; y<n; y++) for (int x=0; x<n; x++) {
		int index=x+n*(y+n*z);
		simd_int3 p={x,y,z};
		for (int axis=0; axis<3; axis++) {
			if (p[axis]+1>=n) continue;
			uint8_t a=solid[index],b=solid[index+stride[axis]];
			if ((a|b)!=1 || a==b) continue;
			simd_int3 air=p;
			if (a) air[axis]++;
			giRecordPatch(patches,air,axis,a?1:-1,shift,tiles);
		}
	}
	free(solid);
	return patches;
}

static void giFillBinRow(GiLightBin *row, GiEmitterBin *bins, const uint32_t *occupied, uint32_t columns,
						 double tileSize, simd_double3 center, int face, const GiReceiverPatch *patch) {
	double total=0;
	for (uint32_t col=0; col<columns; col++) {
		const GiEmitterBin *bin=&bins[occupied[col]];
		simd_double3 delta=bin->fluxPosition-center;
		double distance2=.25*tileSize*tileSize + simd_dot(delta,delta);
		double weight=bin->flux/distance2;
		if (patch) {
			int axis=face/2, sign=(face&1)?1:-1;
			double lo=(sign>0?bin->minimum[axis]:-bin->maximum[axis])-patch->maximum;
			double hi=(sign>0?bin->maximum[axis]:-bin->minimum[axis])-patch->minimum;
			// Integrate the positive projected separation over its interval. The
			// global mixture below preserves support for small or unobserved faces.
			double positive=hi<=0 ? 0 : lo>=0 ? sign*delta[axis] : .5*hi*hi/(hi-lo);
			weight*=fmax(.005,fmin(1.0,positive/sqrt(distance2)));
		}
		row[col]=(GiLightBin){0,(float)weight,bin->first,bin->count};
		total+=weight;
	}
	double cdf=0;
	for (uint32_t col=0; col<columns; col++) {
		double probability=.95*row[col].probability/total+.05*bins[occupied[col]].flux;
		row[col].probability=probability;
		cdf+=probability;
		row[col].cdf=col+1==columns?1.0:cdf;
	}
}
static void giBuildLightBins(id<MTLDevice> device, GiScene *scene, GiGrid grid) {
	if (scene->lightCount < 8) return;
	uint32_t shift = giLightTileShift(scene->params.info[0]), tileSize = 1u << shift;
	uint32_t tiles = scene->params.info[0] >> shift;
	uint32_t volume = tiles * tiles * tiles, columns = 0;
	GiEmitterBin bins[512] = {0};
	GiLight *lights = scene->lights.contents;
	for (uint32_t i=0;i<scene->lightCount;i++) {
		GiEmitterBin *bin = &bins[giEmitterTile(lights + i, tiles, shift)];
		uint32_t previous=bin->count++;
		simd_double3 at=__builtin_convertvector(lights[i].position.xyz,simd_double3);
		simd_double3 extent=lights[i].position.w>0?(simd_double3){.5,.5*lights[i].position.w,.5}:0;
		if (!previous) {
			bin->column=columns++;
			bin->minimum=at-extent; bin->maximum=at+extent;
		} else {
			bin->minimum=simd_min(bin->minimum,at-extent); bin->maximum=simd_max(bin->maximum,at+extent);
		}
		double flux=lights[i].areaDistribution.y;
		bin->flux+=flux;
		bin->fluxPosition+=simd_make_double3(lights[i].position.x,lights[i].position.y,lights[i].position.z)*flux;
	}
	if (columns < 2) return;
	GiReceiverPatch *patches=giReceiverPatches(grid,scene->params.info[0],shift,tiles);
	uint32_t rows=volume;
	if (patches) for (uint32_t i=0; i<volume*6; i++) rows+=patches[i].count>0;
	// Keep the complete selection lookup within eight MiB on a heavily modded scene.
	if (rows==volume || (size_t)rows*columns*sizeof(GiLightBin) + volume*6*sizeof(uint16_t) > 8*1024*1024) {
		free(patches); patches=NULL; rows=volume;
	}
	size_t header=patches ? volume*6*sizeof(uint16_t) : 0;
	id<MTLBuffer> selections=[device newBufferWithLength:header+(size_t)rows*columns*sizeof(GiLightBin) options:MTLResourceStorageModeShared];
	id<MTLBuffer> members=[device newBufferWithLength:scene->lightCount*sizeof(GiLightReference) options:MTLResourceStorageModeShared];
	if (!selections||!members) { free(patches); [selections release]; [members release]; return; } // The global flux distribution is always valid.
	GiLightReference *refs=members.contents;
	uint32_t first=0;
	uint32_t occupied[512];
	for(uint32_t i=0;i<volume;i++){
		if(!bins[i].count)continue;
		bins[i].first=first;
		first+=bins[i].count;
		occupied[bins[i].column]=i;
	}
	for (uint32_t i=0;i<scene->lightCount;i++) {
		GiEmitterBin *bin = &bins[giEmitterTile(lights + i, tiles, shift)];
		double conditional=lights[i].areaDistribution.y/bin->flux;
		lights[i].areaDistribution.z=conditional;
		lights[i].areaDistribution.w=bin->column;
		bin->prefix+=conditional;
		uint32_t destination=bin->first+bin->cursor++;
		refs[destination]=(GiLightReference){i,bin->cursor==bin->count?1.0:bin->prefix};
	}
	for (uint32_t col=0;col<columns;col++){
		GiEmitterBin *bin=&bins[occupied[col]];
		bin->fluxPosition/=bin->flux;
	}
	GiLightBin *table=(GiLightBin *)((char *)selections.contents+header);
	uint16_t *selectionIndex=selections.contents;
	uint32_t next=volume;
	for (uint32_t t=0; t<volume; t++) {
		simd_double3 center=tileSize*(simd_make_double3(t%tiles,t/tiles%tiles,t/(tiles*tiles))+.5);
		giFillBinRow(table+t*columns,bins,occupied,columns,tileSize,center,0,NULL);
		if (!patches) continue;
		for (int face=0; face<6; face++) {
			const GiReceiverPatch *patch=patches+t*6+face;
			selectionIndex[t*6+face]=(uint16_t)(patch->count ? next : t);
			if (!patch->count) continue;
			simd_double3 pos=__builtin_convertvector(patch->sum,simd_double3)/patch->count;
			giFillBinRow(table+next*columns,bins,occupied,columns,tileSize,pos,face,patch);
			next++;
		}
	}
	free(patches);
	scene->directionalBins=header!=0;
	scene->binCount=columns;
	scene->lightBins=selections;
	scene->lightReferences=members;
}
