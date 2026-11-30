// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Build this table off the render thread. Each receiver tile has a distribution over occupied emitter bins.
// A tile spans 8 blocks at scene widths up to 64, or 16 blocks at width 96. The spatial rows use at most 4 MiB.
// The optional surface-oriented rows share the eight MiB selection-table budget below.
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

static uint8_t giReceiverOccupancy(const GiCell *cell) {
	float kind = cell->albedo[3];
	return kind == 1 ? 1 : kind < 0 ? 2 : 0;
}

static GiReceiverPatch *giReceiverPatches(GiGrid grid, uint32_t n, uint32_t shift, uint32_t tiles,
                                          uint8_t **occupancy) {
	size_t cells = (size_t)n*n*n;
	uint8_t *solid = malloc(cells);
	GiReceiverPatch *patches = calloc(tiles*tiles*tiles*6,sizeof(*patches));
	if (!solid || !patches) { free(solid); free(patches); return NULL; }
	for (size_t i=0; i<cells; i++)
		solid[i] = giReceiverOccupancy(giGridCell(grid,(uint32_t)i));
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
	*occupancy = solid;
	return patches;
}

// A receiver patch and a group of emitters both have finite extent. A few samples of
// their centre line can suggest a wall between them, but cannot prove occlusion.
// Keep support in both the conditional estimate and the global flux mixture. The
// selected light still traces exact visibility, including cutouts and transmitting media.
static double giBinVisibility(simd_double3 origin, simd_double3 delta, const uint8_t *occupancy, uint32_t side) {
	double span = simd_reduce_max(simd_abs(delta));
	if (span < 2) return 1;
	unsigned steps = (unsigned)fmin(12,ceil(span));
	simd_double3 step = delta/(steps+1);
	for (unsigned i=1; i<=steps; i++) {
		simd_uint3 cell = __builtin_convertvector(origin+i*step,simd_uint3);
		if (occupancy[cell.x + side*(cell.y + side*cell.z)] == 1) return .18;
	}
	return 1;
}

static void giFillBinRow(GiLightBin *row, GiEmitterBin *bins, const uint32_t *occupied, uint32_t columns,
						 double tileSize, simd_double3 center, int face, const GiReceiverPatch *patch,
                        const uint8_t *occupancy, uint32_t side) {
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
			if (occupancy) weight*=giBinVisibility(center,delta,occupancy,side);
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
// Only solid, empty and unknown cells influence the receiver patches and occlusion
// weights. Texture edits and changes to other material channels leave these tables exact.
static bool giReuseLightBins(const GiScene *old, GiScene *next, GiGrid grid,
                             const GiSectionRevisions *oldSections, const GiSectionRevisions *newSections) {
	uint32_t n = next->params.info[0];
	if (!old->binCount || old->lightCount != next->lightCount || old->params.info[0] != n ||
	    memcmp(old->params.worldOrigin,next->params.worldOrigin,sizeof(next->params.worldOrigin)))
		return false;
	const GiLight *before = old->lights.contents, *after = next->lights.contents;
	// The last two floats hold the bin membership, assigned by the previous build.
	size_t sourceBytes = offsetof(GiLight,areaDistribution) + 2*sizeof(float);
	for (uint32_t i=0; i<next->lightCount; i++)
		if (memcmp(before+i,after+i,sourceBytes)) return false;
	GiGrid previousGrid = giGrid(old->cells.contents);
	uint32_t side = n/16;
	for (uint32_t section=0; section<side*side*side; section++) {
		if (oldSections->cells[section] == newSections->cells[section]) continue;
		uint32_t base = 16*(section%side + n*(section/side%side + n*(section/(side*side))));
		for (uint32_t z=0; z<16; z++) for (uint32_t y=0; y<16; y++) for (uint32_t x=0; x<16; x++) {
			uint32_t i = base + x + n*(y+n*z);
			if (giReceiverOccupancy(giGridCell(previousGrid,i)) != giReceiverOccupancy(giGridCell(grid,i)))
				return false;
		}
	}
	[next->lights release];
	next->lights = [old->lights retain];
	next->lightBins = [old->lightBins retain];
	next->lightReferences = [old->lightReferences retain];
	next->binCount = old->binCount;
	next->directionalBins = old->directionalBins;
	next->localPoints = old->localPoints;
	return true;
}

// Score light arriving at the six faces of each two-block cell. A nearby point
// must supply at least 40% of the estimated local power to receive its own
// proposal. The estimate chooses a sampling distribution. It never sets visibility.
static bool giNominateScoredPoints(uint16_t *indices, const GiLight *lights, uint32_t count, uint32_t side,
                                  float **keepScores) {
	const uint32_t entries = 6 * side * side * side;
	memset(indices, 0, entries * sizeof(*indices));
	float *best = calloc(2 * entries, sizeof(*best));
	if (!best) return false;
	float *total = best + entries;
	const simd_int3 last = {(int)side-1, (int)side-1, (int)side-1};
	for (uint32_t i = 0; i < count; i++) {
		simd_float3 emitter = lights[i].position.xyz;
		bool point = lights[i].position.w == 0;
		float power = simd_dot(lights[i].power.xyz, (simd_float3){.2126f, .7152f, .0722f});
		simd_int3 lo = simd_max((simd_int3){0}, __builtin_convertvector((emitter-7.f)*.5f, simd_int3));
		simd_int3 hi = simd_min(last, __builtin_convertvector((emitter+7.f)*.5f, simd_int3));
		for (int z = lo.z; z <= hi.z; z++) for (int y = lo.y; y <= hi.y; y++) for (int x = lo.x; x <= hi.x; x++) {
			simd_float3 delta = emitter - (simd_float3){2*x+1, 2*y+1, 2*z+1};
			float d2 = fmaxf(.75f, simd_length_squared(delta));
			if (d2 > 49) continue;
			float intensity = power * (point ? 1.f : 1.5f) / (d2 * sqrtf(d2));
			uint32_t row = 6 * (x + side * (y + side*z));
			for (uint32_t face = 0; face < 6; face++) {
				float forward = (face & 1) ? delta[face/2] : -delta[face/2];
				float weight = intensity * (.5f + forward);
				total[row+face] += fmaxf(0.f, weight);
				if (point && weight > .035f && weight > best[row+face]) {
					best[row+face] = weight;
					indices[row+face] = (uint16_t)(i + 1);
				}
			}
		}
	}
	bool active = false;
	for (uint32_t i = 0; i < entries; i++) {
		if (best[i] < .4f * total[i]) indices[i] = 0;
		active |= indices[i] != 0;
	}
	if (keepScores) *keepScores=best;
	else free(best);
	return active;
}
static bool giNominateLocalPoints(uint16_t *indices, const GiLight *lights, uint32_t count, uint32_t side) {
	return giNominateScoredPoints(indices,lights,count,side,NULL);
}
// A plane of full opaque voxels between the whole two-block receiver cell and
// a point blocks every segment between them. The swept axis-aligned rectangle
// deliberately overestimates their footprint: openings and partial blocks
// retain the original nomination, and the shader always traces real visibility.
static bool giPointBehindWall(const uint8_t *occupancy, uint32_t n, simd_uint3 cell, simd_uint3 light) {
	simd_uint3 low = cell * 2, high = low + 1;
	simd_uint3 footprintLow = simd_min(low,light), footprintHigh = simd_max(high,light);
	const uint32_t stride[3] = {1,n,n*n};
	for (uint32_t axis=0; axis<3; axis++) {
		uint32_t first, end;
		if (light[axis] > high[axis]) { first=high[axis]+1; end=light[axis]; }
		else { first=light[axis]+1; end=low[axis]; }
		if (first >= end) continue;
		uint32_t a=(axis+1)%3, b=(axis+2)%3;
		uint32_t corner=footprintLow[a]*stride[a]+footprintLow[b]*stride[b];
		uint32_t width=footprintHigh[a]-footprintLow[a]+1, height=footprintHigh[b]-footprintLow[b]+1;
		for (uint32_t plane=first; plane<end; plane++) {
			const uint8_t *start=occupancy+corner+plane*stride[axis];
			if (*start != 1) continue;
			bool solid=true;
			for (uint32_t y=0; y<height && solid; y++)
				for (uint32_t x=0; x<width; x++)
					if (start[x*stride[a]+y*stride[b]] != 1) { solid=false; break; }
			if (solid) return true;
		}
	}
	return false;
}

static bool giDropBlockedLocalPoints(uint16_t *indices, const GiLight *lights,
                                     uint32_t side, const uint8_t *occupancy) {
	bool active=false;
	for (uint32_t z=0; z<side; z++) for (uint32_t y=0; y<side; y++) for (uint32_t x=0; x<side; x++) {
		uint16_t *faces=indices+6*(x+side*(y+side*z));
		if (!(faces[0]|faces[1]|faces[2]|faces[3]|faces[4]|faces[5])) continue;
		uint32_t tested=0;
		for (uint32_t face=0; face<6; face++) {
			uint16_t entry=faces[face];
			if (!entry || (tested & (1u<<face))) continue;
			simd_uint3 light=__builtin_convertvector(lights[entry-1].position.xyz,simd_uint3);
			bool blocked=giPointBehindWall(occupancy,side*2,(simd_uint3){x,y,z},light);
			active |= !blocked;
			for (uint32_t other=face; other<6; other++) if (faces[other]==entry) {
				tested |= 1u<<other;
				if (blocked) faces[other]=0;
			}
		}
	}
	return active;
}
// A compact rectangular set is a proposal over real point sources, including
// the adjacent cells of a Nether portal. RGB and distance still come from the
// sampled source. Only complete equal-power rectangles can be integrated as a group.
enum { GI_POINT_GROUPS = 64, GI_POINT_GROUP_TAG = 0x8000 };
typedef struct { uint32_t lower, upperCount; uint16_t source[16]; } GiPointGroup;
_Static_assert(sizeof(GiPointGroup)==40,"GI point group ABI");
static uint32_t giGroupPack(simd_uint3 p) { return p.x | (p.y<<8) | (p.z<<16); }
static simd_uint3 giGroupUnpack(uint32_t p) { return (simd_uint3){p&255,(p>>8)&255,(p>>16)&255}; }
static uint32_t giGroupMember(const GiLight *lights, uint32_t count, uint32_t cell, simd_float3 power,
                              const uint8_t *assigned) {
	uint32_t lo=0,hi=count;
	while (lo<hi) { uint32_t mid=(lo+hi)/2; if ((uint32_t)lights[mid].distribution.z<cell) lo=mid+1; else hi=mid; }
	if (lo==count || (uint32_t)lights[lo].distribution.z!=cell || assigned[lo] || lights[lo].position.w!=0 ||
	    simd_any(lights[lo].power.xyz!=power)) return UINT32_MAX;
	return lo;
}
static uint32_t giFindPointGroups(GiPointGroup *groups, const GiLight *lights, uint32_t count, uint32_t n) {
	uint8_t assigned[4096]={0};
	if (count>sizeof(assigned)) return 0;
	uint32_t found=0, stride[3]={1,n,n*n};
	for (uint32_t i=0; i<count && found<GI_POINT_GROUPS; i++) {
		if (assigned[i] || lights[i].position.w!=0) continue;
		simd_uint3 base=__builtin_convertvector(lights[i].position.xyz,simd_uint3);
		uint32_t cell=(uint32_t)lights[i].distribution.z, best=0;
		GiPointGroup *g=groups+found;
		for (uint32_t a=0; a<2; a++) for (uint32_t b=a+1; b<3; b++) {
			uint32_t width=MIN(4u,n-base[a]), height=MIN(4u,n-base[b]);
			if (width<2 || height<2) continue;
			uint16_t members[4][4];
			for (uint32_t y=0; y<height; y++) {
				for (uint32_t x=0; x<width; x++) {
					uint32_t member=giGroupMember(lights,count,cell+x*stride[a]+y*stride[b],lights[i].power.xyz,assigned);
					if (member==UINT32_MAX) { width=x; break; }
					members[y][x]=(uint16_t)member;
				}
				if (width<2) break;
				uint32_t size=width*(y+1);
				if (!y || size<=best) continue;
				best=size;
				simd_uint3 high=base; high[a]+=width-1; high[b]+=y;
				g->lower=giGroupPack(base);g->upperCount=giGroupPack(high)|(size<<24);
				for (uint32_t v=0;v<=y;v++) memcpy(g->source+v*width,members[v],width*sizeof(uint16_t));
			}
		}
		if (best) {
			for (uint32_t j=0;j<best;j++) assigned[g->source[j]]=1;
			found++;
		}
	}
	return found;
}

// Reuse the original scratch arrays: [0,entries) tracks the strongest
// surviving group, [entries,2*entries) already contains total local power.
static bool giNominatePointGroups(uint16_t *indices,const GiLight *lights,uint32_t side,const uint8_t *occupancy,
                                  const GiPointGroup *groups,uint32_t count,float *scores) {
	uint32_t entries=6*side*side*side;
	const float *total=scores+entries;
	memset(scores,0,entries*sizeof(float));
	bool active=false;
	for (uint32_t g=0;g<count;g++) {
		const GiPointGroup *group=groups+g;
		simd_uint3 low=giGroupUnpack(group->lower), high=giGroupUnpack(group->upperCount);
		uint32_t members=group->upperCount>>24;
		simd_uint3 first=(simd_max(low,(simd_uint3){7,7,7})-7)/2;
		simd_uint3 last=simd_min((high+8)/2,(simd_uint3){side-1,side-1,side-1});
		float power=simd_dot(lights[group->source[0]].power.xyz,(simd_float3){.2126f,.7152f,.0722f});
		for (uint32_t z=first.z;z<=last.z;z++) for (uint32_t y=first.y;y<=last.y;y++) for(uint32_t x=first.x;x<=last.x;x++) {
			uint32_t row=6*(x+side*(y+side*z));
			float weight[6]={0};
			simd_uint3 cell={x,y,z};
			simd_float3 center=__builtin_convertvector(cell*2+1,simd_float3);
			for (uint32_t member=0;member<members;member++) {
				simd_float3 p=lights[group->source[member]].position.xyz, delta=p-center;
				float d2=fmaxf(.75f,simd_length_squared(delta));
				if (d2>49 || giPointBehindWall(occupancy,2*side,cell,__builtin_convertvector(p,simd_uint3))) continue;
				float intensity=power/(d2*sqrtf(d2));
				for (uint32_t f=0;f<6;f++) weight[f]+=intensity*fmaxf(0,.5f+((f&1)?delta[f/2]:-delta[f/2]));
			}
			for (uint32_t f=0;f<6;f++) {
				uint32_t slot=row+f;
				if ((indices[slot] && indices[slot]<GI_POINT_GROUP_TAG) || weight[f]<.4f*total[slot] ||
				    weight[f]<=fmaxf(.035f,scores[slot])) continue;
				scores[slot]=weight[f];indices[slot]=(uint16_t)(GI_POINT_GROUP_TAG|g);active=true;
			}
		}
	}
	return active;
}
// With no competing stationary emitters, a filled panel needs neither a spatial
// selection table nor an index buffer. Its sources already have voxel scan order.
static bool giSolePointPanel(const GiScene *scene) {
	uint32_t count = scene->lightCount;
	if (count < 4 || count > 16 || scene->areaLightCount) return false;
	GiPointGroup groups[GI_POINT_GROUPS];
	return giFindPointGroups(groups, scene->lights.contents, count, scene->params.info[0]) == 1 &&
	       (groups[0].upperCount >> 24) == count;
}
static void giBuildLightBins(id<MTLDevice> device, GiScene *scene, GiGrid grid) {
	if (scene->lightCount < 8) {
		scene->solePointPanel = giSolePointPanel(scene);
		return;
	}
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
	if (columns < 2) {
		scene->solePointPanel = giSolePointPanel(scene);
		return;
	}
	uint8_t *occupancy = NULL;
	GiReceiverPatch *patches=giReceiverPatches(grid,scene->params.info[0],shift,tiles,&occupancy);
	uint32_t rows=volume;
	if (patches) for (uint32_t i=0; i<volume*6; i++) rows+=patches[i].count>0;
	// Keep the complete selection lookup within eight MiB on a heavily modded scene.
	if (rows==volume || (size_t)rows*columns*sizeof(GiLightBin) + volume*6*sizeof(uint16_t) > 8*1024*1024) {
		free(patches); patches=NULL; rows=volume;
	}
	size_t header=patches ? volume*6*sizeof(uint16_t) : 0;
	size_t selectionBytes = header + (size_t)rows * columns * sizeof(GiLightBin);
	size_t memberBytes = scene->lightCount * sizeof(GiLightReference);
	uint32_t localSide = scene->params.info[0] / 2;
	size_t localBytes = (size_t)6 * localSide * localSide * localSide * sizeof(uint16_t);
	// Bound the off-thread work to about two million source/cell pairs even in
	// a densely modded scene, and share the existing eight MiB lookup budget.
	if (!occupancy || scene->lightCount > 4096 || scene->areaLightCount == scene->lightCount ||
	    selectionBytes + memberBytes + localBytes > 8*1024*1024) localBytes = 0;
	GiPointGroup groups[GI_POINT_GROUPS]={0};
	uint32_t groupsUsed=localBytes?giFindPointGroups(groups,lights,scene->lightCount,scene->params.info[0]):0;
	size_t groupBytes=groupsUsed*sizeof(GiPointGroup);
	if (selectionBytes+memberBytes+localBytes+groupBytes>8*1024*1024) { groupsUsed=0; groupBytes=0; }
	id<MTLBuffer> selections=[device newBufferWithLength:selectionBytes options:MTLResourceStorageModeShared];
	id<MTLBuffer> members=[device newBufferWithLength:memberBytes+localBytes+groupBytes options:MTLResourceStorageModeShared];
	if (!members && groupBytes) {
		groupsUsed=0;groupBytes=0;
		members=[device newBufferWithLength:memberBytes+localBytes options:MTLResourceStorageModeShared];
	}
	if (!members && localBytes) {
		localBytes = 0;
		members = [device newBufferWithLength:memberBytes options:MTLResourceStorageModeShared];
	}
	if (!selections||!members) { free(occupancy); free(patches); [selections release]; [members release]; return; } // The global flux distribution is always valid.
	GiLightReference *refs=members.contents;
	if (localBytes) {
		uint16_t *indices = (uint16_t *)(refs + scene->lightCount);
		float *scores=NULL;
		scene->localPoints = groupsUsed ? giNominateScoredPoints(indices,lights,scene->lightCount,localSide,&scores)
		                               : giNominateLocalPoints(indices,lights,scene->lightCount,localSide);
		if (scene->localPoints)
			scene->localPoints = giDropBlockedLocalPoints(indices,lights,localSide,occupancy);
		if (scores) {
			if (giNominatePointGroups(indices,lights,localSide,occupancy,groups,groupsUsed,scores)) {
				memcpy((char*)indices+localBytes,groups,groupBytes);
				scene->localPoints=true;
			}
			free(scores);
		}
	}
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
		giFillBinRow(table+t*columns,bins,occupied,columns,tileSize,center,0,NULL,NULL,0);
		if (!patches) continue;
		for (int face=0; face<6; face++) {
			const GiReceiverPatch *patch=patches+t*6+face;
			selectionIndex[t*6+face]=(uint16_t)(patch->count ? next : t);
			if (!patch->count) continue;
			simd_double3 pos=__builtin_convertvector(patch->sum,simd_double3)/patch->count;
			giFillBinRow(table+next*columns,bins,occupied,columns,tileSize,pos,face,patch,occupancy,scene->params.info[0]);
			next++;
		}
	}
	free(occupancy);
	free(patches);
	scene->directionalBins=header!=0;
	scene->binCount=columns;
	scene->lightBins=selections;
	scene->lightReferences=members;
}
