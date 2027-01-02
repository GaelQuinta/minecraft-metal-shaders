// Our own near terrain (mcopt.metal.own, -Dmcopt.own=true): its library, the per-frame cull (a compute pass in the pre command
// buffer, as the far terrain's) and the two instanced indirect draws (solid, cutout) into the level's open render encoder.
// Only called with -Dmcopt.own; the backend's own paths never reach it.
#import "mcmetal.h"
#include <string.h>
#include <os/lock.h>
#include <stdatomic.h>

#define OWN_MAX_LAYOUTS 64

typedef struct {
	MTLPixelFormat colors[MAX_COLORS];
	MTLPixelFormat depth;
	int colorCount;
	int cutout;
	id<MTLRenderPipelineState> pso;
	id<MTLLibrary> stageLibrary; // borrowed until mco_shade_quality clears the shaded layouts
	int shadeFs;  // mcopt-shade: the shade fragment library's key this state was built with, -1 own's own stages
	bool waterGi;
	bool waterReflect; // (the traced water mirror's variant: constant 44, only while mcopt.shade.ptgi.test.reflections runs)
	bool farRange; // (the capture variant's guide rule at the near scene's face: constant 54, only while mcopt.shade.ptgi.test.farRange runs)
	bool glassReflect; // (the traced glass mirror's variant: constant 50, only while mcopt.shade.ptgi.test.reflections.glass runs)
	bool waterRefract; // (the refracted view's variant: constant 63, only while mcopt.shade.ptgi.test.refraction runs)
	bool waterCaustics; // (the caustics variant: constant 65, only while mcopt.shade.ptgi.test.caustics runs)
	bool refractSun; // (the sun under water bent: constant 70 in the opaque GI stages, only while the refraction switch has water)
	bool translucentGi; // (traced light on translucent surfaces: constant 66, only while mcopt.shade.ptgi.test.translucents has a volume)
} OwnLayout;

typedef struct {
	Ctx *ctx;
	id<MTLLibrary> library;
	id<MTLComputePipelineState> reset, cull, finish, clearVis, hiz0, hizn, occ, finishB;
	id<MTLComputePipelineState> qReset, qSize, qA, qB, qFinish, clearWords;  // the per-quad path
	id<MTLComputePipelineState> hizTile, hizPad;  // the tiled pyramid (-Dmcopt.own.hizTile)
	// solid-section occlusion (-Dmcopt.own.solidOcc): the occluder depth (uint per texel), its pyramid, this frame's parameters
	id<MTLComputePipelineState> soClear, soRaster, soMip0, soFill;
	id<MTLComputePipelineState> qStat;  // the drawn-quad tally (-Dmcopt.own.qstats)
	id<MTLComputePipelineState> qrecVerify;  // records vs their 64-byte copies (-Dmcopt.own.mesh.qrecVerify)
	id<MTLComputePipelineState> qPre;   // the exact per-quad prefilter (-Dmcopt.own.prefilter)
	id<MTLComputePipelineState> cullR;  // the cull a thread per record (-Dmcopt.own.cullR)
	id<MTLComputePipelineState> qBu, qSize2, qBq;  // phase B in two passes (-Dmcopt.own.quads.units)
	id<MTLComputePipelineState> qBf;               // phase B with its reads batched (-Dmcopt.own.quads.flat)
	id<MTLComputePipelineState> hizTop;            // the pyramid's top levels in one dispatch (-Dmcopt.own.hizTop)
	id<MTLComputePipelineState> hizTileG;          // own_hiz_tile with mip 0 gathered (-Dmcopt.own.hizGather)
	id<MTLBuffer> qUnits;                          // its unit list (QuadFrame.listCap entries)
	id<MTLBuffer> soOcc, soHead, soFaces;
	id<MTLTexture> soTex, soViews[16], soNone;
	int soW, soH, soMips;
	uint8_t soParams[256];
	int soLength, soSpan;
	id<MTLBuffer> soCols;  // (not retained: OwnSolid keeps it)
	int hizTiled;                               // w->hiz was made padded (tiled layout)
	id<MTLFunction> vsQuads;
	id<MTLTexture> hiz;               // the depth pyramid (R32Float, mip 0 at half the pass size)
	id<MTLTexture> hizViews[16];      // one view per mip, for writing
	int hizWidth, hizHeight, hizMips;  // of the pass it was made for
	id<MTLFunction> vsModes[3];       // the vertex stage per VS_MODE (probe variants 1, 2)
	id<MTLFunction> fsAlpha;
	id<MTLFunction> vs, vsTranslucent, fsSolid, fsCutout, fsFlat, fsTranslucent, fsSolidLevel, fsCutoutLevel;
	id<MTLDepthStencilState> depth, depthEqual;
	id<MTLBuffer> quadIdx;  // {0, 1, 2, 2, 3, 0} + 4q for 64 quads: vanilla's quad index order
	// -Dmcopt.own.frag.a1Exact: A1's lists drawn over a per-quad table the cull writes (no padding; two sets by frame parity)
	int a1Mode, a1Lists, a1ListCap, a1Set;  // mode 0 off, 1 table draws, 2 count only (stats); A1's lists (layer 0, nearer bank)
	uint32_t a1MaskLo, a1MaskHi;  // the lists with a table (mco_frag_exact_mask; else the first a1Lists)
	int a1MaskSet;
	id<MTLBuffer> a1Tab[2], a1Cnt[2], a1Draws[2];  // table, per-list block counters, per-list table draws (+ telemetry, shared)
	int a1ListsCap;
	uint32_t exactPipeFallbacks;  // K_EXACT draws drawn as class draws: no specialized pipeline, or no table this frame
	uint32_t exactAllocFailed;  // the table's buffers couldn't be made (sticky: no further tries; the lists draw their class draws)
	OwnLayout layouts[OWN_MAX_LAYOUTS];
	int layoutCount;
	// frag variants (-Dmcopt.own.frag.*): functions specialized on first use (kind bits 10-12), the strict depth test, the classified cull
	int compact, fat, cpuClip;
	NSMutableDictionary *functions;
	id<MTLDepthStencilState> depthGreater;
	id<MTLComputePipelineState> fragReset, fragCull, fragFinish;
	id<MTLComputePipelineState> fragCullR, fragSig;
	id<MTLComputePipelineState> animCopy;  // -Dmcopt.own.int.animCopy + atlasWrite: the compute copy  // -Dmcopt.own.int.cullR: frag_cull_s, and =verify's list signatures
	id<MTLRenderPipelineState> lastPso;  // the last draw's pipeline (follow-up draws, kind bit 24)
	// the frag path's two-phase occlusion in the mesh stage (kind bits 27 phase A, 28 phase B): per-record masks (not retained: OwnFrag
	// keeps them), the emitted-quad counters (in OwnFrag's args at fragStatsOffset), this frame's pyramid fields {screen, hiz0, mips}
	id<MTLBuffer> fragMasks, fragStats;
	uint64_t fragStatsOffset;
	int fragStatsOn;
	uint32_t fragOcc[5];
	uint32_t uoccLastPyr[5];  // the last pyramid's {screen, hiz0, mips} (diagnostic nopyr reuses them)
	uint32_t uoccLastK;       // the last uocc pyramid's first built level (-Dmcopt.own.frag.pyrSkip / pyrAuto; testLate's test reads it)
	id<MTLComputePipelineState> hizTileGS;  // own_hiz_tile_gs (the pyramid from level k up; made on first use)
	// -Dmcopt.own.frag.rpyr: uocc's own pyramid (render-target usage, the tiled pyramid's padded layout), its mip 0 drawn by own_pyr_*
	id<MTLTexture> rpHiz, rpViews[16];
	int rpW, rpH, rpMips;
	id<MTLRenderPipelineState> rpPso;
	// the frag path's unit occlusion (-Dmcopt.own.frag.uocc; made on first use): per-record frame numbers, the tested units, phase B's
	// draws and lists (not retained: OwnFrag keeps them)
	id<MTLComputePipelineState> uoccTest, uoccFinish, uoccTestF, uoccTestFB, uoccTestFG;
	id<MTLBuffer> uoccVis, uoccT, uoccBArgs, uoccListsB;
	// -Dmcopt.own.frag.tieClose: the tie components' record rings (terrain.metal fragTiePromote; not retained: OwnTerrain keeps it)
	id<MTLBuffer> tieRing;
	// -Dmcopt.own.frag.tieCloseVerify: this frame's phase A lists (not retained) and the two check kernels (made on first use)
	id<MTLBuffer> tieLists;
	id<MTLComputePipelineState> tieVerifyA, tieVerifyB;
	int tieVerify;
	// buffers to zero before the next frag cull's work (mco_frag_clear: a new occVis, so TIE_PROMO / TIE_SEEN read 0 until written)
	id<MTLBuffer> fragClear[8];
	int fragClearN;
	// the facing tally (-Dmcopt.own.frag.facestats; made on first use): the arena to read quads from (not retained), on or off
	id<MTLComputePipelineState> fragFace;
	id<MTLBuffer> faceArena;
	int faceOn;
	// the visibility oracle (-Dmcopt.own.oracle, kind bit 30; not retained: OwnFrag keeps the buffers): the units drawn and the units
	// with a visible pixel, as the sample frame's number per record
	id<MTLBuffer> oracleKept, oracleVis;
	id<MTLBuffer> vcount;  // -Dmcopt.own.vcount (measurement): own_vs' invocation counters, bound at vertex buffer 28
	uint32_t oracleFrame;
	// uocc in motion: on a sample frame, the unit test's verdicts copied here right after the test (one use, then nil)
	id<MTLBuffer> oracleTest;
	id<MTLComputePipelineState> oracleCopy;
	// -Dmcopt.own.tl.a1Split (mco_tl_a1split_req): the cull's encoder also writes one list's draw as two (own_tl_a1split), this frame's
	id<MTLComputePipelineState> a1sKernel;
	id<MTLBuffer> a1sOut;  // (requested for the next cull; nil = off)
	uint32_t a1sParams[4];
	int a1sWritten;  // (the last cull wrote the two draws' arguments: Java draws the split halves only then, mco_tl_a1split_written)
	// -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25 = log2 units per instance): phase A's class draws as instances of 2^sh units
	// (own_vs F_GROUP, kind bit 11). Per args buffer (the frag cull's sets): its grouped draw arguments (frag_finish) and the frame
	// fields the class size of a list follows from (frag_reset's rule), as the last cull into it left them.
	// written: this frame's grouped writer (frag_finish_g / frag_uocc_finish_g) was made AND encoded for this args buffer; mco_draw and
	// the grouped a1Split use gArgs only then (fails closed: otherwise the ordinary finish's args, ungrouped).
	struct { void *args; id<MTLBuffer> gArgs; int sh, copy, lists, classes, sizes, sizeQuads, run, flags, written; } vg[4];
	int vgReqFrame;  // (the last cull requested vGroup: its class draws are counted, grouped or not)
	int vgFrameA;  // (the last cull encoded phase A's grouped writer: phase B may group only then, so a frame is grouped whole or not at all)
	// vGroup telemetry (mco_vgroup_stats): culls that requested it and grouped / didn't; class draws drawn grouped from phase A's args, from
	// phase B's, as tl.a1Split halves; class draws eligible but drawn ungrouped (no written grouped arguments for them this frame)
	uint64_t vgStat[6];
	id<MTLBuffer> quadIdxG;  // {0, 1, 2, 2, 3, 0} + 4q for 256 quads (grouped instances)
	id<MTLComputePipelineState> fragFinishG, uoccFinishG;  // frag_finish_g / frag_uocc_finish_g (the grouped arguments), made on first use
	// vGroup with tl.a1Split: this frame's split buffer when the split kernel split the GROUPED draw (frag_finish_g's arguments: instance
	// ranges in groups), its list's class quads and the group's log2; mco_draw then draws both halves grouped (NULL: none this frame)
	void *a1sGOut;
	id<MTLBuffer> a1sGBuf;  // (this frame's grouped halves, one of a1sGBufs: tl.a1Split's own out buffer keeps the plain halves, the fallback)
	uint32_t a1sGClass, a1sGSh;
	void *a1sGKey[4];  // (a grouped-halves buffer per tl.a1Split out buffer, so frames in flight never share one)
	id<MTLBuffer> a1sGBufs[4];
	// mcopt-shade (native shading): the library was built with the shade prefix (mco_shade): the fragment stages' game uniforms
	// and atlas are bound at terrain.metal's OWN_FS_* slots, and pipelines drawing into the HDR world target get SHADE_OWN_HDR.
	// shadeLib: this frame's libraries with shade_own_fs (mcopt/shade/terrain_own.metal) for the opaque layers (0) and the
	// translucent one (1), built for the HDR world target or not (shadeHdrLib), shadeKey their variant (mco_shade_fs); nil: own_fs
	int shade;
	id<MTLLibrary> shadeLib[2];
	int shadeKey, shadeHdrLib;
	double shadeBuilt[2];  // pipelines built with shade_own_fs on the render thread and their milliseconds (mco_shade_built)
} Own;

static void ownErr(NSError *e, const char *what, char *err, int cap) {
	if (err && cap > 0) snprintf(err, cap, "%s: %s", what, e ? e.description.UTF8String : "unknown error");
}

Own *mco_new(Ctx *ctx, const char *source, int compact, int fat, int cpuClip, char *err, int errCap) {
	@autoreleasepool {
		MTLCompileOptions *o = [[MTLCompileOptions new] autorelease];
		o.languageVersion = MTLLanguageVersion3_0;
		o.mathMode = MTLMathModeFast;  // as the backend compiles the game's own shaders
		o.preserveInvariance = strstr(source, "#define MCOPT_SHADE\n") != NULL;
		NSError *e = nil;
		id<MTLLibrary> lib = [ctx->device newLibraryWithSource:[NSString stringWithUTF8String:source] options:o error:&e];
		if (!lib) {
			ownErr(e, "own terrain.metal", err, errCap);
			return NULL;
		}
		Own *w = calloc(1, sizeof(Own));
		w->ctx = ctx;
		w->library = lib;
		w->compact = compact;
		w->fat = fat;
		w->cpuClip = cpuClip;
		w->functions = [NSMutableDictionary new];
		const char *kernels[] = {"own_reset", "own_cull", "own_finish", "own_clear_vis", "own_hiz0", "own_hizn", "own_occ", "own_finish_b", "own_q_reset",
			"own_q_size", "own_q_a", "own_q_b", "own_q_finish", "own_clear_words", "frag_reset", "frag_cull", "frag_finish", "own_hiz_tile", "own_hiz_pad",
			"own_so_clear", "own_so_raster", "own_so_mip0", "own_so_fill", "own_qstat", "own_q_pre", "own_cull_r", "own_q_bu", "own_q_size2", "own_q_bq", "own_q_bf", "own_hiz_top", "own_hiz_tile_g", "own_qrec_verify"};
		id<MTLComputePipelineState> *slots[] = {&w->reset, &w->cull, &w->finish, &w->clearVis, &w->hiz0, &w->hizn, &w->occ, &w->finishB, &w->qReset,
			&w->qSize, &w->qA, &w->qB, &w->qFinish, &w->clearWords, &w->fragReset, &w->fragCull, &w->fragFinish, &w->hizTile, &w->hizPad,
			&w->soClear, &w->soRaster, &w->soMip0, &w->soFill, &w->qStat, &w->qPre, &w->cullR, &w->qBu, &w->qSize2, &w->qBq, &w->qBf, &w->hizTop, &w->hizTileG, &w->qrecVerify};
		for (int i = 0; i < (int) (sizeof kernels / sizeof kernels[0]); i++) {
			id<MTLFunction> fn = [[lib newFunctionWithName:[NSString stringWithUTF8String:kernels[i]]] autorelease];
			*slots[i] = fn ? [ctx->device newComputePipelineStateWithFunction:fn error:&e] : nil;
			if (!*slots[i]) {
				ownErr(e, kernels[i], err, errCap);
				return NULL;
			}
		}
		MTLFunctionConstantValues *vcv = [[MTLFunctionConstantValues new] autorelease];
		bool cmp = compact != 0;
		[vcv setConstantValue:&cmp type:MTLDataTypeBool atIndex:1];
		bool fatv = fat != 0;
		[vcv setConstantValue:&fatv type:MTLDataTypeBool atIndex:2];
		bool clipv = cpuClip != 0;
		[vcv setConstantValue:&clipv type:MTLDataTypeBool atIndex:3];
		bool no = false, yes = true;
		int vsMode = 0;
		[vcv setConstantValue:&vsMode type:MTLDataTypeInt atIndex:7];
		[vcv setConstantValue:&no type:MTLDataTypeBool atIndex:8];
		[vcv setConstantValue:&yes type:MTLDataTypeBool atIndex:4];
		w->vsTranslucent = [lib newFunctionWithName:@"own_vs" constantValues:vcv error:&e];
		[vcv setConstantValue:&yes type:MTLDataTypeBool atIndex:8];
		[vcv setConstantValue:&no type:MTLDataTypeBool atIndex:4];
		w->vsQuads = [lib newFunctionWithName:@"own_vs" constantValues:vcv error:&e];
		[vcv setConstantValue:&no type:MTLDataTypeBool atIndex:8];
		for (vsMode = 0; vsMode < 3; vsMode++) {
			[vcv setConstantValue:&vsMode type:MTLDataTypeInt atIndex:7];
			w->vsModes[vsMode] = [lib newFunctionWithName:@"own_vs" constantValues:vcv error:&e];
		}
		w->vs = w->vsModes[0];
		for (int c = 0; c < 5; c++) {
			MTLFunctionConstantValues *cv = [[MTLFunctionConstantValues new] autorelease];
			bool cut = c == 1 || c == 2 || c == 4;
			float limit = c == 2 ? 0.1f : 0.5f;  // vanilla's ALPHA_CUTOUT of translucent and cutout terrain
			bool lvl = c >= 3;
			[cv setConstantValue:&cut type:MTLDataTypeBool atIndex:0];
			[cv setConstantValue:&limit type:MTLDataTypeFloat atIndex:5];
			[cv setConstantValue:&lvl type:MTLDataTypeBool atIndex:6];
			id<MTLFunction> fs = [lib newFunctionWithName:@"own_fs" constantValues:cv error:&e];
			if (!fs) {
				ownErr(e, "own_fs", err, errCap);
				return NULL;
			}
			if (c == 4) w->fsCutoutLevel = fs;
			else if (c == 3) w->fsSolidLevel = fs;
			else if (c == 2) w->fsTranslucent = fs;
			else if (cut) w->fsCutout = fs;
			else w->fsSolid = fs;
		}
		// (own_fs_flat reads the frag variants' optional constants, so it is made as a specialized function, with none set)
		w->fsFlat = [lib newFunctionWithName:@"own_fs_flat" constantValues:[[MTLFunctionConstantValues new] autorelease] error:&e];
		if (!w->vs || !w->vsTranslucent || !w->vsQuads) {
			snprintf(err, errCap, "own terrain.metal: no own_vs");
			return NULL;
		}
		MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor new] autorelease];
		dd.depthCompareFunction = MTLCompareFunctionGreaterEqual;  // the game's reversed Z (DepthStencilState.DEFAULT)
		dd.depthWriteEnabled = YES;
		w->depth = [ctx->device newDepthStencilStateWithDescriptor:dd];
		dd.depthCompareFunction = MTLCompareFunctionGreater;  // solid after cutout (cutout keeps winning depth ties)
		w->depthGreater = [ctx->device newDepthStencilStateWithDescriptor:dd];
		dd.depthCompareFunction = MTLCompareFunctionEqual;  // cutout colour after its depth pre-pass
		dd.depthWriteEnabled = NO;
		w->depthEqual = [ctx->device newDepthStencilStateWithDescriptor:dd];
		{
			MTLFunctionConstantValues *acv = [[MTLFunctionConstantValues new] autorelease];
			float half = 0.5f;
			bool f = false;
			[acv setConstantValue:&half type:MTLDataTypeFloat atIndex:5];
			[acv setConstantValue:&f type:MTLDataTypeBool atIndex:6];
			w->fsAlpha = [lib newFunctionWithName:@"own_fs_alpha" constantValues:acv error:&e];
			if (!w->fsAlpha) {
				ownErr(e, "own_fs_alpha", err, errCap);
				return NULL;
			}
		}
		uint16_t idx[64 * 6];
		for (int q = 0; q < 64; q++) {
			uint16_t b = (uint16_t) (q * 4);
			uint16_t k[6] = {b, (uint16_t) (b + 1), (uint16_t) (b + 2), (uint16_t) (b + 2), (uint16_t) (b + 3), b};
			memcpy(idx + q * 6, k, sizeof k);
		}
		id<MTLBuffer> qiStage = [ctx->device newBufferWithBytes:idx length:sizeof idx options:MTLResourceStorageModeShared];
		w->quadIdx = mc_buffer_private(ctx, qiStage, sizeof idx);
		[qiStage release];
		uint16_t idxG[256 * 6];
		for (int q = 0; q < 256; q++) {
			uint16_t b = (uint16_t) (q * 4);
			uint16_t k[6] = {b, (uint16_t) (b + 1), (uint16_t) (b + 2), (uint16_t) (b + 2), (uint16_t) (b + 3), b};
			memcpy(idxG + q * 6, k, sizeof k);
		}
		id<MTLBuffer> qigStage = [ctx->device newBufferWithBytes:idxG length:sizeof idxG options:MTLResourceStorageModeShared];
		w->quadIdxG = mc_buffer_private(ctx, qigStage, sizeof idxG);
		[qigStage release];
		return w;
	}
}

// shared: CPU-written, GPU-read (Apple silicon: the same memory), untracked (the CPU never rewrites what a frame in flight reads);
// else private and hazard-tracked (the cull's outputs: this frame's draws wait for this frame's cull)
id<MTLBuffer> mco_buffer(Ctx *ctx, uint64_t size, int shared) {
	// 2: shared and hazard-tracked (the draws' arguments: GPU-written, read back by the CPU for stats only)
	return [ctx->device newBufferWithLength:size
		options:shared == 2 ? MTLResourceStorageModeShared : shared ? MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked
		: MTLResourceStorageModePrivate];
}

void *mco_contents(id<MTLBuffer> b) {
	return b.contents;
}

// mcopt-shade (native shading, ShadeTerrain.created): w's library was built with the shade prefix (see Own.shade).
void mco_shade(Own *w, int on) {
	w->shade = on;
}

// mcopt-shade 1.2.7 (issue #18, ShadeFoliage): waving foliage. terrain.metal ShadeSway (this frame's wind, amplitudes, pushers) and
// the class map over the block atlas (retained here; a 1x1 zero map stands in until there is one, so the binding always exists).
// own_vs reads them under F_SWAY (every opaque kind's vertex stage while shading is on; only the cutout kinds get the moving
// frame, ownSwayMoves), own_shadow_vs on its flags bit 2.
#define OWN_SWAY_BYTES 256 // (candidate 7: + leafPhase; TAA plantMotion: + prev)
static uint8_t ownSwayFrame[OWN_SWAY_BYTES];
// (1.2.7 candidate 7) the shadow pass's copy: leaves and vines at ShadeFoliage's shadow share (the float after the frame's
// OWN_SWAY_BYTES, ShadeSway itself unchanged). A canopy that sways in its own shadow map re-dapples itself every frame: sunlit specks
// jumping across the leaves (Gael: "un pequeño flickering rojo en las hojas" at sunset); the plants' shadows on the ground keep moving
static uint8_t ownSwayShadow[OWN_SWAY_BYTES];
static id<MTLTexture> ownSwayTex, ownSwayZero;
static int ownSwayOn;

const void *mco_gi_plant_sway(void) {
	const float *s = (const float *)ownSwayFrame;
	return ownSwayOn && (s[9] > 0 || s[11] > 0 || (s[14] > 0 && s[15] > 0)) ? ownSwayFrame : NULL;
}
void mco_sway_frame(const void *bytes) {
	memcpy(ownSwayFrame, bytes, OWN_SWAY_BYTES);
	const float *f = (const float *) ownSwayFrame;
	ownSwayOn = ownSwayTex && f[12] >= 1.0f && (f[8] > 0 || f[9] > 0 || f[10] > 0 || f[11] > 0 || (f[14] > 0 && f[15] > 0));  // (info.x: a map; amp; pushers)
	float share;
	memcpy(&share, (const uint8_t *) bytes + OWN_SWAY_BYTES, sizeof share);
	memcpy(ownSwayShadow, ownSwayFrame, OWN_SWAY_BYTES);
	float *g = (float *) ownSwayShadow;
	g[13] = fabsf(g[13]); // negative map height requests a scene alpha tag only in the colour pass
	g[8] *= share;   // amp.x leaves
	g[10] *= share;  // amp.z vines
}

void mco_sway_classes(id<MTLTexture> t) {
	if (t == ownSwayTex) return;
	[t retain];
	[ownSwayTex release];
	ownSwayTex = t;
	if (!t) ownSwayOn = 0;
}

// The shadow pass (2) needs the class map even with the wind and pushers off: low sun shortens ground-plant casters.
int mco_sway_bind(id<MTLRenderCommandEncoder> r, int b, int t, int moves) {
	if (!ownSwayZero) {
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		td.storageMode = MTLStorageModeShared;
		ownSwayZero = [r.device newTextureWithDescriptor:td];
		uint32_t zero = 0;
		[ownSwayZero replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&zero bytesPerRow:4];
	}
	static const uint8_t off[OWN_SWAY_BYTES];
	bool ground = ownSwayTex && ((const float *)ownSwayFrame)[13] < 0;
	int on = moves == 2 ? ownSwayTex != nil : (ownSwayOn || ground) && moves;
	[r setVertexBytes:on ? (moves == 2 ? ownSwayShadow : ownSwayFrame) : off length:OWN_SWAY_BYTES atIndex:(NSUInteger) b]; // (2: the shadow pass's)
	[r setVertexTexture:on ? ownSwayTex : ownSwayZero atIndex:(NSUInteger) t];
	return on;
}

// a draw kind whose vertex stage has F_SWAY: every opaque kind while shading (not translucent, 3). Solid and cutout must keep one
// vertex function between them: vanilla's depth ties (a grass block's solid side and its cutout overlay, drawn after it with
// GREATER_EQUAL) need bit-identical positions, and under fast math a cutout-only variant with its "+ disp" rounds differently
// (1.2.7 candidates 1-3: the overlays z-fought their bases, flickering fringes, worst in orange-grass biomes).
static bool ownSwayKind(Own *w, int kind) {
	return w->shade && (kind & 15) != 3;
}

// ... and whose foliage moves (gets this frame's sway; the rest bind the still one): the cutout kinds (1, 5 sampled at a level, 6
// the depth pre-pass)
static bool ownSwayMoves(int kind) {
	int frag = kind & 15;
	return frag == 1 || frag == 5 || frag == 6;
}

// mcopt-shade (the shadow pass, mcshadow.m mc_shadow_own_init): w's library, which holds own_shadow_vs (not retained).
id<MTLLibrary> mco_library(Own *w) {
	return w->library;
}

// mcopt-shade (ShadeTerrain.frame, every frame): the shaded fragment stage's libraries (borrowed until the
// next quality change) and their variant key; pipeline states are cached per key (ShadeLean: a lean variant changes the stage).
// mcopt-shade: the shaded pipelines ownPipeline has built so far and the milliseconds they took (render thread), into out[2].
void mco_shade_built(Own *w, double *out) {
	out[0] = w->shadeBuilt[0];
	out[1] = w->shadeBuilt[1];
}

void mco_shade_fs(Own *w, id<MTLLibrary> opaque, id<MTLLibrary> translucent, int key, int hdr) {
	w->shadeLib[0] = opaque;
	w->shadeLib[1] = translucent;
	w->shadeKey = key;
	w->shadeHdrLib = hdr;
}


void mco_release(id obj) {
	[obj release];
}

// The cull, in an encoder of its own in the pre command buffer: reset the two draws' arguments, then a thread per section slot
// appends its visible records to its layer's list.
// ---- GPU timestamps of our compute encoders (-Dmcopt.own.gputime): start/end per slot, a ring of 4 frames ----
#define OP_SLOTS 10
#define OP_RING 4
static int opOn = -1;
static id<MTLCounterSampleBuffer> opBuf[OP_RING];
static int opFrame, opUsed[OP_RING];
static double opSum[OP_SLOTS];
static int opCount[OP_SLOTS], opFrames;
static MTLTimestamp opCpu0, opGpu0;
static const char *opNames[OP_SLOTS] = {"cull", "quads A (list build)", "quads B pyramid", "prefilter", "solid occ", "quads B test",
	"uocc pyramid", "uocc test", "uocc finish", "uocc split"};  // (6-8: -Dmcopt.own.frag.uoccEnc's encoders; 9: the split's one encoder)

void mco_set_gputime(int on) {
	opOn = on;
}

static void opInit(Own *w) {
	if (opOn != 1 || opBuf[0]) return;
	id<MTLDevice> device = w->ctx->device;
	if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
		printf("mcopt-own gputime: no stage-boundary sampling on this device\n");
		opOn = 0;
		return;
	}
	for (id<MTLCounterSet> set in device.counterSets) {
		if (![set.name isEqualToString:MTLCommonCounterSetTimestamp]) continue;
		for (int i = 0; i < OP_RING; i++) {
			MTLCounterSampleBufferDescriptor *d = [[MTLCounterSampleBufferDescriptor new] autorelease];
			d.counterSet = set;
			d.storageMode = MTLStorageModeShared;
			d.sampleCount = OP_SLOTS * 2;
			opBuf[i] = [device newCounterSampleBufferWithDescriptor:d error:nil];
		}
		[device sampleTimestamps:&opCpu0 gpuTimestamp:&opGpu0];
	}
	if (!opBuf[0]) opOn = 0;
}

// A new frame (the cull's call): read the frame from OP_RING - 1 frames ago (done by now), add its durations.
static void opNewFrame(Own *w) {
	if (opOn != 1) return;
	opInit(w);
	if (!opBuf[0]) return;
	opFrame++;
	int r = opFrame % OP_RING;
	if (opUsed[r]) {
		MTLTimestamp cpu1, gpu1;
		[w->ctx->device sampleTimestamps:&cpu1 gpuTimestamp:&gpu1];
		double usPerTick = (double) (cpu1 - opCpu0) / (double) (gpu1 - opGpu0) / 1000.0;
		@autoreleasepool {
			const MTLCounterResultTimestamp *ts = [opBuf[r] resolveCounterRange:NSMakeRange(0, OP_SLOTS * 2)].bytes;
			for (int k = 0; k < OP_SLOTS; k++) {
				if (!(opUsed[r] & (1 << k))) continue;
				uint64_t a = ts[2 * k].timestamp, b = ts[2 * k + 1].timestamp;
				if (a == MTLCounterErrorValue || b == MTLCounterErrorValue || a == 0 || b < a) continue;
				opSum[k] += (double) (b - a) * usPerTick;
				opCount[k]++;
			}
		}
		if (++opFrames >= 500) {
			struct timespec now;
			clock_gettime(CLOCK_REALTIME, &now);
			printf("mcopt-own gputime at %lld (us per frame, mean of the frames it ran):", (long long) now.tv_sec * 1000 + now.tv_nsec / 1000000);
			for (int k = 0; k < OP_SLOTS; k++)
				if (opCount[k]) printf(" %s %.1f (%d)", opNames[k], opSum[k] / opCount[k], opCount[k]);
			printf("\n");
			fflush(stdout);
			for (int k = 0; k < OP_SLOTS; k++) {
				opSum[k] = 0;
				opCount[k] = 0;
			}
			opFrames = 0;
		}
	}
	opUsed[r] = 0;
}

// A compute encoder on cmd timed into slot (or untimed when off).
static id<MTLComputeCommandEncoder> opCompute(id<MTLCommandBuffer> cmd, int slot, MTLDispatchType type) {
	if (opOn == 1 && opBuf[0]) {
		int r = opFrame % OP_RING;
		MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
		d.dispatchType = type;
		d.sampleBufferAttachments[0].sampleBuffer = opBuf[r];
		d.sampleBufferAttachments[0].startOfEncoderSampleIndex = (NSUInteger) (2 * slot);
		d.sampleBufferAttachments[0].endOfEncoderSampleIndex = (NSUInteger) (2 * slot + 1);
		opUsed[r] |= 1 << slot;
		return [cmd computeCommandEncoderWithDescriptor:d];
	}
	return type == MTLDispatchTypeConcurrent ? [cmd computeCommandEncoderWithDispatchType:type] : [cmd computeCommandEncoder];
}

// The solid-section occlusion's parameters and pyramid for the culls (a zero 'on' and a 1 x 1 texture when it is off this frame).
static void ownBindSolid(Own *w, id<MTLComputeCommandEncoder> c) {
	if (!w->soNone) {
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:1 height:1 mipmapped:NO];
		d.usage = MTLTextureUsageShaderRead;
		d.storageMode = MTLStorageModePrivate;
		w->soNone = [w->ctx->device newTextureWithDescriptor:d];
	}
	if (w->soLength > 0) {
		// built here, in the cull's own encoder, so the cull reads the finished pyramid (barriers, no cross-encoder view hazard)
		int width = w->soW, height = w->soH;
		[c setBuffer:w->soOcc offset:0 atIndex:13];
		[c setBytes:w->soParams length:(NSUInteger) w->soLength atIndex:14];
		[c setBuffer:w->soCols offset:0 atIndex:15];
		if (!w->soHead) {
			w->soHead = [w->ctx->device newBufferWithLength:16 options:MTLResourceStorageModePrivate];
			w->soFaces = [w->ctx->device newBufferWithLength:16384 * 48 options:MTLResourceStorageModePrivate];
		}
		[c setBuffer:w->soHead offset:0 atIndex:16];
		[c setBuffer:w->soFaces offset:0 atIndex:17];
		[c setComputePipelineState:w->soClear];
		[c dispatchThreads:MTLSizeMake((NSUInteger) width * height, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->soRaster];
		[c dispatchThreads:MTLSizeMake((NSUInteger) w->soSpan, (NSUInteger) w->soSpan, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->soFill];
		[c dispatchThreadgroupsWithIndirectBuffer:w->soHead indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->soMip0];
		[c setTexture:w->soViews[0] atIndex:1];
		[c dispatchThreads:MTLSizeMake((NSUInteger) width, (NSUInteger) height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c setComputePipelineState:w->hizn];
		for (int i = 1; i < w->soMips; i++) {
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setTexture:w->soViews[i - 1] atIndex:0];
			[c setTexture:w->soViews[i] atIndex:1];
			[c dispatchThreads:MTLSizeMake((NSUInteger) MAX(1, width >> i), (NSUInteger) MAX(1, height >> i), 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		}
		[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
		[c setBytes:w->soParams length:(NSUInteger) w->soLength atIndex:12];
		[c setTexture:w->soTex atIndex:1];
		[c setTexture:nil atIndex:0];
	} else {
		uint8_t zero[256] = {0};
		[c setBytes:zero length:256 atIndex:12];
		[c setTexture:w->soNone atIndex:1];
	}
}

// Solid-section occlusion for this frame, in the pre command buffer before the cull: clear the occluder depth, rasterize every
// column's opaque runs (span x span threads), build its pyramid; the culls then test units against it (ownBindSolid).
// params: SolidOcc with size/mips left for this to fill (bytes 112-123); length 0 turns it off for this frame.
void mco_solid_occ(Own *w, Enc *enc, const void *params, int length, id<MTLBuffer> cols, int width, int height, int span) {
	if (length <= 0 || length > 256) {
		w->soLength = 0;
		return;
	}
	if (!w->soTex || w->soW != width || w->soH != height) {
		for (int i = 0; i < w->soMips; i++) [w->soViews[i] release];
		[w->soTex release];
		[w->soOcc release];
		int mips = 1;
		while ((width >> mips) > 0 || (height >> mips) > 0) mips++;
		if (mips > 16) mips = 16;
		@autoreleasepool {
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:width height:height mipmapped:YES];
			d.mipmapLevelCount = mips;
			d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
			d.storageMode = MTLStorageModePrivate;
			w->soTex = [w->ctx->device newTextureWithDescriptor:d];
			for (int i = 0; i < mips; i++)
				w->soViews[i] = [w->soTex newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D levels:NSMakeRange(i, 1) slices:NSMakeRange(0, 1)];
		}
		w->soOcc = [w->ctx->device newBufferWithLength:(NSUInteger) width * height * 4 options:MTLResourceStorageModePrivate];
		w->soW = width;
		w->soH = height;
		w->soMips = mips;
	}
	memcpy(w->soParams, params, (size_t) length);
	uint32_t sizes[4] = {(uint32_t) width, (uint32_t) height, (uint32_t) w->soMips, 1};
	memcpy(w->soParams + 112, sizes, sizeof sizes);
	w->soLength = length;
	w->soCols = cols;
	w->soSpan = span;
}

void mco_cull(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args,
	id<MTLBuffer> lists, id<MTLBuffer> mask, int sectionCount, id<MTLBuffer> prevVis, id<MTLBuffer> curVis, id<MTLBuffer> tested, int visWords,
	id<MTLBuffer> fat, int recThreads) {
	opNewFrame(w);
	mc_pre_end_encoders(enc);
	@autoreleasepool {
		id<MTLComputeCommandEncoder> c = opOn == 1 ? opCompute(mc_pre(enc), 0, MTLDispatchTypeSerial)
			: [mc_profiled_compute(enc, mc_pre(enc), MTLDispatchTypeSerial) autorelease];  // (timed with gputime, else profiled while tracing)
		c.label = @"own cull";
		[c setBytes:frame length:frameLength atIndex:0];
		[c setBuffer:sections offset:0 atIndex:1];
		[c setBuffer:recs offset:0 atIndex:2];
		[c setBuffer:args offset:0 atIndex:3];
		[c setBuffer:lists offset:0 atIndex:4];
		[c setBuffer:mask offset:0 atIndex:5];
		[c setBuffer:curVis offset:0 atIndex:6];
		[c setBytes:&visWords length:4 atIndex:7];
		[c setBuffer:prevVis offset:0 atIndex:8];
		[c setBuffer:tested offset:0 atIndex:9];
		[c setBuffer:fat offset:0 atIndex:10];
		ownBindSolid(w, c);
		[c setComputePipelineState:w->reset];
		[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		if (visWords > 0) {
			[c setComputePipelineState:w->clearVis];
			[c dispatchThreads:MTLSizeMake((NSUInteger) visWords, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		}
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		if (recThreads > 0 && visWords == 0) {
			// a thread per record, appends aggregated per SIMD group (two-phase unit occlusion keeps the per-section kernel)
			uint32_t cap = (uint32_t) recThreads;
			[c setBytes:&cap length:4 atIndex:13];
			[c setComputePipelineState:w->cullR];
			[c dispatchThreads:MTLSizeMake((NSUInteger) recThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		} else if (sectionCount > 0) {
			[c setComputePipelineState:w->cull];
			[c dispatchThreads:MTLSizeMake((NSUInteger) sectionCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		}
		[c setComputePipelineState:w->finish];
		[c dispatchThreads:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(2, 1, 1)];
		[c endEncoding];
	}
}

// frag variants: a stage specialized for kind (bits 0-3 fragment kind, 4-5 vertex probe mode, 18 F_HALF, 19 F_LEAN, 20 F_NONIDX, 21 mesh,
// 22 F_REVERSE, 23 mesh with a thread per vertex, 25 F_TIGHT, 26 F_POSONLY (fragment kind 7 = own_fs_pos), 27 F_OCCA, 28 F_OCCB),
// made on first use and kept. vertex: 0 the fragment stage, 1 the vertex stage, 2 the mesh stage. nil (err set) if it can't be made.
// shadeHdr (mcopt-shade) for a vertex/mesh stage selects ownFlowNormals. For a fragment stage:
// bit 0 the fragment stage with terrain.metal's SHADE_OWN_HDR (function constant 40) set; bit 1 the
// fragment stage is shade_own_fs from this frame's shade library; bit 2 enables its GI guide attachments, bit 3 the water-bed GI input,
// bit 4 the traced water mirror, bit 5 the traced glass mirror (the reflections preview), bit 7 the refracted view, bit 8
// traced light on translucent surfaces (the translucents preview), bit 9 the caustics (the refraction and caustics
// previews), bit 10 the sun under water bent (the refraction preview, opaque layers).
static id<MTLFunction> ownStageMake(Own *w, id<MTLLibrary> lib, NSString *name, int kind, int vertex, int shadeHdr, NSError **e);

// mcopt-shade: kind bit 10 (K_WPRE, issue #109): the water's depth pre-pass, the translucent layer's draws with
// terrain_own.metal's shade_own_wpre_fs (no colour written; ownAttachments), issued before their colour
#define OWN_K_WPRE (1 << 10)
// Vertex/mesh flags, separate from the fragment flags. Use the selected library's tag, including for
// background builds. The depth pre-pass needs the same vertex function as the colour draw (exact ties).
enum { OWN_V_FLOW = 1, OWN_V_POM = 2 };
static int ownVertexFlags(int kind, int shadeFs) {
	if (shadeFs < 0) return 0;
	if ((kind & 15) == 3) return (shadeFs & (1 << 15)) ? 0 : OWN_V_FLOW; // LEAN_NOFALLS
	return (shadeFs & (1 << 6)) ? OWN_V_POM : 0;
}

// (path tracing's cutout pre-pass: OwnFrag's cutoutPre) a cutout draw's depth pre-pass, no colour, terrain_own.metal
// shade_own_cpre_fs; and the cutout's colour after it (shade_own_fs, alpha test and all; drawn with depth EQUAL, kind bit 6)
#define OWN_K_CPRE (1 << 9)
#define OWN_K_CEQ (1 << 8)
static NSString *ownShadeFsName(int kind) {
	return (kind & OWN_K_WPRE) ? @"shade_own_wpre_fs" : (kind & OWN_K_CPRE) ? @"shade_own_cpre_fs" : @"shade_own_fs";
}

static int ownStageShadeKey(int key, int translucent) {
	// Keep opaque and translucent pipeline keys disjoint so water-only state changes (NOFALLS, WOFF_*)
	// never invalidate opaque pipelines and AO/opaque changes never invalidate translucent pipelines.
	return translucent
		? (key & ((0xFF << 8) | (1 << 16) | (1 << 17) | (1 << 18) | (0x3FF << 19) | (1 << 29)))  // (16: wake, 17: stars)
		: (key & (0xFF | (1 << 18) | (1 << 29) | (1 << 30)));
}

static id<MTLFunction> ownStage(Own *w, int kind, int vertex, int shadeHdr, char *err, int errCap) {
	int frag = kind & 15, vsMode = (kind >> 4) & 3, translucent = frag == 3;
	bool half = (kind >> 18) & 1, lean = (kind >> 19) & 1, nonidx = (kind >> 20) & 1, rev = (kind >> 22) & 1, quads = (kind >> 7) & 1,
		tight = (kind >> 25) & 1, posonly = (kind >> 26) & 1, occA = (kind >> 27) & 1, occB = (kind >> 28) & 1, oracle = (kind >> 30) & 1,
		fogvert = (kind >> 14) & 1, fogvertAll = (kind >> 15) & 1, fogvertT = (kind >> 13) & 1,  // (bits 14, 15, 13: F_FOGVERT, F_FOGVERT_ALL, F_FOGVERT_T)
		qflat = (kind >> 12) & 1,  // (bit 12, a1Exact: F_QFLAT, the vertex stage reads its unit and quad from the per-quad table)
		group = vertex == 1 && ((kind >> 11) & 1);  // (bit 11, -Dmcopt.own.frag.vGroup: F_GROUP, instances of several units)
	NSString *name = vertex == 2 ? ((kind >> 29) & 1 ? @"own_mesh_q" : (kind >> 23) & 1 ? @"own_mesh4" : @"own_mesh") : vertex ? @"own_vs" : oracle ? @"own_fs_oracle"
		: frag == 10 ? @"own_fs_nofog"
		: frag == 9 ? @"own_fs_nofade"
		: frag == 8 ? @"own_fs_tex"
		: frag == 7 ? @"own_fs_pos"
		: frag == 6 ? @"own_fs_alpha"
		: frag == 2 ? @"own_fs_flat" : @"own_fs";
	id<MTLLibrary> lib = w->library;
	if ((shadeHdr & 2) && !vertex) {  // (mcopt-shade)
		lib = w->shadeLib[translucent];
		name = ownShadeFsName(kind);
	}
	bool sway = vertex == 1 && ownSwayKind(w, kind);  // (mcopt-shade 1.2.7: F_SWAY)
	NSString *key = [NSString stringWithFormat:@"%@ %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d%@%@", name, vertex ? vsMode | translucent << 2 | quads << 3 : frag, half, lean, nonidx,
		rev, tight, posonly, occA, occB, (kind >> 29) & 1, oracle, fogvert, fogvertAll, fogvertT, qflat, group ? @" g" : @"", sway ? @" s" : @""];
	if (vertex && (shadeHdr & OWN_V_FLOW)) key = [key stringByAppendingString:@" flow"];
	if (vertex && (shadeHdr & OWN_V_POM)) key = [key stringByAppendingString:@" pom"];
	if (!vertex && (shadeHdr & 2)) key = [key stringByAppendingFormat:@" lib%p", lib];
	if (shadeHdr && !vertex) key = [key stringByAppendingFormat:@" hdr%d k%d%@%@", shadeHdr, (shadeHdr & 2) ? ownStageShadeKey(w->shadeKey, translucent) : 0,
		(shadeHdr & 2) && ((unsigned) kind >> 31) ? @" wf" : @"",  // (mcopt-shade; 1.2.9: wf the far water, kind bit 31)
		(shadeHdr & 2) && (kind & OWN_K_WPRE) ? @" wpre" : (shadeHdr & 2) && (kind & OWN_K_CPRE) ? @" cpre" : (shadeHdr & 2) && (kind & OWN_K_CEQ) ? @" ceq" : @""];
	id<MTLFunction> fn = w->functions[key];
	if (fn) return fn;
	NSError *e = nil;
	fn = ownStageMake(w, lib, name, kind, vertex, shadeHdr, &e);
	if (!fn) {
		ownErr(e, key.UTF8String, err, errCap);
		return nil;
	}
	w->functions[key] = fn;
	[fn release];
	return fn;
}

// ownStage's function, made (+1) without its cache (mcopt-shade: also from the prewarm thread, mco_shade_prewarm)
static id<MTLFunction> ownStageMake(Own *w, id<MTLLibrary> lib, NSString *name, int kind, int vertex, int shadeHdr, NSError **e) {
	int frag = kind & 15, vsMode = (kind >> 4) & 3, translucent = frag == 3;
	bool half = (kind >> 18) & 1, lean = (kind >> 19) & 1, nonidx = (kind >> 20) & 1, rev = (kind >> 22) & 1, quads = (kind >> 7) & 1,
		tight = (kind >> 25) & 1, posonly = (kind >> 26) & 1, occA = (kind >> 27) & 1, occB = (kind >> 28) & 1, oracle = (kind >> 30) & 1,
		fogvert = (kind >> 14) & 1, fogvertAll = (kind >> 15) & 1, fogvertT = (kind >> 13) & 1, qflat = (kind >> 12) & 1,
		group = vertex == 1 && ((kind >> 11) & 1);
	MTLFunctionConstantValues *cv = [[MTLFunctionConstantValues new] autorelease];
	// the frag variants' constants 9-13 (8 is QUADS)
	[cv setConstantValue:&half type:MTLDataTypeBool atIndex:9];
	[cv setConstantValue:&lean type:MTLDataTypeBool atIndex:10];
	[cv setConstantValue:&nonidx type:MTLDataTypeBool atIndex:11];
	[cv setConstantValue:&rev type:MTLDataTypeBool atIndex:12];
	[cv setConstantValue:&tight type:MTLDataTypeBool atIndex:13];
	[cv setConstantValue:&posonly type:MTLDataTypeBool atIndex:14];
	[cv setConstantValue:&occA type:MTLDataTypeBool atIndex:15];
	[cv setConstantValue:&occB type:MTLDataTypeBool atIndex:16];
	[cv setConstantValue:&oracle type:MTLDataTypeBool atIndex:17];
	[cv setConstantValue:&fogvert type:MTLDataTypeBool atIndex:18];
	[cv setConstantValue:&fogvertAll type:MTLDataTypeBool atIndex:19];
	[cv setConstantValue:&qflat type:MTLDataTypeBool atIndex:21];
	[cv setConstantValue:&fogvertT type:MTLDataTypeBool atIndex:20];
	if (group) [cv setConstantValue:&group type:MTLDataTypeBool atIndex:25];
	if (vertex && (shadeHdr & OWN_V_POM)) {
		bool pom = true;
		[cv setConstantValue:&pom type:MTLDataTypeBool atIndex:29];
	}
	if (vertex && (shadeHdr & OWN_V_FLOW)) {
		bool flow = true;
		[cv setConstantValue:&flow type:MTLDataTypeBool atIndex:27];
	}
	if (vertex == 1 && ownSwayKind(w, kind)) {  // (mcopt-shade 1.2.7: waving foliage, terrain.metal F_SWAY)
		bool sway = true;
		[cv setConstantValue:&sway type:MTLDataTypeBool atIndex:26];
	}
	if (vertex) {
		bool cmp = w->compact != 0, fatv = w->fat != 0, clipv = w->cpuClip != 0, tr = translucent != 0;
		[cv setConstantValue:&cmp type:MTLDataTypeBool atIndex:1];
		[cv setConstantValue:&fatv type:MTLDataTypeBool atIndex:2];
		[cv setConstantValue:&clipv type:MTLDataTypeBool atIndex:3];
		[cv setConstantValue:&tr type:MTLDataTypeBool atIndex:4];
		[cv setConstantValue:&vsMode type:MTLDataTypeInt atIndex:7];
		[cv setConstantValue:&quads type:MTLDataTypeBool atIndex:8];  // QUADS (kind bit 7)
	} else {
		bool cut = frag == 1 || frag == 3 || frag == 5, lvl = frag == 4 || frag == 5;
		float limit = frag == 3 ? 0.1f : 0.5f;
		[cv setConstantValue:&cut type:MTLDataTypeBool atIndex:0];
		[cv setConstantValue:&limit type:MTLDataTypeFloat atIndex:5];
		[cv setConstantValue:&lvl type:MTLDataTypeBool atIndex:6];
		if ((shadeHdr & 2) && (kind & OWN_K_CEQ)) {
			bool ceq = true; // colour at the cutout pre-pass depth (terrain_own.metal SO_CEQ)
			[cv setConstantValue:&ceq type:MTLDataTypeBool atIndex:28];
		}
		if (shadeHdr & 1) {
			bool hdr = true;
			[cv setConstantValue:&hdr type:MTLDataTypeBool atIndex:40];  // (mcopt-shade: terrain.metal SHADE_OWN_HDR)
		}
		if (shadeHdr & 4) {
			bool capture = true;
			[cv setConstantValue:&capture type:MTLDataTypeBool atIndex:42];
		}
		if (shadeHdr & 8) {
			bool waterGi = true;
			[cv setConstantValue:&waterGi type:MTLDataTypeBool atIndex:43];
		}
		if (shadeHdr & 16) {
			bool waterReflect = true;  // (the traced water mirror, water.metal WATER_REFLECT_SET)
			[cv setConstantValue:&waterReflect type:MTLDataTypeBool atIndex:44];
		}
		if (shadeHdr & 32) {
			bool farRange = true;  // (the near and distant GI guides meet at the near scene's face, terrain_own.metal SO_FAR_RANGE_SET)
			[cv setConstantValue:&farRange type:MTLDataTypeBool atIndex:54];
		}
		if (shadeHdr & 64) {
			bool glassReflect = true;  // (the traced glass mirror for stained glass, terrain_own.metal GLASS_REFLECT_SET)
			[cv setConstantValue:&glassReflect type:MTLDataTypeBool atIndex:50];
		}
		if (shadeHdr & 128) {
			bool waterRefract = true;  // (the refracted view through water, water.metal WATER_REFRACT_SET)
			[cv setConstantValue:&waterRefract type:MTLDataTypeBool atIndex:63];
		}
		if (shadeHdr & 1024) {
			bool refractSun = true;  // (the raster's sun under water bent, terrain_own.metal SO_REFRACT_SUN_SET)
			[cv setConstantValue:&refractSun type:MTLDataTypeBool atIndex:70];
		}
		if (shadeHdr & 512) {
			bool waterCaustics = true;  // (the energy-kept refracted caustics, water.metal WATER_CAUSTICS_SET)
			[cv setConstantValue:&waterCaustics type:MTLDataTypeBool atIndex:65];
		}
		if (shadeHdr & 256) {
			bool translucentGi = true;  // (the light volume for translucent surfaces, terrain_own.metal TRANSLUCENT_GI_SET)
			[cv setConstantValue:&translucentGi type:MTLDataTypeBool atIndex:66];
		}
		if ((shadeHdr & 2) && ((unsigned) kind >> 31)) {
			bool wfar = true;  // (mcopt-shade 1.2.9: kind bit 31, the far water draw: terrain_own.metal SO_WFAR)
			[cv setConstantValue:&wfar type:MTLDataTypeBool atIndex:41];
		}
	}
	return [lib newFunctionWithName:name constantValues:cv error:e];
}

// kind: 0 solid, 1 cutout, 2 the probe's flat fragment stage, 3 translucent
// A draw kind's layer, for pipeline labels and debug groups (tools attribute GPU work by them): from the kind's low 4 bits, as the
// fragment stage and blend are chosen (the higher bits are variants: half / lean / tight / mesh / probes). 3 translucent; 1, 5 cutout
// (5: sampled at a computed level), 6 the cutout depth pre-pass; the rest solid (0, 2 flat, 4 level, 8-10 the A1 solid variants).
static NSString *ownLayerName(int kind) {
	int k = kind & 15;
	if (kind & OWN_K_CPRE) return @"own cutout depth";  // (cutoutPre: the depth pre-pass, then "own cutout" its colour)
	return k == 3 ? @"own translucent" : k == 1 || k == 5 || k == 6 ? @"own cutout" : @"own solid";
}

// kind cutout's colour and depth attachments (writes, vanilla's translucent blending), as ownPipeline sets them (mcopt-shade:
// shared with mco_shade_prewarm, which must describe the same states)
static void ownAttachments(MTLRenderPipelineDescriptor *pd, int cutout, int colorCount, const MTLPixelFormat *colors, MTLPixelFormat depth, bool capture, bool shaded) {
	for (int c = 0; c < colorCount; c++) {
		if (colors[c] == MTLPixelFormatInvalid) continue;
		pd.colorAttachments[c].pixelFormat = colors[c];
		// Capture writes guides 1..3. A trailing R8 attachment belongs to the particle pipelines alone.
		pd.colorAttachments[c].writeMask = (c == 0 || (capture && c <= 3)) && (cutout & 15) != 6 && !(cutout & ((1 << 30) | (1 << 10) | (1 << 9))) ? MTLColorWriteMaskAll  // (bits 10, 9: OWN_K_WPRE, OWN_K_CPRE)
			: MTLColorWriteMaskNone;
		if (c == 0 && (cutout & 15) == 3) {
			// vanilla's BlendFunction.TRANSLUCENT
			pd.colorAttachments[c].blendingEnabled = YES;
			pd.colorAttachments[c].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
			pd.colorAttachments[c].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
			pd.colorAttachments[c].rgbBlendOperation = MTLBlendOperationAdd;
			pd.colorAttachments[c].sourceAlphaBlendFactor = MTLBlendFactorOne;
			// (mcopt-shade, the RGBA16F scene) the glass's or water's own alpha replaces what was there: the scene's alpha below
			// carries the TAA's codes (a leaf's sway, a waving plant's step, terrain_own.metal), and blended they read as other
			// codes (stained glass at 0.25 over a still plant, then 1519, made 1140: a step of ~16 pixels)
			pd.colorAttachments[c].destinationAlphaBlendFactor = shaded && colors[c] == MTLPixelFormatRGBA16Float ? MTLBlendFactorZero : MTLBlendFactorOneMinusSourceAlpha;
			pd.colorAttachments[c].alphaBlendOperation = MTLBlendOperationAdd;
		}
	}
	pd.depthAttachmentPixelFormat = depth;
	pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
}

// mcopt-shade: the shaded pipelines' layouts met so far (attachments and kind; not the mesh ones), which mco_shade_prewarm builds
// for the shaded stage's other variants off the render thread, so a variant met later (rain, a light, the Nether) finds its
// pipelines in Metal's cache instead of compiling them in the frame that needs them
#define OWN_SEEN_MAX 128
typedef struct { int colorCount; MTLPixelFormat colors[MAX_COLORS]; MTLPixelFormat depth; int cutout; int hdr; bool capture, waterGi, waterReflect, glassReflect, farRange, waterRefract, waterCaustics, refractSun, translucentGi; } OwnSeen;
static OwnSeen ownSeen[OWN_SEEN_MAX];
static int ownSeenCount;
static os_unfair_lock ownSeenLock = OS_UNFAIR_LOCK_INIT;

static void ownSeenAdd(const OwnSeen *k) {
	os_unfair_lock_lock(&ownSeenLock);
	int found = 0;
	for (int i = 0; i < ownSeenCount && !found; i++) found = memcmp(&ownSeen[i], k, sizeof *k) == 0;
	if (!found && ownSeenCount < OWN_SEEN_MAX) ownSeen[ownSeenCount++] = *k;
	os_unfair_lock_unlock(&ownSeenLock);
}

extern id<MTLTexture> mc_water_gi_light(void);
extern id<MTLTexture> mc_water_gi_reflection(void);
extern int mc_gipixel_far_range_guides(void);
extern id<MTLTexture> mc_water_gi_glass(void);
extern id<MTLTexture> mc_water_gi_refraction(void);
extern int mc_water_gi_caustics(void);
extern id<MTLTexture> mc_water_gi_columns(void);

static void ownAttachments(MTLRenderPipelineDescriptor *pd, int cutout, int colorCount, const MTLPixelFormat *colors, MTLPixelFormat depth, bool capture, bool shaded);
// (experimental path-traced GI) Variants that only add a preview (the refracted view, fragment bit 128; the caustics, 512; the
// sun under water bent, 1024; the translucent light volume, 256) are first built off the render thread: until that build has
// finished, ownPipeline draws without them, as with their switches off, so turning one on, water coming into view or the
// translucent light volume first existing never stops a frame for the terrain or water shader's compile. The pipeline built
// there is the one drawn (ownPipeline files it as a layout): the render thread compiles nothing for it.
typedef struct { int colorCount; MTLPixelFormat colors[MAX_COLORS]; MTLPixelFormat depth; int cutout, shadeFs, fragFlags; bool capture; id<MTLLibrary> stageLibrary; } OwnWarmKey;
#define OWN_WARM_MAX 256
static struct { OwnWarmKey key; atomic_int state; id<MTLRenderPipelineState> pso; } ownWarm[OWN_WARM_MAX]; // state: 0 none, 1 building, 2 built (pso nil: failed)
static int ownWarmCount;
static os_unfair_lock ownWarmLock = OS_UNFAIR_LOCK_INIT;
static uint64_t ownWarmGeneration;
static id wpreLib, cpreLib; // borrowed, only for the depth pre-pass availability tests on the render thread

// Render thread, between frames. Functions and pipeline keys include library addresses, which Metal can reuse
// after release. Clear those keys before ShadeTerrain drops its references. In-flight compilers retain their library.
void mco_shade_quality(Own *w) {
	if (!w || !w->shade) return;
	w->shadeLib[0] = w->shadeLib[1] = nil;
	wpreLib = cpreLib = nil;
	@autoreleasepool {
		for (NSString *key in w->functions.allKeys)
			if ([key containsString:@" lib"]) [w->functions removeObjectForKey:key];
	}
	int keep = 0;
	for (int i = 0; i < w->layoutCount; i++) {
		OwnLayout *layout = &w->layouts[i];
		if (layout->stageLibrary) [layout->pso release];
		else w->layouts[keep++] = *layout;
	}
	w->layoutCount = keep;
	os_unfair_lock_lock(&ownWarmLock);
	ownWarmGeneration++;
	for (int i = 0; i < ownWarmCount; i++) {
		[ownWarm[i].pso release];
		ownWarm[i].pso = nil;
	}
	ownWarmCount = 0;
	os_unfair_lock_unlock(&ownWarmLock);
}

static bool ownWarmReady(Own *w, Enc *enc, int cutout, int shadeFs, int fragFlags, bool capture, id<MTLRenderPipelineState> *built) {
	*built = nil;
	OwnWarmKey k;
	memset(&k, 0, sizeof k);
	k.colorCount = enc->colorCount;
	for (int c = 0; c < enc->colorCount; c++) k.colors[c] = enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid;
	k.depth = enc->depth ? enc->depth.pixelFormat : MTLPixelFormatInvalid;
	k.cutout = cutout;
	k.shadeFs = shadeFs;
	k.stageLibrary = w->shadeLib[(cutout & 15) == 3];
	k.fragFlags = fragFlags;
	k.capture = capture;
	os_unfair_lock_lock(&ownWarmLock);
	int slot = -1;
	for (int i = 0; i < ownWarmCount && slot < 0; i++)
		if (memcmp(&ownWarm[i].key, &k, sizeof k) == 0) slot = i;
	if (slot < 0 && ownWarmCount < OWN_WARM_MAX) {
		slot = ownWarmCount++;
		ownWarm[slot].key = k;
		atomic_store(&ownWarm[slot].state, 0);
	}
	if (slot < 0) {
		os_unfair_lock_unlock(&ownWarmLock);
		return true; // No worker owns this key. Leave *built nil for the normal compile.
	}
	uint64_t generation = ownWarmGeneration;
	int state = atomic_load(&ownWarm[slot].state);
	if (state == 0) atomic_store(&ownWarm[slot].state, 1);
	os_unfair_lock_unlock(&ownWarmLock);
	if (state != 0) {
		if (state == 2) *built = ownWarm[slot].pso;
		return state == 2;
	}
	id<MTLLibrary> lib = [w->shadeLib[(cutout & 15) == 3] retain];
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		id<MTLRenderPipelineState> pso = nil;
		@autoreleasepool {
			NSError *e = nil;
			bool mesh = (k.cutout & (1 << 21)) != 0;
			NSString *meshName = (k.cutout >> 29) & 1 ? @"own_mesh_q" : (k.cutout >> 23) & 1 ? @"own_mesh4" : @"own_mesh";
			int vertexFlags = ownVertexFlags(k.cutout, k.shadeFs);
			id<MTLFunction> vs = ownStageMake(w, w->library, mesh ? meshName : @"own_vs", k.cutout, mesh ? 2 : 1, vertexFlags, &e);
			id<MTLFunction> fs = vs ? ownStageMake(w, lib, ownShadeFsName(k.cutout), k.cutout, 0, k.fragFlags, &e) : nil;
			if (vs && fs) {
				MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
				pd.label = ownLayerName(k.cutout);
				pd.vertexFunction = mesh ? nil : vs;
				pd.fragmentFunction = fs;
				ownAttachments(pd, k.cutout, k.colorCount, k.colors, k.depth, k.capture, true);
				if (mesh) {
					MTLMeshRenderPipelineDescriptor *md = [[MTLMeshRenderPipelineDescriptor new] autorelease];
					md.label = pd.label;
					md.meshFunction = vs;
					md.fragmentFunction = fs;
					md.maxTotalThreadsPerMeshThreadgroup = (k.cutout & (1 << 23)) ? 128 : 32;
					for (int c = 0; c < k.colorCount; c++) {
						md.colorAttachments[c].pixelFormat = pd.colorAttachments[c].pixelFormat;
						md.colorAttachments[c].writeMask = pd.colorAttachments[c].writeMask;
					}
					md.depthAttachmentPixelFormat = pd.depthAttachmentPixelFormat;
					pso = [w->ctx->device newRenderPipelineStateWithMeshDescriptor:md options:MTLPipelineOptionNone reflection:nil error:&e];
				} else {
					pso = [w->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
				}
			}
			[vs release];
			[fs release];
		}
		[lib release];
		os_unfair_lock_lock(&ownWarmLock);
		if (generation == ownWarmGeneration) {
			ownWarm[slot].pso = pso;
			atomic_store(&ownWarm[slot].state, 2);
		} else {
			[pso release]; // a new quality can already be using this slot
		}
		os_unfair_lock_unlock(&ownWarmLock);
	});
	return false;
}
extern id<MTLTexture> mc_gipixel_translucent_volume(void);
// (experimental path-traced GI) Set by ShadeTerrain from path tracing's warm-up switch (GiWarmUp): 0, as before, unless on.
static int ownGiDefer;
void mco_shade_gi_defer(int on) {
	ownGiDefer = on != 0;
}

static id<MTLRenderPipelineState> ownPipeline(Own *w, Enc *enc, int cutout, char *err, int errCap) {
	// mcopt-shade: a shade library's pipelines into the HDR world target (RGBA16Float or RG11B10Float colour) are specialized
	// (SHADE_OWN_HDR); solid, cutout and translucent draws into the target this frame's shade library was built for take its
	// shade_own_fs (not the probes' and measurement kinds, nor the oracle's or position-only stages)
	int hdrTarget = enc->colorCount > 0 && enc->colors[0]
		&& (enc->colors[0].pixelFormat == MTLPixelFormatRGBA16Float || enc->colors[0].pixelFormat == MTLPixelFormatRG11B10Float);
	int shadeHdr = w->shade && hdrTarget;
	int shadeFrag = cutout & 15;
	int shadeFs = w->shade && (shadeFrag == 0 || shadeFrag == 1 || shadeFrag == 3) && w->shadeLib[shadeFrag == 3] && hdrTarget == w->shadeHdrLib
		&& !(cutout & ((1 << 26) | (1 << 30))) ? ownStageShadeKey(w->shadeKey, shadeFrag == 3) : -1;
	id<MTLLibrary> stageLibrary = shadeFs >= 0 ? w->shadeLib[shadeFrag == 3] : nil;
	bool giStages = shadeFs >= 0 && (w->shadeKey & (1 << 29));  // (experimental path-traced GI: this frame's stages are its variant, ShadeTerrain)
	bool waterGi = shadeFrag == 3 && giStages && hdrTarget && mc_water_gi_light() != nil;
	bool waterReflect = waterGi && mc_water_gi_reflection() != nil;
	bool capture = giStages && hdrTarget && (enc->colorCount == 4 || (enc->colorCount == 5 && enc->colors[4].pixelFormat == MTLPixelFormatR8Unorm))
		&& enc->colors[1].pixelFormat == MTLPixelFormatRGBA16Float
		&& enc->colors[2].pixelFormat == MTLPixelFormatR32Float
		&& enc->colors[3].pixelFormat == MTLPixelFormatRGBA16Float;
	bool farRange = capture && !(cutout & OWN_K_CPRE) && mc_gipixel_far_range_guides();
	bool glassReflect = shadeFrag == 3 && giStages && hdrTarget && mc_water_gi_glass() != nil;
	bool waterRefract = waterGi && mc_water_gi_refraction() != nil;
	bool waterCaustics = waterGi && mc_water_gi_caustics();
	bool refractSun = (shadeFrag == 0 || shadeFrag == 1) && giStages && hdrTarget && !(cutout & OWN_K_CPRE) && mc_water_gi_columns() != nil;
	bool translucentGi = shadeFrag == 3 && giStages && hdrTarget && mc_gipixel_translucent_volume() != nil;
	// (experimental path-traced GI, with the warm-up on: mco_shade_gi_defer) the traced water light, the water and glass mirrors
	// and the far-range guides are deferred the same way: a capture layout met with them for the first time draws without them,
	// as with their switches off, until their build off the render thread has finished.
	bool giDefer = ownGiDefer && capture && (waterGi || waterReflect || glassReflect || farRange);
	// (without a preview's variant, as always without path tracing, the search below is the only one)
	for (int pass = 0; pass < 2 && (waterRefract || waterCaustics || refractSun || translucentGi || giDefer); pass++) {
		// (a layout with a preview's variant already made needs no warm build: found in the first pass)
		for (int i = 0; i < w->layoutCount; i++) {
			OwnLayout *k = &w->layouts[i];
			if (k->colorCount != enc->colorCount || k->cutout != cutout || k->shadeFs != shadeFs || k->stageLibrary != stageLibrary || k->waterGi != waterGi || k->waterReflect != waterReflect
				|| k->farRange != farRange || k->glassReflect != glassReflect || k->waterRefract != waterRefract || k->waterCaustics != waterCaustics
				|| k->refractSun != refractSun || k->translucentGi != translucentGi) continue;
			if ((enc->depth ? enc->depth.pixelFormat : MTLPixelFormatInvalid) != k->depth) continue;
			int same = 1;
			for (int c = 0; c < enc->colorCount; c++)
				if ((enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid) != k->colors[c]) same = 0;
			if (same) return k->pso;
		}
		if (pass || !(waterRefract || waterCaustics || refractSun || translucentGi || giDefer)) break;
		int warmFlags = shadeHdr | (shadeFs >= 0 ? 2 : 0) | (capture ? 4 : 0) | (waterGi ? 8 : 0) | (waterReflect ? 16 : 0)
			| (farRange ? 32 : 0) | (glassReflect ? 64 : 0) | (waterRefract ? 128 : 0) | (translucentGi ? 256 : 0)
			| (waterCaustics ? 512 : 0) | (refractSun ? 1024 : 0);
		id<MTLRenderPipelineState> built;
		if (ownWarmReady(w, enc, cutout, shadeFs, warmFlags, capture, &built)) {
			if (!built) break; // (the background build failed: the render thread tries, as for any layout)
			if (w->layoutCount == OWN_MAX_LAYOUTS) {
				[w->layouts[0].pso release];
				memmove(&w->layouts[0], &w->layouts[1], sizeof(OwnLayout) * (OWN_MAX_LAYOUTS - 1));
				w->layoutCount--;
			}
			OwnLayout *k = &w->layouts[w->layoutCount++];
			memset(k, 0, sizeof *k);
			k->colorCount = enc->colorCount;
			for (int c = 0; c < enc->colorCount; c++) k->colors[c] = enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid;
			k->depth = enc->depth ? enc->depth.pixelFormat : MTLPixelFormatInvalid;
			k->cutout = cutout;
			k->pso = [built retain];
			k->shadeFs = shadeFs;
			k->stageLibrary = stageLibrary;
			k->waterGi = waterGi;
			k->waterReflect = waterReflect;
			k->farRange = farRange;
			k->glassReflect = glassReflect;
			k->waterRefract = waterRefract;
			k->waterCaustics = waterCaustics;
			k->refractSun = refractSun;
			k->translucentGi = translucentGi;
			return k->pso;
		}
		waterRefract = waterCaustics = refractSun = translucentGi = false; // (still building off the render thread: as with the switches off)
		if (giDefer) waterGi = waterReflect = glassReflect = farRange = giDefer = false;
	}
	for (int i = 0; i < w->layoutCount; i++) {
		OwnLayout *k = &w->layouts[i];
		if (k->colorCount != enc->colorCount || k->cutout != cutout || k->shadeFs != shadeFs || k->stageLibrary != stageLibrary || k->waterGi != waterGi || k->waterReflect != waterReflect
			|| k->farRange != farRange || k->glassReflect != glassReflect || k->waterRefract != waterRefract || k->waterCaustics != waterCaustics
			|| k->refractSun != refractSun || k->translucentGi != translucentGi) continue;
		if ((enc->depth ? enc->depth.pixelFormat : MTLPixelFormatInvalid) != k->depth) continue;
		int same = 1;
		for (int c = 0; c < enc->colorCount; c++)
			if ((enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid) != k->colors[c]) same = 0;
		if (same) return k->pso;
	}
	// Translucents invalidate guides for covered pixels, including blended surfaces that don't write depth.
	int fragFlags = shadeHdr | (shadeFs >= 0 ? 2 : 0) | (capture ? 4 : 0) | (waterGi ? 8 : 0) | (waterReflect ? 16 : 0)
		| (capture && farRange ? 32 : 0) | (glassReflect ? 64 : 0) | (waterRefract ? 128 : 0) | (translucentGi ? 256 : 0) | (waterCaustics ? 512 : 0)
		| (refractSun ? 1024 : 0);
	double shadeT0 = shadeFs >= 0 ? CFAbsoluteTimeGetCurrent() : 0;  // (mcopt-shade: mco_shade_built)
	@autoreleasepool {
		MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
		pd.label = ownLayerName(cutout);
		pd.vertexFunction = (cutout & 128) ? w->vsQuads : (cutout & 15) == 3 ? w->vsTranslucent : w->vsModes[(cutout >> 4) & 3];
		// kind 4, 5: solid, cutout sampled at a computed level (SAMPLE_LEVEL); bits 4-5: the probe's vertex stage variant
		int frag = cutout & 15;
		// kind 6: the cutout depth pre-pass (alpha decision only, no colour written)
		pd.fragmentFunction = frag == 6 ? w->fsAlpha : frag == 5 ? w->fsCutoutLevel : frag == 4 ? w->fsSolidLevel : frag == 3 ? w->fsTranslucent : frag == 2 ? w->fsFlat
			: frag ? w->fsCutout : w->fsSolid;
		// (bit 12, a1Exact / a2Exact's table draw: its vertex stage must be the F_QFLAT variant; a plain one would read the table as a list)
		if ((cutout & ((0x1f << 18) | (0x3f << 25) | (7 << 13) | (1 << 12) | (1 << 11))) || frag >= 8 || shadeHdr || shadeFs >= 0) {  // (kinds 8-10: own_fs_tex / _nofade / _nofog, made only as variants)
			// frag variants: both stages specialized alike (the vertex outputs and fragment inputs must match)
			pd.vertexFunction = ownStage(w, cutout, 1, ownVertexFlags(cutout, shadeFs), err, errCap);
			pd.fragmentFunction = ownStage(w, cutout, 0, fragFlags, err, errCap);
			if (!pd.vertexFunction || !pd.fragmentFunction) return nil;
		}
		MTLMeshRenderPipelineDescriptor *md = nil;
		if (cutout & (1 << 21)) {
			// frag mesh shading: own_mesh instead of own_vs, the same fragment stage and attachments
			md = [[MTLMeshRenderPipelineDescriptor new] autorelease];
			md.label = pd.label;
			md.meshFunction = ownStage(w, cutout, 2, ownVertexFlags(cutout, shadeFs), err, errCap);
			md.fragmentFunction = ownStage(w, cutout, 0, fragFlags, err, errCap);
			if (!md.meshFunction || !md.fragmentFunction) return nil;
			md.maxTotalThreadsPerMeshThreadgroup = (cutout & (1 << 23)) ? 128 : 32;
		}
		OwnSeen seen;
		memset(&seen, 0, sizeof seen);
		seen.colorCount = enc->colorCount;
		for (int c = 0; c < enc->colorCount; c++) seen.colors[c] = enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid;
		seen.depth = enc->depth ? enc->depth.pixelFormat : MTLPixelFormatInvalid;
		seen.cutout = cutout;
		seen.hdr = hdrTarget;
		seen.capture = capture;
		seen.waterGi = waterGi;
		seen.waterReflect = waterReflect;
		seen.glassReflect = glassReflect;
		seen.waterRefract = waterRefract;
		seen.waterCaustics = waterCaustics;
		seen.refractSun = refractSun;
		seen.translucentGi = translucentGi;
		seen.farRange = capture && farRange;
		ownAttachments(pd, cutout, enc->colorCount, seen.colors, seen.depth, capture, w->shade);
		NSError *e = nil;
		id<MTLRenderPipelineState> pso;
		if (md) {
			for (int c = 0; c < enc->colorCount; c++) {
				md.colorAttachments[c].pixelFormat = pd.colorAttachments[c].pixelFormat;
				md.colorAttachments[c].writeMask = pd.colorAttachments[c].writeMask;
			}
			md.depthAttachmentPixelFormat = pd.depthAttachmentPixelFormat;
			pso = [w->ctx->device newRenderPipelineStateWithMeshDescriptor:md options:MTLPipelineOptionNone reflection:nil error:&e];
		} else {
			pso = [w->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
		}
		if (!pso) {
			ownErr(e, "own pipeline", err, errCap);
			return nil;
		}
		if (w->layoutCount == OWN_MAX_LAYOUTS) {
			[w->layouts[0].pso release];
			memmove(&w->layouts[0], &w->layouts[1], sizeof(OwnLayout) * (OWN_MAX_LAYOUTS - 1));
			w->layoutCount--;
		}
		OwnLayout *k = &w->layouts[w->layoutCount++];
		memset(k, 0, sizeof *k);
		k->colorCount = enc->colorCount;
		for (int c = 0; c < enc->colorCount; c++) k->colors[c] = enc->colors[c] ? enc->colors[c].pixelFormat : MTLPixelFormatInvalid;
		k->depth = pd.depthAttachmentPixelFormat;
		k->cutout = cutout;
		k->pso = pso;
		k->shadeFs = shadeFs;
		k->stageLibrary = stageLibrary;
		k->waterGi = waterGi;
		k->waterReflect = waterReflect;
		k->farRange = farRange;
		k->glassReflect = glassReflect;
		k->waterRefract = waterRefract;
		k->waterCaustics = waterCaustics;
		k->refractSun = refractSun;
		k->translucentGi = translucentGi;
		if (shadeFs >= 0) {
			w->shadeBuilt[0] += 1;
			w->shadeBuilt[1] += (CFAbsoluteTimeGetCurrent() - shadeT0) * 1000.0;
			if (!md) ownSeenAdd(&seen);
		}
		return pso;
	}
}

// (experimental path-traced GI) How many layouts ownPipeline has recorded for the prewarm: ShadeTerrain prewarms again while
// tracing when the GI variants add some (the capture, mirror and far-range layouts).
int mco_shade_seen(void) {
	os_unfair_lock_lock(&ownSeenLock);
	int n = ownSeenCount;
	os_unfair_lock_unlock(&ownSeenLock);
	return n;
}

// mcopt-shade (ShadeTerrain's compile thread): builds and drops the pipelines of the layouts met so far (ownSeen) with lib (a shaded
// stage's library: the translucent layer's or the opaque ones', built for the HDR target or not; hdrLib bit 1 = GI library), so
// Metal caches them and ownPipeline finds them there when the frame first needs that variant. Returns how many were built.
// tag: bit 0 selects the layer, bit 6 is opaque POM, bits 8..15 are the translucent stage tag and 16 identifies its wake library.
int mco_shade_prewarm(Own *w, id<MTLLibrary> lib, int tag, int hdrLib) {
	if (!w || !lib || !w->shade) return 0;
	int translucent = tag & 1, hdr = hdrLib & 1, isGi = (hdrLib & 2) != 0;
	OwnSeen seen[OWN_SEEN_MAX];
	os_unfair_lock_lock(&ownSeenLock);
	int n = ownSeenCount;
	memcpy(seen, ownSeen, sizeof(OwnSeen) * (size_t) n);
	os_unfair_lock_unlock(&ownSeenLock);
	int built = 0;
	for (int i = 0; i < n; i++) {
		OwnSeen *k = &seen[i];
		if (((k->cutout & 15) == 3) != (translucent != 0) || k->hdr != hdr) continue;
		if (!isGi && (k->capture || (k->cutout & (OWN_K_CPRE | OWN_K_CEQ)) || k->waterGi || k->waterReflect
			|| k->glassReflect || k->farRange || k->waterRefract || k->waterCaustics || k->refractSun || k->translucentGi)) continue;
		@autoreleasepool {
			NSError *e = nil;
			id<MTLFunction> vs = ownStageMake(w, w->library, @"own_vs", k->cutout, 1, ownVertexFlags(k->cutout, tag), &e);
			id<MTLFunction> fs = vs ? ownStageMake(w, lib, ownShadeFsName(k->cutout), k->cutout, 0, (k->hdr ? 1 : 0) | 2 | (k->capture ? 4 : 0) | (k->waterGi ? 8 : 0) | (k->waterReflect ? 16 : 0) | (k->farRange ? 32 : 0) | (k->glassReflect ? 64 : 0) | (k->waterRefract ? 128 : 0) | (k->translucentGi ? 256 : 0) | (k->waterCaustics ? 512 : 0) | (k->refractSun ? 1024 : 0), &e) : nil;  // (fragFlags' bits: 32 far range, 64 traced glass, 128 refracted view, 256 translucent light, 512 caustics, 1024 the sun under water)
			if (vs && fs) {
				MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
				pd.label = ownLayerName(k->cutout);
				pd.vertexFunction = vs;
				pd.fragmentFunction = fs;
				ownAttachments(pd, k->cutout, k->colorCount, k->colors, k->depth, k->capture, true);
				id<MTLRenderPipelineState> pso = [w->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
				if (pso) built++;
				[pso release];
			}
			[vs release];
			[fs release];
		}
	}
	return built;
}

// (experimental path-traced GI, ShadeTerrain before tracing starts) The traced stage's twins of the layouts the plain stage has
// met into the HDR target: the same draw kind into path tracing's capture targets (the scene's format, then RGBA16Float,
// R32Float and RGBA16Float, as ShadePixelGi.formats), built with lib (the traced stage's library) and dropped, so that ownPipeline
// finds them in Metal's cache; for the translucent layer also with the traced water light, the water and glass mirrors and the
// translucent light volume in each combination ownPipeline can ask for. Returns how many were built.
int mco_shade_prewarm_gi(Own *w, id<MTLLibrary> lib, int translucent) {
	if (!w || !lib || !w->shade) return 0;
	int tag = translucent;
	int part = translucent & 6; // (2: only what a first traced frame draws with, each layout's plain twin; 4: only the rest)
	translucent &= 1;
	OwnSeen *seen = malloc(sizeof(OwnSeen) * OWN_SEEN_MAX);
	if (!seen) return 0;
	os_unfair_lock_lock(&ownSeenLock);
	int n = ownSeenCount;
	memcpy(seen, ownSeen, sizeof(OwnSeen) * (size_t) n);
	os_unfair_lock_unlock(&ownSeenLock);
	// translucent: bits 8 water light, 16 water mirror (needs 8), 64 glass mirror, 256 light volume
	static const int extras[] = {0, 8, 8 | 16, 64, 8 | 64, 8 | 16 | 64, 256, 8 | 256, 8 | 16 | 256, 64 | 256, 8 | 64 | 256, 8 | 16 | 64 | 256};
	int combos = translucent ? (int) (sizeof extras / sizeof *extras) : 1;
	__block atomic_int built = 0;
	// (each layout and combination a compile of its own, side by side at QoS utility, as the variant workers)
	// (and, as job combos of each layout, the traced stage into the HDR target alone, as mco_shade_prewarm builds it: drawn
	// once tracing runs, and built on the render thread when the frame-30 prewarm has not got to it)
	dispatch_apply((size_t) n * (size_t) (combos + 1), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t job) {
		OwnSeen *k = &seen[job / (size_t) (combos + 1)];
		int x = (int) (job % (size_t) (combos + 1));
		bool mask = k->colorCount == 2 && k->colors[1] == MTLPixelFormatR8Unorm;
		if (((k->cutout & 15) == 3) != (translucent != 0) || !k->hdr || k->capture || (k->colorCount != 1 && !mask) || (k->cutout & (OWN_K_CPRE | OWN_K_CEQ))) return;
		bool alone = x == combos;
		if ((part == 2 && x != 0 && !alone) || (part == 4 && (x == 0 || alone))) return;
		MTLPixelFormat colors[MAX_COLORS] = {k->colors[0], MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR8Unorm};
		// (a cutout layout's capture twin: also its depth pre-pass and its colour after it, OwnFrag's cutoutPre, drawn only while
		// path tracing runs; the vertex stage is the same function for all three)
		int kinds[3] = {k->cutout, k->cutout | OWN_K_CPRE, k->cutout | OWN_K_CEQ};
		int nk = !alone && (k->cutout & 15) == 1 ? 3 : 1;
		@autoreleasepool {
			NSError *e = nil;
			id<MTLFunction> vs = ownStageMake(w, w->library, @"own_vs", k->cutout, 1, ownVertexFlags(k->cutout, tag), &e);
			for (int j = 0; j < nk && vs; j++) {
				id<MTLFunction> fs = ownStageMake(w, lib, ownShadeFsName(kinds[j]), kinds[j], 0, alone ? 1 | 2 : 1 | 2 | 4 | extras[x], &e);
				if (fs) {
					MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
					pd.label = ownLayerName(kinds[j]);
					pd.vertexFunction = vs;
					pd.fragmentFunction = fs;
					if (alone) ownAttachments(pd, kinds[j], k->colorCount, k->colors, k->depth, false, true);
					else ownAttachments(pd, kinds[j], mask ? 5 : 4, colors, k->depth, true, true);
					id<MTLRenderPipelineState> pso = [w->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e];
					if (pso) atomic_fetch_add(&built, 1);
					[pso release];
				}
				[fs release];
				e = nil;
			}
			[vs release];
		}
	});
	free(seen);
	return atomic_load(&built);
}

// (experimental path-traced GI) The plain stage's layouts into the HDR target as numbers, to remember them across sessions
// (ShadeTerrain writes them to the game directory; mco_shade_seen_import reads them back): per layout 8 ints, the colour
// count, four colour formats, the depth format, the draw kind and 1. Returns the layouts written (at most cap).
int mco_shade_seen_export(int *out, int cap) {
	os_unfair_lock_lock(&ownSeenLock);
	int n = 0;
	for (int i = 0; i < ownSeenCount && n < cap; i++) {
		OwnSeen *k = &ownSeen[i];
		// (one colour, or the scene and TAAU's particle mask: mco_shade_prewarm_gi builds both)
		if (!k->hdr || k->capture || (k->colorCount != 1 && !(k->colorCount == 2 && k->colors[1] == MTLPixelFormatR8Unorm))) continue;
		int *o = out + 8 * n++;
		o[0] = k->colorCount;
		for (int c = 0; c < 4; c++) o[1 + c] = (int) k->colors[c];
		o[5] = (int) k->depth;
		o[6] = k->cutout;
		o[7] = 1;
	}
	os_unfair_lock_unlock(&ownSeenLock);
	return n;
}
// Layouts remembered from earlier sessions or shipped as a seed (the layout above), added to those met so far so that the
// prewarm builds their twins before they are met. Accept only the plain HDR layouts in the seed. ShadeTerrain's start-up warm-up
// adds its own the same way: any plain solid, cutout or translucent kind (OwnTerrain.worldKinds), with no mesh or probe bit.
void mco_shade_seen_import(const int *in, int n) {
	if (!in || n > 64) return;
	for (int i = 0; i < n; i++) {
		const int *o = in + 8 * i;
		bool colours = o[0] == 1 ? o[2] == 0 : o[0] == 2 && o[2] == MTLPixelFormatR8Unorm; // (TAAU's particle mask beside the scene)
		if (!colours || o[7] != 1 || (o[1] != 115 && o[1] != 92) || o[3] || o[4] || o[5] != 252) continue;
		// (bits 10-15 the pre-pass, grouped, exact table and fog variants, 18 half, 19 lean, 25 tight)
		int frag = o[6] & 15;
		if ((frag != 0 && frag != 1 && frag != 3) || (o[6] & ~(15 | (0x3f << 10) | (3 << 18) | (1 << 25)))) continue;
		OwnSeen k;
		memset(&k, 0, sizeof k);
		k.colorCount = o[0];
		for (int c = 0; c < 4; c++) k.colors[c] = (MTLPixelFormat) o[1 + c];
		k.depth = (MTLPixelFormat) o[5];
		k.cutout = o[6];
		k.hdr = 1;
		ownSeenAdd(&k);
	}
}

// The frag occlusion's mesh-stage resources for a draw of kind (bit 27 phase A, 28 phase B; bit 0 the layer): terrain.metal FragOcc.
static void ownBindOcc(Own *w, id<MTLRenderCommandEncoder> r, int kind) {
	int phaseB = (kind >> 28) & 1;
	uint32_t fo[8] = {w->fragOcc[0], w->fragOcc[1], w->fragOcc[2], w->fragOcc[3], w->fragOcc[4], w->fragStatsOn && w->fragStats ? 1u : 0u,
		(uint32_t) (phaseB * 2 + (kind & 1)), 0};
	if (phaseB && !w->hiz) fo[4] = 0;
	[r setMeshBytes:fo length:sizeof fo atIndex:27];
	[r setMeshBuffer:w->fragMasks offset:0 atIndex:26];
	[r setMeshBuffer:w->fragStats offset:(NSUInteger) w->fragStatsOffset atIndex:28];
	if (phaseB) [r setMeshTexture:w->hiz atIndex:18];
}

// -Dmcopt.own.frag.vGroup: the grouped-draw state of the frag cull's args buffer a (NULL if none)
static int ownVgFind(Own *w, id<MTLBuffer> a) {
	for (int i = 0; i < 4; i++)
		if (w->vg[i].args == (__bridge void *) a) return i;
	return -1;
}

// a list's class quads as frag_reset sets its draw's index count (flags: 2 size classes, 16 cutout distance bins, 1024 two banks)
static uint32_t ownVgClass(Own *w, int v, int id) {
	int fl = w->vg[v].flags, n = w->vg[v].lists;
	int ib = (fl & 1024) ? id % (n / 2) : id;
	int cls = (ib >> 1) % w->vg[v].classes, layer = (ib >> 1) / w->vg[v].classes;
	if ((layer == 1 && (fl & 16)) || !(fl & 2)) return (uint32_t) w->vg[v].run;
	return (uint32_t) ((MIN(cls, w->vg[v].sizes - 1) + 1) * w->vg[v].sizeQuads);
}

// The layer's draw into the open render encoder: one instanced indexed draw of 64-quad instances, its instance count from
// the cull. u: projection, projOff, globals, globalsOff, terrain, terrainOff, fog, fogOff (the game's uniform buffers).
// Leaves pipeline, depth and cull state changed: the caller puts the game's back. 1 drawn, 0 no encoder open, -1 err set.
int mco_draw(Own *w, Enc *enc, int cutout, const void *frame, int frameLength, id<MTLBuffer> arena, id<MTLBuffer> sections, id<MTLBuffer> recs,
	id<MTLBuffer> lists, id<MTLBuffer> args, int64_t argsOffset, const int64_t *u, id<MTLTexture> atlas, id<MTLSamplerState> atlasSampler, id<MTLTexture> light,
	id<MTLSamplerState> lightSampler, id<MTLBuffer> indices, char *err, int errCap) {
	id<MTLRenderCommandEncoder> r = enc->render;
	if (!r) return 0;
	int equal = (cutout & 64) != 0;  // kind bit 6: depth test EQUAL, no depth write (cutout colour after its pre-pass)
	// frag draw-time bits: 16 depth test GREATER (solid after cutout), 17 depth bias of one unit (the biased pre-pass); 20 F_NONIDX
	// and 21 mesh choose the draw call (and are pipeline bits too)
	int greater = (cutout & (1 << 16)) != 0, bias = (cutout & (1 << 17)) != 0, nonidx = (cutout & (1 << 20)) != 0;
	// bit 24: a follow-up draw of the same sequence: everything but the pipeline, depth state, bias and frame is still bound
	int bound = (cutout & (1 << 24)) != 0;
	cutout &= ~(64 | (1 << 16) | (1 << 17) | (1 << 24));
	// -Dmcopt.own.frag.vGroup: a phase A class draw (args of a frag cull that grouped this frame, a list's draw, the plain instanced path:
	// not the table, mesh, non-indexed, per-quad, reversed, tight, position-only or oracle variants, not translucent, not FAT lists)
	// becomes instances of 2^sh units: kind bit 11 (F_GROUP), frag_finish's arguments, the larger index buffer, the class size at 29
	uint32_t vgGrp[4] = {0, 0, 0, 0};
	id<MTLBuffer> vgArgs = nil;
	int vgElig = 0;  // (a class draw vGroup could take, counted in vgStat when grouping was requested this frame)
	if (!indices && !w->fat && (cutout & 15) != 3 && !(cutout & ((1 << 7) | (1 << 12) | (1 << 20) | (1 << 21) | (1 << 22) | (1 << 23) | (1 << 25) | (1 << 26)
		| (1 << 27) | (1 << 28) | (1 << 29) | (1 << 30)))) {
		vgElig = w->vgReqFrame;
		int v = ownVgFind(w, args);
		if (w->a1sGOut && (void *) args == w->a1sGOut && (argsOffset == 0 || argsOffset == 20)) {
			// (tl.a1Split's halves of a grouped list: own_tl_a1split's ranges of groups, from our grouped-halves buffer at the same offset)
			vgGrp[0] = w->a1sGClass;
			vgGrp[1] = ((1u << 21) + w->a1sGClass - 1) / w->a1sGClass;
			vgGrp[2] = w->a1sGSh;
			vgArgs = w->a1sGBuf;
			cutout |= 1 << 11;
			static int a1sSaid;
			if (!a1sSaid) {
				a1sSaid = 1;
				fprintf(stderr, "mcopt-own: vGroup with tl.a1Split: the split list's halves drawn grouped (instances of %u units, class %u)\n",
					1u << vgGrp[2], vgGrp[0]);
			}
		} else if (v >= 0 && w->vg[v].copy && w->vg[v].written && w->vg[v].gArgs && argsOffset >= 0 && argsOffset % 20 == 0 && argsOffset / 20 < w->vg[v].lists) {
			vgArgs = w->vg[v].gArgs;  // (vArgsCopy: the class draw as it is, its arguments from the finish's private copy)
		} else if (v >= 0 && w->vg[v].sh > 0 && w->vg[v].written && w->vg[v].gArgs && argsOffset >= 0 && argsOffset % 20 == 0 && argsOffset / 20 < w->vg[v].lists) {
			int id = (int) (argsOffset / 20);
			uint32_t c = ownVgClass(w, v, id);
			if (c > 0 && c <= 64 && (c << w->vg[v].sh) <= 256) {
				vgGrp[0] = c;
				vgGrp[1] = ((1u << 21) + c - 1) / c;
				vgGrp[2] = (uint32_t) w->vg[v].sh;
				vgArgs = w->vg[v].gArgs;
				cutout |= 1 << 11;
			}
		}
	}
	if (cutout & OWN_K_WPRE) {
		// the water's depth pre-pass: only with this frame's shaded translucent stage, built with the water module (a library without
		// shade_own_wpre_fs, or none for this target: no pre-pass, the colour draws are then as they were). It only spares work, so
		// a pipeline that can't be made is no error either: said once, and the layer is drawn without it until the library changes.
		static int wpreKey, wpreHas;
		int hdrT = enc->colorCount > 0 && enc->colors[0]
			&& (enc->colors[0].pixelFormat == MTLPixelFormatRGBA16Float || enc->colors[0].pixelFormat == MTLPixelFormatRG11B10Float);
		if ((cutout & 15) != 3 || !w->shade || !w->shadeLib[1] || hdrT != w->shadeHdrLib) return 0;
		if (wpreLib != w->shadeLib[1] || wpreKey != w->shadeKey) {
			wpreLib = w->shadeLib[1];
			wpreKey = w->shadeKey;
			wpreHas = [w->shadeLib[1].functionNames containsObject:@"shade_own_wpre_fs"];
		}
		if (!wpreHas) return 0;
		if (!ownPipeline(w, enc, cutout, err, errCap)) {
			fprintf(stderr, "mcopt-own: no pipeline for the water's depth pre-pass (%s): the translucent layer is drawn without it\n", err && errCap > 0 ? err : "");
			if (err && errCap > 0) err[0] = 0;
			wpreHas = 0;
			return 0;
		}
	}
	// (cutoutPre) the cutout's depth pre-pass: only with this frame's shaded opaque stage and a library that has shade_own_cpre_fs. A
	// pre-pass that can't be drawn is said once and skipped, and the colour draws after it (OWN_K_CEQ) are then the plain alpha-tested
	// cutout draws they replace, until the library changes: never a colour draw with EQUAL against no pre-pass.
	static int cpreKey, cpreHas;
	if (cutout & (OWN_K_CPRE | OWN_K_CEQ)) {
		if (cpreLib != w->shadeLib[0] || cpreKey != w->shadeKey) {
			cpreLib = w->shadeLib[0];
			cpreKey = w->shadeKey;
			cpreHas = w->shade && w->shadeLib[0] && [w->shadeLib[0].functionNames containsObject:@"shade_own_cpre_fs"];
		}
		int hdrT = enc->colorCount > 0 && enc->colors[0]
			&& (enc->colors[0].pixelFormat == MTLPixelFormatRGBA16Float || enc->colors[0].pixelFormat == MTLPixelFormatRG11B10Float);
		// (four: the path tracer's capture; a fifth R8 is the TAA's particle mask)
		int guides = enc->colorCount == 4 || (enc->colorCount == 5 && enc->colors[4] && enc->colors[4].pixelFormat == MTLPixelFormatR8Unorm);
		int usable = w->shadeLib[0] && cpreHas && (cutout & 15) == 1 && guides && hdrT == w->shadeHdrLib;
		if ((cutout & OWN_K_CPRE) && usable && !ownPipeline(w, enc, cutout, err, errCap)) {
			fprintf(stderr, "mcopt-own: no pipeline for the cutout's depth pre-pass (%s): cutout is drawn alpha-tested\n", err && errCap > 0 ? err : "");
			if (err && errCap > 0) err[0] = 0;
			cpreHas = usable = 0;
		}
		if (!usable) {
			if (cutout & OWN_K_CPRE) return 0;
			cutout &= ~OWN_K_CEQ;  // (the plain cutout draw: its own alpha test, depth GREATER_EQUAL, no bias)
			equal = bias = 0;
			bound = 0;
		}
	}
	id<MTLRenderPipelineState> pso = ownPipeline(w, enc, cutout, err, errCap);
	if (!pso && vgArgs && vgGrp[0]) {
		// (no grouped pipeline: the list's plain class draw)
		cutout &= ~(1 << 11);
		vgArgs = nil;
		pso = ownPipeline(w, enc, cutout, err, errCap);
	}
	if (vgElig) w->vgStat[!vgArgs ? 5 : vgArgs == w->a1sGBuf && w->a1sGOut == (void *) args ? 4 : (id) args == w->uoccBArgs ? 3 : 2]++;
	uint8_t fbuf[256];
	if (!pso && (cutout & (1 << 12))) {
		// (a table draw without its F_QFLAT pipeline: the list's class draw instead, never the table under a plain vertex stage)
		cutout &= ~(1 << 12);
		pso = ownPipeline(w, enc, cutout, err, errCap);
		if (pso && frameLength <= (int) sizeof fbuf) {
			memcpy(fbuf, frame, (size_t) frameLength);
			*(uint32_t *) fbuf = (uint32_t) ((argsOffset / 20) * w->a1ListCap);
			frame = fbuf;
			w->exactPipeFallbacks++;
		}
	}
	if (!pso) return -1;
	int mesh = (cutout & (1 << 21)) != 0;
	if (bound) {
		if (pso != w->lastPso) [r setRenderPipelineState:pso];
		w->lastPso = pso;
		[r setDepthStencilState:equal ? w->depthEqual : greater ? w->depthGreater : w->depth];
		[r setDepthBias:bias ? 1.0f : 0 slopeScale:0 clamp:0];
		if (mesh) [r setMeshBytes:frame length:frameLength atIndex:20];
		else [r setVertexBytes:frame length:frameLength atIndex:20];
		if (mesh && (cutout & (3 << 27))) ownBindOcc(w, r, cutout);
		goto drawCall;
	}
	w->lastPso = pso;
	[r setRenderPipelineState:pso];
	[r setDepthStencilState:equal ? w->depthEqual : greater ? w->depthGreater : w->depth];
	[r setCullMode:MTLCullModeBack];
	[r setFrontFacingWinding:MTLWindingClockwise];
	[r setTriangleFillMode:MTLTriangleFillModeFill];
	[r setDepthBias:bias ? 1.0f : 0 slopeScale:0 clamp:0];
	if (mesh) {
		[r setMeshBytes:frame length:frameLength atIndex:20];
		[r setMeshBuffer:arena offset:0 atIndex:16];
		[r setMeshBuffer:sections offset:0 atIndex:17];
		[r setMeshBuffer:recs offset:0 atIndex:18];
		[r setMeshBuffer:lists offset:0 atIndex:19];
		[r setMeshBuffer:(id<MTLBuffer>) (void *) u[0] offset:(NSUInteger) u[1] atIndex:21];
		[r setMeshBuffer:(id<MTLBuffer>) (void *) u[2] offset:(NSUInteger) u[3] atIndex:22];
		[r setMeshBuffer:(id<MTLBuffer>) (void *) u[4] offset:(NSUInteger) u[5] atIndex:23];
		[r setMeshTexture:light atIndex:17];
		[r setMeshSamplerState:lightSampler atIndex:15];
		if (cutout & (3 << 27)) ownBindOcc(w, r, cutout);
		if (cutout & (1 << 29)) {
			// own_mesh_q: the per-quad path's arguments (count, start per list) and its index lists
			[r setMeshBuffer:args offset:0 atIndex:18];
			[r setMeshBuffer:indices offset:0 atIndex:25];
		}
	}
	[r setVertexBytes:frame length:frameLength atIndex:20];
	[r setVertexBuffer:arena offset:0 atIndex:16];
	[r setVertexBuffer:sections offset:0 atIndex:17];
	[r setVertexBuffer:recs offset:0 atIndex:18];
	[r setVertexBuffer:lists offset:0 atIndex:19];
	[r setVertexBuffer:(id<MTLBuffer>) (void *) u[0] offset:(NSUInteger) u[1] atIndex:21];
	[r setVertexBuffer:(id<MTLBuffer>) (void *) u[2] offset:(NSUInteger) u[3] atIndex:22];
	[r setVertexBuffer:(id<MTLBuffer>) (void *) u[4] offset:(NSUInteger) u[5] atIndex:23];
	int fsb = w->shade ? 28 : 22;  // (mcopt-shade: terrain.metal OWN_FS_GLOBALS / _TERRAIN / _FOG, and OWN_FS_ATLAS below)
	[r setFragmentBuffer:(id<MTLBuffer>) (void *) u[2] offset:(NSUInteger) u[3] atIndex:fsb];
	[r setFragmentBuffer:(id<MTLBuffer>) (void *) u[4] offset:(NSUInteger) u[5] atIndex:fsb + 1];
	[r setFragmentBuffer:(id<MTLBuffer>) (void *) u[6] offset:(NSUInteger) u[7] atIndex:fsb + 2];
	if ((cutout >> 13) & 3) [r setVertexBuffer:(id<MTLBuffer>) (void *) u[6] offset:(NSUInteger) u[7] atIndex:24];  // (F_FOGVERT: the fog block per vertex)
	[r setVertexTexture:light atIndex:17];
	[r setVertexSamplerState:lightSampler atIndex:15];
	[r setFragmentTexture:atlas atIndex:w->shade ? 26 : 16];
	[r setFragmentSamplerState:atlasSampler atIndex:14];
	if (w->shade) {  // (mcopt-shade: the lightmap per pixel, terrain.metal own_fs and shade_own_fs)
		[r setFragmentTexture:light atIndex:27];
		[r setFragmentSamplerState:lightSampler atIndex:15];
	}
drawCall:
	if (w->vcount && !mesh) [r setVertexBuffer:w->vcount offset:0 atIndex:28];
	if (!mesh && ownSwayKind(w, cutout)) mco_sway_bind(r, 30, 28, ownSwayMoves(cutout));  // (mcopt-shade 1.2.7: own_vs' F_SWAY arguments)
	if (cutout & (1 << 30)) {
		// the visibility oracle: the drawn units (vertex stage) and the units with a visible pixel (fragment stage), this sample's number
		[r setVertexBuffer:w->oracleKept offset:0 atIndex:26];
		[r setVertexBytes:&w->oracleFrame length:4 atIndex:27];
		[r setFragmentBuffer:w->oracleVis offset:0 atIndex:26];
		[r setFragmentBytes:&w->oracleFrame length:4 atIndex:27];
	}
	// the layer's debug group around the draw itself (a follow-up 'bound' draw too), so a GPU tool's groups delimit draws
	[r pushDebugGroup:ownLayerName(cutout)];
	if (vgArgs) {
		// (vGroup: frag_finish's {2^sh x class x 6, instances, 0, 0, 0} for this list, own_vs F_GROUP; vArgsCopy: its plain copy)
		static int vgSaid;
		if (!vgSaid) {
			vgSaid = 1;
			if (vgGrp[0]) fprintf(stderr, "mcopt-own: vGroup on: phase A class draws as instances of %u units\n", 1u << vgGrp[2]);
			else fprintf(stderr, "mcopt-own: vArgsCopy on: class draws read their arguments from the finish's private copy\n");
		}
		if (vgGrp[0]) [r setVertexBytes:vgGrp length:sizeof vgGrp atIndex:29];
		[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:vgGrp[0] ? w->quadIdxG : w->quadIdx indexBufferOffset:0
			indirectBuffer:vgArgs indirectBufferOffset:(NSUInteger) argsOffset];
	} else if (mesh) {
		// argsOffset: the list's {units, 1, 1} (terrain.metal frag_finish)
		[r drawMeshThreadgroupsWithIndirectBuffer:args indirectBufferOffset:(NSUInteger) argsOffset threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
			threadsPerMeshThreadgroup:MTLSizeMake((cutout & (1 << 23)) ? 128 : 32, 1, 1)];
	} else if (nonidx) {
		// the indexed arguments {count, instances, 0, 0, 0} read as {vertexCount, instanceCount, vertexStart, baseInstance};
		// the per-quad path's quad lists (-Dmcopt.own.quads.list): an entry a quad, the vertex stage reads it at vertex_id / 6
		if (indices) [r setVertexBuffer:indices offset:0 atIndex:25];
		[r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:(NSUInteger) argsOffset];
	} else if (indices) {
		// the per-quad path: the GPU-built list of arena vertex indices (its arguments carry the region's start)
		[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt32 indexBuffer:indices indexBufferOffset:0 indirectBuffer:args
			indirectBufferOffset:(NSUInteger) argsOffset];
	} else if ((cutout & (1 << 12)) && w->a1Mode == 1 && w->a1Tab[w->a1Set]) {
		// a1Exact / a2Exact: this list (id = argsOffset / 20) over its region of the cull's per-block table (the table in place of the
		// lists; the frame's listBase 0, the draw's base vertex 4 x the region's first quad slot), then its fallback class draw
		int lid = (int) (argsOffset / 20), set = w->a1Set;
		[r setVertexBuffer:w->a1Tab[set] offset:0 atIndex:19];
		// (instances of 64 quads over the region: the class draws' 16-bit quad indices, cached, with the region's base vertex)
		[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:w->quadIdx indexBufferOffset:0 indirectBuffer:w->a1Draws[set]
			indirectBufferOffset:(NSUInteger) lid * 40];
		[r setVertexBuffer:lists offset:0 atIndex:19];
		// the class draw, with instances only if the list's region or the list overflowed (frag_finish): the same pipeline, its
		// vertex stage told by listBase bit 31 to read the list as a class draw does
		if (frameLength <= (int) sizeof fbuf) {
			memcpy(fbuf, frame, (size_t) frameLength);
			*(uint32_t *) fbuf = (uint32_t) (lid * w->a1ListCap) | 0x80000000u;
			[r setVertexBytes:fbuf length:(NSUInteger) frameLength atIndex:20];
			[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:w->quadIdx indexBufferOffset:0 indirectBuffer:w->a1Draws[set]
				indirectBufferOffset:(NSUInteger) lid * 40 + 20];
			[r setVertexBytes:frame length:(NSUInteger) frameLength atIndex:20];
		}
	} else if ((cutout & (1 << 12)) && frameLength <= (int) sizeof fbuf) {
		// (a table draw without this frame's table, e.g. its buffers couldn't be made: the list's class draw through the same F_QFLAT
		// pipeline, listBase bit 31; never the table's listBase 0 against the list)
		memcpy(fbuf, frame, (size_t) frameLength);
		*(uint32_t *) fbuf = (uint32_t) ((argsOffset / 20) * w->a1ListCap) | 0x80000000u;
		[r setVertexBytes:fbuf length:(NSUInteger) frameLength atIndex:20];
		[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:w->quadIdx indexBufferOffset:0 indirectBuffer:args
			indirectBufferOffset:(NSUInteger) argsOffset];
		[r setVertexBytes:frame length:(NSUInteger) frameLength atIndex:20];
		w->exactPipeFallbacks++;
	} else {
		[r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16 indexBuffer:w->quadIdx indexBufferOffset:0 indirectBuffer:args
			indirectBufferOffset:(NSUInteger) argsOffset];
	}
	[r popDebugGroup];
	return 1;
}

// Phase B of the occlusion, in the level pass after phase A's draws: the pass is split once (mc_render_suspend), the depth
// pyramid built from its depth, every unit phase A's cull tested (args' T list) checked against it, the newly visible
// appended to lists B, and the pass reopened (mc_render_resume): the caller binds the pass's state again (MetalBridge.restorePass).
// 1 done, 0 no render encoder or depth to split.
int mco_occ(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args,
	id<MTLBuffer> lists, id<MTLBuffer> curVis, id<MTLBuffer> tested, int *hizOut, id<MTLBuffer> fat, int stage) {
	if (!enc->render || !enc->depth) return 0;
	id<MTLTexture> depth = enc->depth;
	int dw = (int) depth.width, dh = (int) depth.height;
	int hw = (dw + 1) / 2, hh = (dh + 1) / 2;
	if (!w->hiz || w->hizWidth != hw || w->hizHeight != hh) {
		for (int i = 0; i < w->hizMips; i++) [w->hizViews[i] release];
		[w->hiz release];
		int mips = 1;
		while ((hw >> mips) > 0 || (hh >> mips) > 0) mips++;
		if (mips > 16) mips = 16;
		@autoreleasepool {
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:hw height:hh mipmapped:YES];
			d.mipmapLevelCount = mips;
			d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
			d.storageMode = MTLStorageModePrivate;
			w->hiz = [w->ctx->device newTextureWithDescriptor:d];
			for (int i = 0; i < mips; i++)
				w->hizViews[i] = [w->hiz newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D levels:NSMakeRange(i, 1) slices:NSMakeRange(0, 1)];
		}
		w->hizWidth = hw;
		w->hizHeight = hh;
		w->hizMips = mips;
	}
	// the frame's screen and pyramid fields (OccFrame: screen at byte 96, hiz0 at 104, mips at 112)
	uint8_t occFrame[256];
	if (frameLength > (int) sizeof occFrame) return 0;
	memcpy(occFrame, frame, (size_t) frameLength);
	uint32_t sizes[5] = {(uint32_t) dw, (uint32_t) dh, (uint32_t) hw, (uint32_t) hh, (uint32_t) w->hizMips};
	memcpy(occFrame + 96, sizes, sizeof sizes);
	hizOut[0] = dw;
	hizOut[1] = dh;
	hizOut[2] = hw;
	hizOut[3] = hh;
	hizOut[4] = w->hizMips;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	c.label = @"own occlusion";
	{
		uint32_t two = 2;
		[c setBytes:&two length:4 atIndex:2];
	}
	[c setComputePipelineState:w->hiz0];
	[c setTexture:depth atIndex:0];
	[c setTexture:w->hizViews[0] atIndex:1];
	[c dispatchThreads:MTLSizeMake((NSUInteger) hw, (NSUInteger) hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c setComputePipelineState:w->hizn];
	for (int i = 1; i < w->hizMips; i++) {
		[c memoryBarrierWithScope:MTLBarrierScopeTextures];
		[c setTexture:w->hizViews[i - 1] atIndex:0];
		[c setTexture:w->hizViews[i] atIndex:1];
		NSUInteger mw = MAX(1, hw >> i), mh = MAX(1, hh >> i);
		[c dispatchThreads:MTLSizeMake(mw, mh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	}
	if (stage == 1) {  // probe "pyr": the split and the pyramid only
		mc_render_resume(enc, c);
		return 1;
	}
	[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
	[c setComputePipelineState:w->occ];
	[c setBytes:occFrame length:(NSUInteger) frameLength atIndex:0];
	[c setBuffer:sections offset:0 atIndex:1];
	[c setBuffer:recs offset:0 atIndex:2];
	[c setBuffer:args offset:0 atIndex:3];
	[c setBuffer:lists offset:0 atIndex:4];
	[c setBuffer:curVis offset:0 atIndex:6];
	[c setBuffer:tested offset:0 atIndex:9];
	[c setBuffer:fat offset:0 atIndex:10];
	[c setTexture:w->hiz atIndex:0];
	[c dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:21 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
	[c setComputePipelineState:w->finishB];
	[c setBytes:occFrame length:(NSUInteger) frameLength atIndex:0];
	[c dispatchThreads:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(2, 1, 1)];
	mc_render_resume(enc, c);
	return 1;
}

// Probe only: split the open render pass and reopen it with nothing in between (the split's own cost). 1 done, 0 no pass.
int mco_split(Own *w, Enc *enc) {
	if (!enc->render) return 0;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	mc_render_resume(enc, c);
	return 1;
}

// frag variants (-Dmcopt.own.frag.*): the classified cull (terrain.metal frag_*), in the pre command buffer as mco_cull. fragFrame:
// terrain.metal FragFrame; lists: its list count (<= 64).
static const char *ownCullName(int lanes) {
	return lanes == 16 ? "frag_cull_s16" : lanes == 8 ? "frag_cull_s8" : lanes == 4 ? "frag_cull_s4" : "frag_cull_s";  // (one width a run)
}

// (the shipped flags' ones are made before a world by mco_kernels_warm)
static id<MTLComputePipelineState> ownLazyKernel(Own *w, id<MTLComputePipelineState> *slot, const char *name) {
	if (!*slot) {
		@autoreleasepool {
			NSError *e = nil;
			id<MTLFunction> fn = [[w->library newFunctionWithName:[NSString stringWithUTF8String:name]] autorelease];
			*slot = fn ? [w->ctx->device newComputePipelineStateWithFunction:fn error:&e] : nil;
		}
	}
	return *slot;
}

// lanes > 0: the cull lanes (32, 16, 8 or 4; -Dmcopt.own.int.cullW) per section, over its records (frag_cull_s / _s16 / _s8 / _s4,
// -Dmcopt.own.int.cullR) instead of a thread per section. vArgs non-nil (=verify): frag_cull fills args / lists as usual, frag_cull_s fills vArgs / vLists, and frag_cull_sig writes both sets' list signatures to sig.
// -Dmcopt.own.frag.a1Exact (OwnFrag; probe key frag.a1Exact): mode 1 the cull also writes A1's per-quad table as it appends (terrain.metal
// A1Bind / fragOrderedAdd / a1Write: every A1 unit's real quads in its list's region, entry = record << 6 | quad) and frag_finish each
// A1 list's draws; mode 2 only counts A1's real quads (stats). lists: A1's list count (layer 0 of the nearer bank: ids 0 .. lists - 1),
// listCap: entries a list, set: this frame's set (0 / 1).
// -Dmcopt.own.frag.a1Exact / a2Exact: the lists with a table, a 64-bit mask over list ids (OwnFrag: A1 = the nearer bank's solid lists,
// A2 = the farther bank's solid lists and both banks' cutout lists). Without a call, the first `lists` of mco_frag_a1_exact.
#define A1_REGION 32768u  // (a1Exact / a2Exact: table blocks a list; 64 lists x 128 KB = 8 MB a set)

void mco_frag_exact_mask(Own *w, int lo, int hi) {
	w->a1MaskLo = (uint32_t) lo;
	w->a1MaskHi = (uint32_t) hi;
	w->a1MaskSet = 1;
}

// (telemetry) out[0..11]: the last completed frame's per group (A1, A2 solid, A2 cutout) {table lists, fallback lists, blocks, units}
// (the other set's draws buffer: written two frames ago at the latest); out[12]: K_EXACT draws drawn as class draws (no pipeline)
void mco_frag_exact_telemetry(Own *w, uint32_t *out) {
	memset(out, 0, 32 * sizeof(uint32_t));
	id<MTLBuffer> b = w->a1Draws[w->a1Set ^ 1];
	if (b && b.storageMode == MTLStorageModeShared && b.length >= (640 + 24) * 4) memcpy(out, (const uint32_t *) b.contents + 640, 24 * sizeof(uint32_t));
	out[24] = w->exactPipeFallbacks;
	out[25] = w->exactAllocFailed;
	out[26] = w->a1Tab[0] ? (uint32_t) w->a1Tab[0].length : 0;
	out[27] = A1_REGION;
}

void mco_frag_a1_exact(Own *w, int mode, int lists, int listCap, int set) {
	w->a1Mode = mode;
	w->a1Lists = lists;
	w->a1ListCap = listCap;
	w->a1Set = set & 1;
}

// (mco_frag_cull) a1Exact / a2Exact's buffers for the cull's reset / cull / finish kernels (terrain.metal A1Bind; an empty mask: off).
// Every list with a table gets a region of A1_REGION blocks (2^A1_SH quads each); a list past it draws its class draw (frag_finish).
int mco_a1_sh = 2;
static void ownA1Bind(Own *w, id<MTLComputeCommandEncoder> c, id<MTLBuffer> fallback) {
	uint32_t k[4] = {0, 0, 0, A1_REGION};
	// 1.2.7: Metal validates every declared kernel argument even when A1's runtime mask/mode disables all accesses.
	// Bind the already-retained section buffer for inactive slots (as for tieRing below); active paths override it.
	// Mode 0 never accesses any of these pointers; count-only mode never accesses the table. No allocation or GPU work.
	// Keep the upstream shade=false path unchanged.
	if (w->shade) {
		[c setBuffer:fallback offset:0 atIndex:22];
		[c setBuffer:fallback offset:0 atIndex:24];
		[c setBuffer:fallback offset:0 atIndex:26];
	}
	uint32_t lo = w->a1MaskSet ? w->a1MaskLo : (w->a1Lists >= 32 ? 0xFFFFFFFFu : (1u << w->a1Lists) - 1);
	uint32_t hi = w->a1MaskSet ? w->a1MaskHi : (w->a1Lists >= 64 ? 0xFFFFFFFFu : w->a1Lists > 32 ? (1u << (w->a1Lists - 32)) - 1 : 0);
	if (w->a1Mode && (lo | hi) && w->a1ListCap > 0 && !w->exactAllocFailed) {
		if (!w->a1Cnt[0]) {
			for (int i = 0; i < 2; i++) {
				w->a1Cnt[i] = [w->ctx->device newBufferWithLength:4 * 128 options:MTLResourceStorageModePrivate];
				w->a1Draws[i] = [w->ctx->device newBufferWithLength:4 * (640 + 32) options:MTLResourceStorageModeShared];
				if (w->a1Draws[i]) memset(w->a1Draws[i].contents, 0, 4 * (640 + 32));
			}
		}
		if (w->a1Mode == 1 && !w->a1Tab[0]) {
			for (int i = 0; i < 2; i++) w->a1Tab[i] = [w->ctx->device newBufferWithLength:4 * (NSUInteger) A1_REGION * 64 options:MTLResourceStorageModePrivate];
		}
		if (!w->a1Cnt[0] || !w->a1Cnt[1] || !w->a1Draws[0] || !w->a1Draws[1] || (w->a1Mode == 1 && (!w->a1Tab[0] || !w->a1Tab[1]))) {
			// (sticky: no further tries; the K_EXACT draws find no table and draw their class draws, counted)
			w->exactAllocFailed = 1;
			for (int i = 0; i < 2; i++) {
				[w->a1Tab[i] release];
				w->a1Tab[i] = nil;
			}
			w->a1Mode = 0;
		}
	}
	if (w->a1Mode && (lo | hi) && w->a1ListCap > 0 && !w->exactAllocFailed) {
		int set = w->a1Set;
		k[0] = lo;
		k[1] = hi;
		k[2] = w->a1Mode == 1 && w->a1Tab[set] ? 1 : 2;
		[c setBuffer:w->a1Cnt[set] offset:0 atIndex:22];
		[c setBuffer:w->a1Draws[set] offset:0 atIndex:24];
		if (k[2] == 1) [c setBuffer:w->a1Tab[set] offset:0 atIndex:26];
	}
	[c setBytes:k length:sizeof k atIndex:27];
}

// -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25, log2 units per instance) for the finish of a draw-argument buffer a (the frag
// cull's args, phase B's bArgs): kept only where the tail of a list's last instance stays in its own region (listCap a multiple of
// the group; else the bits are cleared in the copy *frame then points to, ffb), and the buffer's state for mco_draw (the buffer
// retained, so its address can't come back as another buffer's while the state names it). Returns the group's log2 (0: none) and
// the state's slot (-1: none).
static int ownVgPrepare(Own *w, id<MTLBuffer> a, const void **frame, int length, int listCap, int allowed, uint8_t ffb[128], int *slot) {
	*slot = -1;
	if (length < 40 || length > 128) return 0;
	uint32_t fl;
	memcpy(&fl, (const uint8_t *) *frame + 12, 4);
	int sh = (int) ((fl >> 24) & 3), cp = (int) ((fl >> 26) & 1);
	uint32_t nl;
	memcpy(&nl, (const uint8_t *) *frame + 24, 4);
	if (sh && (!allowed || listCap <= 0 || (listCap % (1 << sh)) != 0 || nl > 64)) sh = 0;
	if (cp && (!allowed || nl > 64)) cp = 0;
	int v = ownVgFind(w, a);
	if (v < 0 && (sh || cp)) {
		for (int i = 0; i < 4 && v < 0; i++)
			if (!w->vg[i].args) v = i;
		if (v < 0) {
			// (the oldest out)
			if (w->vg[0].args) [(id) w->vg[0].args release];
			[w->vg[0].gArgs release];
			for (int i = 1; i < 4; i++) w->vg[i - 1] = w->vg[i];
			v = 3;
			memset(&w->vg[3], 0, sizeof w->vg[3]);
		}
	}
	if (v >= 0) {
		if (w->vg[v].args != (void *) a) {
			if (w->vg[v].args) [(id) w->vg[v].args release];
			w->vg[v].args = (void *) [a retain];
		}
		if ((sh || cp) && !w->vg[v].gArgs) w->vg[v].gArgs = [w->ctx->device newBufferWithLength:64 * 20 options:MTLResourceStorageModePrivate];
		if (!w->vg[v].gArgs) sh = cp = 0;
		const uint8_t *g = (const uint8_t *) *frame;
		int32_t f[6];
		memcpy(&f[0], g + 12, 4);  // flags
		memcpy(&f[1], g + 16, 4);  // sizes
		memcpy(&f[2], g + 20, 4);  // sizeQuads
		memcpy(&f[3], g + 24, 4);  // lists
		memcpy(&f[4], g + 28, 4);  // classes
		memcpy(&f[5], g + 36, 4);  // run
		w->vg[v].sh = sh;
		w->vg[v].copy = !sh && cp;
		w->vg[v].written = 0;  // (until this frame's grouped writer is encoded)
		w->vg[v].flags = f[0];
		w->vg[v].sizes = MAX(1, f[1]);
		w->vg[v].sizeQuads = f[2];
		w->vg[v].lists = f[3];
		w->vg[v].classes = MAX(1, f[4]);
		w->vg[v].run = f[5];
		*slot = v;
	}
	if ((!sh && ((fl >> 24) & 3)) || (!sh && !cp && ((fl >> 26) & 1)) || (sh && ((fl >> 26) & 1))) {
		// (the bits off for the GPU too where they don't apply: no grouped arguments, no sentinels; grouping wins over the copy)
		memcpy(ffb, *frame, (size_t) length);
		fl &= ~(3u << 24);
		if (!cp || sh) fl &= ~(1u << 26);
		fl |= (uint32_t) sh << 24;
		memcpy(ffb + 12, &fl, 4);
		*frame = ffb;
	}
	return sh || cp ? (sh ? sh : -1) : 0;
}

// -Dmcopt.own.frag.vGroupFailA / vGroupFailB (test only): frag_finish_g / frag_uocc_finish_g treated as impossible to make, so the
// vGroup preflight fails and every frame draws ungrouped from the ordinary finishes (mco_vgroup_fail_test).
static int vgFailA, vgFailB;
void mco_vgroup_fail_test(int a, int b) {
	vgFailA = a;
	vgFailB = b;
}

// vGroup's preflight at the cull: both grouped writers (phase A's frag_finish_g, phase B's frag_uocc_finish_g) must exist before a
// frame may group at all. A failure is sticky (no new compile attempt each frame): from then on every frame draws ungrouped from the
// ordinary finishes, logged once with the writer(s) missing.
static int ownVgWriters(Own *w) {
	static int failed;
	if (failed) return 0;
	int a = !vgFailA && ownLazyKernel(w, &w->fragFinishG, "frag_finish_g");
	int b = !vgFailB && ownLazyKernel(w, &w->uoccFinishG, "frag_uocc_finish_g");
	if (a && b && w->quadIdxG) return 1;  // (and the grouped draws' index buffer, made at mco_new)
	failed = 1;
	fprintf(stderr, "mcopt-own: vGroup drawn ungrouped: frag_finish_g %s, frag_uocc_finish_g %s%s\n", a ? "made" : "unavailable",
		b ? "made" : "unavailable", vgFailA || vgFailB ? " (forced: vGroupFailA / vGroupFailB)" : "");
	return 0;
}

void mco_frag_cull(Own *w, Enc *enc, const void *frame, int frameLength, const void *fragFrame, int fragLength, id<MTLBuffer> sections,
	id<MTLBuffer> recs, id<MTLBuffer> args, id<MTLBuffer> lists, id<MTLBuffer> mask, int sectionCount, int listCount, int lanes,
	id<MTLBuffer> vArgs, id<MTLBuffer> vLists, id<MTLBuffer> sig, int listCap) {
	if (lanes != 32 && lanes != 16 && lanes != 8 && lanes != 4) lanes = 0;
	// -Dmcopt.own.frag.vGroup (FragFrame flags bits 24-25): see ownVgPrepare (not with =verify's second set: frag_finish runs on it too)
	uint8_t ffb[128];
	w->vgFrameA = 0;
	int vgReq = 0;  // (counted below: grouped or not)
	if (fragLength >= 40 && fragLength <= 128) {
		uint32_t fl;
		memcpy(&fl, (const uint8_t *) fragFrame + 12, 4);
		vgReq = (fl & (7u << 24)) != 0;
	}
	int vgOk = !vArgs && (!vgReq || ownVgWriters(w));
	if (vgOk && vgReq && w->uoccBArgs) {
		// (phase B's state and grouped-argument buffer made now too: if they can't be, phase A doesn't group either, so a frame never
		// draws A grouped and B ungrouped; mco_frag_uocc prepares B again for its own frame fields)
		uint8_t fb2[128];
		const void *ff2 = fragFrame;
		int bSlot = -1;
		vgOk = ownVgPrepare(w, w->uoccBArgs, &ff2, fragLength, listCap, 1, fb2, &bSlot) != 0 && bSlot >= 0;
	}
	int vgSlot = -1, vgSh = ownVgPrepare(w, args, &fragFrame, fragLength, listCap, vgOk, ffb, &vgSlot);
	const char *cullName = ownCullName(lanes);
	if (lanes > 0 && (!ownLazyKernel(w, &w->fragCullR, cullName) || (vArgs && !ownLazyKernel(w, &w->fragSig, "frag_cull_sig")))) lanes = 0;
	opNewFrame(w);  // (-Dmcopt.own.gputime: the frag path's frame for the timed uocc encoders)
	mc_pre_end_encoders(enc);
	@autoreleasepool {
		if (w->fragClearN > 0) {
			// (newly allocated buffers zeroed first, in the same pre command buffer, before the cull or any later pass reads them)
			id<MTLBlitCommandEncoder> b = [mc_pre(enc) blitCommandEncoder];
			b.label = @"own frag clear";
			for (int i = 0; i < w->fragClearN; i++) [b fillBuffer:w->fragClear[i] range:NSMakeRange(0, w->fragClear[i].length) value:0];
			[b endEncoding];
			w->fragClearN = 0;
		}
		id<MTLComputeCommandEncoder> c = [mc_profiled_compute(enc, mc_pre(enc), MTLDispatchTypeSerial) autorelease];  // (profiled while tracing)
		c.label = @"own frag cull";
		[c setBytes:frame length:frameLength atIndex:0];
		[c setBytes:fragFrame length:fragLength atIndex:11];
		[c setBuffer:sections offset:0 atIndex:1];
		[c setBuffer:recs offset:0 atIndex:2];
		[c setBuffer:args offset:0 atIndex:3];
		[c setBuffer:lists offset:0 atIndex:4];
		[c setBuffer:mask offset:0 atIndex:5];
		if (w->uoccVis) {
			[c setBuffer:w->uoccVis offset:0 atIndex:13];
			[c setBuffer:w->uoccT offset:0 atIndex:14];
			[c setBuffer:w->uoccBArgs offset:0 atIndex:15];
		}
		ownBindSolid(w, c);
		ownA1Bind(w, c, sections);
		[c setBuffer:w->tieRing ? w->tieRing : sections offset:0 atIndex:30];  // (read only under FragFrame's F_TIE_CLOSE, which needs the ring)
		[c setComputePipelineState:w->fragReset];
		NSUInteger resetThreads = (NSUInteger) MAX(listCount, 32);  // (the stats, occlusion counters, unit test, facing tally, culling funnel)
		[c dispatchThreads:MTLSizeMake(resetThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(resetThreads, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		if (lanes > 0 && !vArgs && sectionCount > 0) {
			[c setComputePipelineState:w->fragCullR];
			[c dispatchThreads:MTLSizeMake((NSUInteger) sectionCount * (NSUInteger) lanes, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		} else if (sectionCount > 0) {
			[c setComputePipelineState:w->fragCull];
			[c dispatchThreads:MTLSizeMake((NSUInteger) sectionCount, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		}
		// (vGroup / vArgsCopy: frag_finish_g and its grouped arguments, marked written once encoded; else the base's frag_finish)
		int vgEnc = vgSh != 0 && vgSlot >= 0 && w->fragFinishG && w->vg[vgSlot].gArgs;
		if (vgEnc) {
			[c setComputePipelineState:w->fragFinishG];
			[c setBuffer:w->vg[vgSlot].gArgs offset:0 atIndex:28];
		} else {
			[c setComputePipelineState:w->fragFinish];
		}
		[c dispatchThreads:MTLSizeMake((NSUInteger) listCount, 1, 1) threadsPerThreadgroup:MTLSizeMake((NSUInteger) listCount, 1, 1)];
		if (vgEnc) {
			w->vg[vgSlot].written = 1;
			w->vgFrameA = 1;
		}
		if (vgReq) w->vgStat[vgEnc ? 0 : 1]++;
		w->vgReqFrame = vgReq;
		w->a1sGOut = NULL;
		if (w->a1sOut && w->a1sKernel) {
			// (-Dmcopt.own.tl.a1Split: one list's finished arguments as two draws, mco_tl_a1split_req)
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:w->a1sKernel];
			[c setBuffer:w->a1sOut offset:0 atIndex:29];
			[c setBytes:w->a1sParams length:16 atIndex:28];
			[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
			// (vGroup: the same split of frag_finish_g's GROUPED arguments of the list into a buffer of ours, so the two halves are ranges of
			// whole groups (the tail's sentinel units in the last group, the second half); mco_draw draws them grouped, as the unsplit list
			// would be. tl.a1Split's own buffer keeps the plain halves: the draw falls back to them if the grouped pipeline can't be made)
			int vgSplit = vgSh > 0 && vgSlot >= 0 && w->vg[vgSlot].written && (int) w->a1sParams[0] < w->vg[vgSlot].lists;
			uint32_t gc = vgSplit ? ownVgClass(w, vgSlot, (int) w->a1sParams[0]) : 0;
			if (vgSplit && (gc == 0 || gc > 64 || (gc << vgSh) > 256)) vgSplit = 0;
			id<MTLBuffer> gb = nil;
			if (vgSplit) {
				int k = -1;
				for (int i = 0; i < 4 && k < 0; i++)
					if (w->a1sGKey[i] == (void *) w->a1sOut) k = i;
				for (int i = 0; i < 4 && k < 0; i++)
					if (!w->a1sGKey[i]) k = i;
				if (k < 0) {
					k = 3;  // (more than 4 split buffers seen: the last slot reused)
					[w->a1sGBufs[3] release];
					w->a1sGBufs[3] = nil;
				}
				w->a1sGKey[k] = (void *) w->a1sOut;
				if (!w->a1sGBufs[k]) w->a1sGBufs[k] = [w->ctx->device newBufferWithLength:64 options:MTLResourceStorageModePrivate];
				gb = w->a1sGBufs[k];
			}
			if (gb) {
				[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
				[c setBuffer:w->vg[vgSlot].gArgs offset:0 atIndex:3];
				[c setBuffer:gb offset:0 atIndex:29];
				[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
				[c setBuffer:args offset:0 atIndex:3];
				w->a1sGOut = (void *) w->a1sOut;
				w->a1sGBuf = gb;
				w->a1sGClass = gc;
				w->a1sGSh = (uint32_t) vgSh;
			}
			w->a1sWritten = 1;
		}
		w->a1sOut = nil;
		if (lanes > 0 && vArgs && sectionCount > 0) {
			// =verify: the record cull into the second set, then both sets' signatures
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setBuffer:vArgs offset:0 atIndex:3];
			[c setBuffer:vLists offset:0 atIndex:4];
			[c setComputePipelineState:w->fragReset];
			[c dispatchThreads:MTLSizeMake(resetThreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(resetThreads, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:w->fragCullR];
			[c dispatchThreads:MTLSizeMake((NSUInteger) sectionCount * (NSUInteger) lanes, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:w->fragFinish];
			[c dispatchThreads:MTLSizeMake((NSUInteger) listCount, 1, 1) threadsPerThreadgroup:MTLSizeMake((NSUInteger) listCount, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:w->fragSig];
			[c setBuffer:sig offset:0 atIndex:16];
			NSUInteger total = (NSUInteger) listCount * (NSUInteger) listCap;
			for (uint32_t set = 0; set < 2; set++) {
				[c setBuffer:set == 0 ? args : vArgs offset:0 atIndex:3];
				[c setBuffer:set == 0 ? lists : vLists offset:0 atIndex:4];
				[c setBytes:&set length:4 atIndex:17];
				[c dispatchThreads:MTLSizeMake(total, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
			}
			[c setBuffer:args offset:0 atIndex:3];
			[c setBuffer:lists offset:0 atIndex:4];
		}
		if (w->faceOn && w->faceArena) {
			if (!w->fragFace) {
				NSError *e = nil;
				id<MTLFunction> fn = [[w->library newFunctionWithName:@"frag_face_stats"] autorelease];
				w->fragFace = fn ? [w->ctx->device newComputePipelineStateWithFunction:fn error:&e] : nil;
				if (!w->fragFace) w->faceOn = 0;  // (stats only: off rather than failing the frame)
			}
			if (w->fragFace) {
				// every list's units, a threadgroup each (the lists' mesh dispatches {units, 1, 1} that frag_finish wrote)
				[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
				[c setComputePipelineState:w->fragFace];
				uint32_t compact = w->compact ? 1 : 0;
				[c setBytes:&compact length:4 atIndex:8];
				[c setBuffer:w->faceArena offset:0 atIndex:15];
				for (int id = 0; id < listCount; id++) {
					uint32_t lid = (uint32_t) id;
					[c setBytes:&lid length:4 atIndex:7];
					[c dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:(NSUInteger) (listCount * 5 + id * 3) * 4
						threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
				}
			}
		}
		[c endEncoding];
	}
}

// The facing tally (-Dmcopt.own.frag.facestats): on, and the arena the tally reads quads from (this frame's).
void mco_frag_face(Own *w, id<MTLBuffer> arena, int on) {
	w->faceArena = arena;
	w->faceOn = on;
}

// The depth pyramid of the open pass's depth into w->hiz (recreated for its size), on compute encoder c; fills the frame's
// screen and pyramid fields (bytes 96-115, as OccFrame and QuadFrame lay them out) in frame.
int mco_hiz_tiled = 0;  // set from Java (-Dmcopt.own.hizTile) before the first pyramid
static int mco_hiz_top = 0;  // -Dmcopt.own.hizTop: the tiled pyramid's levels from the first <= 32 x 32 up in one dispatch (own_hiz_top)
static int mco_hiz_gather = 0;  // -Dmcopt.own.hizGather: own_hiz_tile_g (mip 0 by depth gathers)
static int mco_uocc_debug = 0;  // -Dmcopt.own.frag.uoccDebug (measurement): FragTest.debug
static int mco_uocc_fast = 0;  // -Dmcopt.own.frag.testFast: uocc's unit test as frag_uocc_test_f (not with the hull test)
static int mco_uocc_box = 0;  // -Dmcopt.own.frag.testBox (with testFast): frag_uocc_test_fb
static int mco_uocc_gather = 0;  // -Dmcopt.own.frag.testGather (with testFast): frag_uocc_test_fg, given the pyramid's level views
static int mco_uocc_enc = 0;  // -Dmcopt.own.frag.uoccEnc (measurement): uocc's pyramid, test and finish each in a compute encoder of its own
static int mco_hiz_skip = 0;  // (uocc only, set around its ownPyramid call) the tiled pyramid built from level k up (own_hiz_tile_gs)

void mco_set_hiz_tiled(int on) {
	mco_hiz_tiled = on & 1;
	mco_hiz_top = (on >> 1) & 1;
	mco_hiz_gather = (on >> 2) & 1;
	mco_uocc_debug = (on >> 8) & 255;
	mco_uocc_enc = (on >> 16) & 1;
	mco_uocc_fast = (on >> 17) & 1;
	mco_uocc_box = (on >> 18) & 1;
	mco_uocc_gather = (on >> 19) & 1;
}

// (uoccEnc) the open compute encoder ended and a new one on the same command buffer, labelled: timed into op slot (-Dmcopt.own.gputime),
// else profiled like a pass
static id<MTLComputeCommandEncoder> ownNextCompute(Enc *enc, id<MTLComputeCommandEncoder> c, NSString *label, int slot) {
	[c endEncoding];
	[c release];
	c = opOn == 1 && opBuf[0] ? [opCompute(mc_frame_cmd(enc), slot, MTLDispatchTypeConcurrent) retain]
		: mc_profiled_compute(enc, mc_frame_cmd(enc), MTLDispatchTypeConcurrent);
	c.label = label;
	return c;
}

// mcopt-shade (TAAU / dynamic resolution): the world target's passes draw into the live sub-rect (0, 0, enc->width, enc->height)
// of larger textures, so the tests map clip space onto that ("screen" = the viewport, not the depth texture). The pyramid is still
// built from the whole texture: its texels along the sub-rect's edge also take in pixels outside it, which (the farthest depth
// wins) only makes those tests more conservative.
static void ownShadeSubRect(Own *w, Enc *enc, uint32_t *sizes) {
	if (!w->shade || !enc || enc->width <= 0 || enc->height <= 0) return;
	sizes[0] = MIN(sizes[0], (uint32_t) enc->width);
	sizes[1] = MIN(sizes[1], (uint32_t) enc->height);
}

static void ownPyramid(Own *w, Enc *enc, id<MTLComputeCommandEncoder> c, id<MTLTexture> depth, uint8_t *frame) {
	int dw = (int) depth.width, dh = (int) depth.height;
	// mip 0 at a power-of-two scale keeping it about 480+ texels wide (2-4 at 1080p, 8 at 5K): the pyramid's build reads the full
	// depth once and writes little; a coarser mip 0 only makes tests more conservative
	uint32_t scale = 2;
	while (dw / (int) (scale * 2) >= 960) scale *= 2;  // (scale 4 at 1080p measured slower: 16 reads a thread, fewer threads)
	if (mco_hiz_tiled) scale = 2;
	int hw = (dw + (int) scale - 1) / (int) scale, hh = (dh + (int) scale - 1) / (int) scale;
	int skip = mco_hiz_tiled && mco_hiz_skip > 0 && ownLazyKernel(w, &w->hizTileGS, "own_hiz_tile_gs") ? mco_hiz_skip : 0;
	if (mco_hiz_tiled) {
		int pad = 32 << skip;  // padded: every level of the first five built halves exactly (from level skip up)
		hw = (hw + pad - 1) / pad * pad;
		hh = (hh + pad - 1) / pad * pad;
	}
	if (!w->hiz || w->hizWidth != hw || w->hizHeight != hh) {
		for (int i = 0; i < w->hizMips; i++) [w->hizViews[i] release];
		[w->hiz release];
		int mips = 1;
		while ((hw >> mips) > 0 || (hh >> mips) > 0) mips++;
		if (mips > 16) mips = 16;
		@autoreleasepool {
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:hw height:hh mipmapped:YES];
			d.mipmapLevelCount = mips;
			d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
			d.storageMode = MTLStorageModePrivate;
			w->hiz = [w->ctx->device newTextureWithDescriptor:d];
			for (int i = 0; i < mips; i++)
				w->hizViews[i] = [w->hiz newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D levels:NSMakeRange(i, 1) slices:NSMakeRange(0, 1)];
		}
		w->hizWidth = hw;
		w->hizHeight = hh;
		w->hizMips = mips;
	}
	uint32_t sizes[5] = {(uint32_t) dw, (uint32_t) dh, (uint32_t) hw, (uint32_t) hh, (uint32_t) w->hizMips};
	ownShadeSubRect(w, enc, sizes);
	memcpy(frame + 96, sizes, sizeof sizes);
	memcpy(frame + 136, &scale, 4);  // QuadFrame.hizScale
	if (skip > 0 && w->hizMips < skip + 5) skip = 0;  // (too small a pyramid to start up there: the usual build)
	if (mco_hiz_tiled && skip > 0) {
		// (levels below skip are left unwritten: the uocc tests read level skip or coarser, FragTest.minLevel)
		// (2.0.1 opt) under TAAU dynamic resolution, dispatch only tiles covering the live sub-rect (+1 tile border for upper-mip reductions)
		uint32_t k = (uint32_t) skip;
		int tilePx = (int) scale * (16 << skip);
		NSUInteger fullX = (NSUInteger) ((hw >> skip) / 16), fullY = (NSUInteger) ((hh >> skip) / 16);
		NSUInteger tgx = MIN(fullX, (NSUInteger) (((int) sizes[0] + tilePx - 1) / tilePx + 1));
		NSUInteger tgy = MIN(fullY, (NSUInteger) (((int) sizes[1] + tilePx - 1) / tilePx + 1));
		[c setComputePipelineState:w->hizTileGS];
		[c setTexture:depth atIndex:0];
		for (int i = 0; i < 5; i++) [c setTexture:w->hizViews[skip + i] atIndex:(NSUInteger) (1 + i)];
		[c setBytes:&k length:4 atIndex:0];
		[c dispatchThreadgroups:MTLSizeMake(MAX(1, tgx), MAX(1, tgy), 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
		[c setComputePipelineState:w->hizPad];
		int i = skip + 5;
		for (; i < w->hizMips; i++) {
			NSUInteger mw = MAX(1, hw >> i), mh = MAX(1, hh >> i);
			if (mco_hiz_top && w->hizTop && mw <= 32 && mh <= 32) break;
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setTexture:w->hizViews[i - 1] atIndex:0];
			[c setTexture:w->hizViews[i] atIndex:1];
			[c dispatchThreads:MTLSizeMake(mw, mh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		}
		if (i < w->hizMips) {
			uint32_t levels = (uint32_t) MIN(11, w->hizMips - i);
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setComputePipelineState:w->hizTop];
			[c setTexture:w->hizViews[i - 1] atIndex:0];
			for (uint32_t q = 0; q < levels; q++) [c setTexture:w->hizViews[i + (int) q] atIndex:1 + q];
			[c setBytes:&levels length:4 atIndex:0];
			[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 32, 1)];
		}
		mco_hiz_skip = -skip;  // (tells the caller the level it got: -k, 0 if none)
		return;
	}
	if (mco_hiz_tiled && w->hizMips >= 5) {
		int tilePx = (int) scale * 16;
		NSUInteger fullX = (NSUInteger) (hw / 16), fullY = (NSUInteger) (hh / 16);
		NSUInteger tgx = MIN(fullX, (NSUInteger) (((int) sizes[0] + tilePx - 1) / tilePx + 1));
		NSUInteger tgy = MIN(fullY, (NSUInteger) (((int) sizes[1] + tilePx - 1) / tilePx + 1));
		[c setComputePipelineState:mco_hiz_gather && w->hizTileG ? w->hizTileG : w->hizTile];
		[c setTexture:depth atIndex:0];
		for (int i = 0; i < 5; i++) [c setTexture:w->hizViews[i] atIndex:(NSUInteger) (1 + i)];
		[c dispatchThreadgroups:MTLSizeMake(MAX(1, tgx), MAX(1, tgy), 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
		[c setComputePipelineState:w->hizPad];
		int i = 5;
		for (; i < w->hizMips; i++) {
			NSUInteger mw = MAX(1, hw >> i), mh = MAX(1, hh >> i);
			if (mco_hiz_top && w->hizTop && mw <= 32 && mh <= 32) break;  // (the rest in one threadgroup below)
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setTexture:w->hizViews[i - 1] atIndex:0];
			[c setTexture:w->hizViews[i] atIndex:1];
			[c dispatchThreads:MTLSizeMake(mw, mh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		}
		if (i < w->hizMips) {
			uint32_t levels = (uint32_t) MIN(11, w->hizMips - i);
			[c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setComputePipelineState:w->hizTop];
			[c setTexture:w->hizViews[i - 1] atIndex:0];
			for (uint32_t k = 0; k < levels; k++) [c setTexture:w->hizViews[i + (int) k] atIndex:1 + k];
			[c setBytes:&levels length:4 atIndex:0];
			[c dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 32, 1)];
		}
		return;
	}
	[c setComputePipelineState:w->hiz0];
	[c setBytes:&scale length:4 atIndex:2];
	[c setTexture:depth atIndex:0];
	[c setTexture:w->hizViews[0] atIndex:1];
	[c dispatchThreads:MTLSizeMake((NSUInteger) hw, (NSUInteger) hh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	[c setComputePipelineState:w->hizn];
	for (int i = 1; i < w->hizMips; i++) {
		[c memoryBarrierWithScope:MTLBarrierScopeTextures];
		[c setTexture:w->hizViews[i - 1] atIndex:0];
		[c setTexture:w->hizViews[i] atIndex:1];
		NSUInteger mw = MAX(1, hw >> i), mh = MAX(1, hh >> i);
		[c dispatchThreads:MTLSizeMake(mw, mh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
	}
}

// The frag occlusion (-Dmcopt.own.frag.occ) between its phases: split the open pass once, build the pyramid of its depth (ownPyramid,
// tiled with -Dmcopt.own.hizTile), reopen; the phase B draws read it (ownBindOcc). 1 done; 0 no pass or depth to split (phase B then
// tests nothing: everything that passes the clip and facing tests is visible, so the picture stays whole).
int mco_frag_occ(Own *w, Enc *enc) {
	w->fragOcc[4] = 0;
	if (!enc->render || !enc->depth) return 0;
	uint8_t qf[128];
	memset(qf, 0, sizeof qf);
	id<MTLTexture> depth = enc->depth;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	c.label = @"own frag occlusion";
	ownPyramid(w, enc, c, depth, qf);
	memcpy(w->fragOcc, qf + 96, sizeof w->fragOcc);  // {screen, hiz0, mips}
	mc_render_resume(enc, c);
	return 1;
}

// rpyr: uocc's pyramid with its mip 0 drawn by a render pass from depth (own_pyr_vs / own_pyr_fs) on command buffer cb; the levels above
// it are left to the caller (compute, from mip 0). sizes: {screen, hiz0, mips}. 0 if the pipeline can't be made (err set).
static int ownPyramidRP(Own *w, id<MTLCommandBuffer> cb, id<MTLTexture> depth, uint32_t *sizes, char *err, int errCap) {
	int dw = (int) depth.width, dh = (int) depth.height;
	int hw = ((dw + 1) / 2 + 31) / 32 * 32, hh = ((dh + 1) / 2 + 31) / 32 * 32;
	@autoreleasepool {
		if (!w->rpPso) {
			NSError *e = nil;
			MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor new] autorelease];
			pd.label = @"own frag pyramid base";
			pd.vertexFunction = [[w->library newFunctionWithName:@"own_pyr_vs"] autorelease];
			pd.fragmentFunction = [[w->library newFunctionWithName:@"own_pyr_fs"] autorelease];
			pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
			w->rpPso = pd.vertexFunction && pd.fragmentFunction ? [w->ctx->device newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
			if (!w->rpPso) {
				ownErr(e, "own_pyr", err, errCap);
				return 0;
			}
		}
		if (!w->rpHiz || w->rpW != hw || w->rpH != hh) {
			for (int i = 0; i < w->rpMips; i++) [w->rpViews[i] release];
			[w->rpHiz release];
			int mips = 1;
			while ((hw >> mips) > 0 || (hh >> mips) > 0) mips++;
			if (mips > 16) mips = 16;
			MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:hw height:hh mipmapped:YES];
			d.mipmapLevelCount = mips;
			d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
			d.storageMode = MTLStorageModePrivate;
			w->rpHiz = [w->ctx->device newTextureWithDescriptor:d];
			for (int i = 0; i < mips; i++)
				w->rpViews[i] = [w->rpHiz newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D levels:NSMakeRange(i, 1) slices:NSMakeRange(0, 1)];
			w->rpW = hw;
			w->rpH = hh;
			w->rpMips = mips;
		}
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = w->rpViews[0];
		rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
		rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
		r.label = @"own frag pyramid base";
		[r setRenderPipelineState:w->rpPso];
		[r setFragmentTexture:depth atIndex:0];
		[r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[r endEncoding];
	}
	sizes[0] = (uint32_t) dw;
	sizes[1] = (uint32_t) dh;
	sizes[2] = (uint32_t) hw;
	sizes[3] = (uint32_t) hh;
	sizes[4] = (uint32_t) w->rpMips;
	return 1;
}

// The frag path's unit occlusion buffers (-Dmcopt.own.frag.uocc): occVis (a uint per unit record), tList (uint2 per tested unit), phase B's
// draw arguments and lists (the same layout as OwnFrag's). nil turns the binding off.
void mco_frag_uocc_buffers(Own *w, id<MTLBuffer> occVis, id<MTLBuffer> tList, id<MTLBuffer> bArgs, id<MTLBuffer> listsB) {
	w->uoccVis = occVis;
	w->uoccT = tList;
	w->uoccBArgs = bArgs;
	w->uoccListsB = listsB;
}

// -Dmcopt.own.frag.tieClose: the record rings of the tie components (a uint per record, OwnTerrain), nil: none.
void mco_frag_tie_ring(Own *w, id<MTLBuffer> ring) {
	w->tieRing = ring;
}

// A buffer to zero (a blit fill) at the start of the next mco_frag_cull, before anything reads it (OwnFrag: each new occVis).
void mco_frag_clear(Own *w, id<MTLBuffer> buf) {
	if (buf && w->fragClearN < 8) w->fragClear[w->fragClearN++] = buf;
}

// -Dmcopt.own.frag.tieCloseVerify: on, and this frame's phase A lists (OwnFrag's), for the check after the unit test.
void mco_frag_tie_verify(Own *w, id<MTLBuffer> lists, int on) {
	w->tieLists = lists;
	w->tieVerify = on;
}

// The compute kernels a frame otherwise makes when it first uses them, before a world (OwnTerrain's warm-up, while no frame uses w
// yet). which: 1 the fast unit test, 2 its gathered form, 4 the grouped finishes, 8 phase A1's split, 16 the pyramid from a level
// up, 32 the animation's copy. One that fails is tried again, and reported, by the frame that needs it.
void mco_kernels_warm(Own *w, int which, int lanes) {
	if (lanes > 0) ownLazyKernel(w, &w->fragCullR, ownCullName(lanes));
	if (which & 1) ownLazyKernel(w, &w->uoccTestF, "frag_uocc_test_f");
	if (which & 2) ownLazyKernel(w, &w->uoccTestFG, "frag_uocc_test_fg");
	if (which & 4) {
		ownLazyKernel(w, &w->fragFinishG, "frag_finish_g");
		ownLazyKernel(w, &w->uoccFinishG, "frag_uocc_finish_g");
	}
	if (which & 8) ownLazyKernel(w, &w->a1sKernel, "own_tl_a1split");
	if (which & 16) ownLazyKernel(w, &w->hizTileGS, "own_hiz_tile_gs");
	if (which & 32) ownLazyKernel(w, &w->animCopy, "anim_copy");
}

// The unit occlusion's two pipelines (made by the first frame that needs them, or before it by OwnTerrain's warm-up, while no
// frame uses w yet). 0: err set.
int mco_frag_uocc_make(Own *w, char *err, int errCap) {
	if (w->uoccTest && w->uoccFinish) return 1;
	@autoreleasepool {
		NSError *e = nil;
		id<MTLFunction> t = [[w->library newFunctionWithName:@"frag_uocc_test"] autorelease];
		id<MTLFunction> f = [[w->library newFunctionWithName:@"frag_uocc_finish"] autorelease];
		w->uoccTest = t ? [w->ctx->device newComputePipelineStateWithFunction:t error:&e] : nil;
		w->uoccFinish = f ? [w->ctx->device newComputePipelineStateWithFunction:f error:&e] : nil;
		if (!w->uoccTest || !w->uoccFinish) {
			ownErr(e, "frag_uocc", err, errCap);
			[w->uoccTest release];
			[w->uoccFinish release];
			w->uoccTest = w->uoccFinish = nil;  // (both again at the next call)
			return 0;
		}
	}
	return 1;
}

// The unit occlusion between its phases: split the open pass once, the tiled pyramid of its depth, every tested unit's box against it
// (terrain.metal frag_uocc_test: next frame's phase A by frame number, this frame's phase B lists), reopen. cullFrame / fragFrame: the
// frame's CullFrame and FragFrame; clip: 16 floats (FragTest.clip); lists: the list count (the T count and dispatch follow its
// arguments). 1 split, 0 no render pass, -1 err set.
int mco_frag_uocc(Own *w, Enc *enc, const void *cullFrame, int cullLength, const void *fragFrame, int fragLength, const float *clip,
	id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args, int lists, int fine, char *err, int errCap) {
	if (!enc->render) return 0;
	// (-Dmcopt.own.frag.vGroup: phase B's class draws grouped as phase A's, frag_uocc_finish writing their arguments)
	uint8_t ffb[128];
	int vgSlot = -1, vgSh = 0;
	if (w->uoccBArgs && cullLength >= 124) {
		uint32_t cap;
		memcpy(&cap, (const uint8_t *) cullFrame + 120, 4);
		// (only in a frame whose phase A grouping was encoded, and with phase B's writer made: else B ungrouped like A)
		vgSh = ownVgPrepare(w, w->uoccBArgs, &fragFrame, fragLength, (int) cap, w->vgFrameA && !vgFailB && w->uoccFinishG, ffb, &vgSlot);
	}
	if (!mco_frag_uocc_make(w, err, errCap)) return -1;
	uint8_t qf[256];  // (ownPyramid writes the QuadFrame layout's pyramid fields, up to byte 140)
	memset(qf, 0, sizeof qf);
	uint32_t ft[28];  // FragTest: clip (16 floats), screen, hiz0, mips, fine, hull, debug, minLevel, (pad to the struct's 112 bytes)
	memset(ft, 0, sizeof ft);
	// (-Dmcopt.own.frag.pyrSkip: bits 13-14 the pyramid's first level, fixed; pyrAuto: bit 15, the level grows while the next one up
	// stays >= bits 16-23 x 64 texels wide)
	int pyrK = (fine >> 13) & 3;
	if ((fine >> 15) & 1) {
		int target = ((fine >> 16) & 255) * 64;
		pyrK = 0;
		if (enc->depth && target > 0) while (pyrK < 2 && ((int) enc->depth.width >> (pyrK + 2)) >= target) pyrK++;
	}
	memcpy(ft, clip, 64);
	id<MTLTexture> depth = enc->depth;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	c.label = @"own frag unit occlusion";
	// (-Dmcopt.own.gputime: the split's compute timed, in one encoder (slot 9) or with uoccEnc its pyramid's (6), test's and finish's)
	if (opOn == 1 && opBuf[0] && !((fine >> 12) & 1)) c = ownNextCompute(enc, c, mco_uocc_enc ? @"own frag uocc pyramid" : @"own frag unit occlusion", mco_uocc_enc ? 6 : 9);
	int noPyr = (fine >> 9) & 1;  // (diagnostic only, not exact: the previous frame's pyramid, no read of this frame's depth)
	int rPyr = (fine >> 10) & 1;  // (-Dmcopt.own.frag.rpyr: mip 0 by a render pass, then the levels above by compute)
	// (-Dmcopt.own.frag.testLate: the split in two calls. 2048: the pyramid only, in an encoder of its own; the render encoder
	// reopened after it (phase A's later part) then waits only for the pyramid's read of the depth. 4096: the test only, against
	// the pyramid the 2048 call built this frame, in an encoder after that render work: it runs under its fragment work.)
	int pyrOnly = (fine >> 11) & 1, testOnly = (fine >> 12) & 1;
	if (pyrOnly) c.label = @"own frag pyramid";
	id<MTLTexture> hizTex = w->hiz;
	if (depth && testOnly) {
		if (!w->hiz) memset(ft + 16, 0, 20);  // (no pyramid: every unit visible)
		else memcpy(ft + 16, w->uoccLastPyr, 20);
		ft[24] = w->hiz ? w->uoccLastK : 0;
		ft[21] = (uint32_t) MAX(0, fine & 255);
		ft[22] = (uint32_t) ((fine >> 8) & 1);
	} else if (depth && rPyr) {
		[c endEncoding];
		[c release];
		id<MTLCommandBuffer> cb = mc_frame_cmd(enc);  // (the level pass is already ended: nothing else is open)
		uint32_t sizes[5];
		if (!ownPyramidRP(w, cb, depth, sizes, err, errCap)) {
			mc_render_resume(enc, mc_profiled_compute(enc, cb, MTLDispatchTypeConcurrent));
			return -1;
		}
		ownShadeSubRect(w, enc, sizes);
		c = mc_profiled_compute(enc, cb, MTLDispatchTypeConcurrent);
		c.label = @"own frag unit occlusion";
		[c setComputePipelineState:w->hizPad];
		for (int i = 1; i < w->rpMips; i++) {
			if (i > 1) [c memoryBarrierWithScope:MTLBarrierScopeTextures];
			[c setTexture:w->rpViews[i - 1] atIndex:0];
			[c setTexture:w->rpViews[i] atIndex:1];
			NSUInteger mw = MAX(1, w->rpW >> i), mh = MAX(1, w->rpH >> i);
			[c dispatchThreads:MTLSizeMake(mw, mh, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		}
		memcpy(ft + 16, sizes, 20);
		ft[21] = (uint32_t) MAX(0, fine & 255);
		ft[22] = (uint32_t) ((fine >> 8) & 1);
		hizTex = w->rpHiz;
		[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
	} else if (depth && noPyr && w->hiz) {
		memcpy(ft + 16, w->uoccLastPyr, 20);
		ft[24] = w->uoccLastK;
		ft[21] = (uint32_t) MAX(0, fine & 255);
		ft[22] = (uint32_t) ((fine >> 8) & 1);
	} else if (depth) {
		int tiled = mco_hiz_tiled;
		mco_hiz_tiled = 1;  // (the tile-local pyramid, whatever the per-quad path uses)
		mco_hiz_skip = pyrK;
		ownPyramid(w, enc, c, depth, qf);
		// (ownPyramid recreates w->hiz when the pyramid's size changes: a resize, or frag.pyrSkip switched in-run; the texture read
		// before the build would be the released one)
		hizTex = w->hiz;
		uint32_t k = mco_hiz_skip < 0 ? (uint32_t) -mco_hiz_skip : 0;  // (the level it started at)
		mco_hiz_skip = 0;
		mco_hiz_tiled = tiled;
		memcpy(ft + 16, qf + 96, 20);  // {screen, hiz0, mips}
		memcpy(w->uoccLastPyr, qf + 96, 20);
		ft[24] = k;  // FragTest.minLevel
		w->uoccLastK = k;
		ft[21] = (uint32_t) MAX(0, fine & 255);  // FragTest.fine
		ft[22] = (uint32_t) ((fine >> 8) & 1);  // FragTest.hull
		[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
	}
	if (pyrOnly) {
		mc_render_resume(enc, c);
		return 1;
	}
	ft[23] = (uint32_t) mco_uocc_debug;  // FragTest.debug (measurement)
	if (mco_uocc_enc && !testOnly) c = ownNextCompute(enc, c, @"own frag uocc test", 7);
	id<MTLComputePipelineState> test = w->uoccTest;
	if (mco_uocc_fast && !ft[22]) {
		int gather = mco_uocc_gather && depth && hizTex == w->hiz && w->hiz && w->hizMips <= 12;
		test = gather ? ownLazyKernel(w, &w->uoccTestFG, "frag_uocc_test_fg") : mco_uocc_box ? ownLazyKernel(w, &w->uoccTestFB, "frag_uocc_test_fb")
			: ownLazyKernel(w, &w->uoccTestF, "frag_uocc_test_f");
		if (gather && test) for (int k = 0; k < w->hizMips; k++) [c setTexture:w->hizViews[k] atIndex:(NSUInteger) (1 + k)];
		if (!test) {
			snprintf(err, (size_t) errCap, "frag_uocc_test_f: no pipeline");
			mc_render_resume(enc, c);
			return -1;
		}
	}
	[c setComputePipelineState:test];
	[c setBytes:cullFrame length:(NSUInteger) cullLength atIndex:0];
	[c setBytes:fragFrame length:(NSUInteger) fragLength atIndex:11];
	[c setBytes:ft length:sizeof ft atIndex:17];
	[c setBuffer:sections offset:0 atIndex:1];
	[c setBuffer:recs offset:0 atIndex:2];
	[c setBuffer:args offset:0 atIndex:3];
	[c setBuffer:w->uoccVis offset:0 atIndex:13];
	[c setBuffer:w->uoccT offset:0 atIndex:14];
	[c setBuffer:w->uoccBArgs offset:0 atIndex:15];
	[c setBuffer:w->uoccListsB offset:0 atIndex:16];
	[c setTexture:depth ? hizTex : nil atIndex:0];
	[c dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:(NSUInteger) (lists * 8 + 19) * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	if (mco_uocc_enc) c = ownNextCompute(enc, c, @"own frag uocc finish", 8);
	else [c memoryBarrierWithScope:MTLBarrierScopeBuffers];
	// (vGroup / vArgsCopy: frag_uocc_finish_g and phase B's grouped arguments; else the base's frag_uocc_finish)
	int vgEnc = vgSh != 0 && vgSlot >= 0 && w->uoccFinishG && w->vg[vgSlot].gArgs;
	if (vgEnc) {
		[c setComputePipelineState:w->uoccFinishG];
		if (mco_uocc_enc) {
			// (a new encoder: the finish's inputs again)
			[c setBytes:cullFrame length:(NSUInteger) cullLength atIndex:0];
			[c setBytes:fragFrame length:(NSUInteger) fragLength atIndex:11];
			[c setBuffer:w->uoccBArgs offset:0 atIndex:15];
		}
		[c setBuffer:w->uoccListsB offset:0 atIndex:16];
		[c setBuffer:w->vg[vgSlot].gArgs offset:0 atIndex:28];
	} else {
		[c setComputePipelineState:w->uoccFinish];
	}
	[c dispatchThreads:MTLSizeMake((NSUInteger) lists, 1, 1) threadsPerThreadgroup:MTLSizeMake((NSUInteger) lists, 1, 1)];
	if (vgEnc) w->vg[vgSlot].written = 1;  // (phase B's grouped arguments encoded this frame: its draws may read them)
	if (w->tieVerify && w->tieLists && cullLength >= 124) {
		// (tieCloseVerify: phase A's submitted lists stamp their records, then each B entry is checked against them; terrain.metal)
		id<MTLComputePipelineState> va = ownLazyKernel(w, &w->tieVerifyA, "frag_tie_verify_a"), vb = ownLazyKernel(w, &w->tieVerifyB, "frag_tie_verify_b");
		uint32_t listCap;
		memcpy(&listCap, (const uint8_t *) cullFrame + 120, 4);
		if (va && vb && listCap > 0) {
			NSUInteger total = (NSUInteger) lists * listCap;
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setBuffer:w->tieLists offset:0 atIndex:4];
			[c setComputePipelineState:va];
			[c dispatchThreads:MTLSizeMake(total, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:vb];
			[c dispatchThreads:MTLSizeMake(total, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
		}
	}
	if (w->oracleTest && w->uoccVis) {
		// the visibility oracle (a sample frame): this frame's unit-test verdicts, kept for the CPU
		if (!w->oracleCopy) {
			id<MTLFunction> fn = [[w->library newFunctionWithName:@"own_oracle_copy"] autorelease];
			NSError *e = nil;
			w->oracleCopy = fn ? [w->ctx->device newComputePipelineStateWithFunction:fn error:&e] : nil;
		}
		if (w->oracleCopy) {
			uint32_t n = (uint32_t) (MIN(w->uoccVis.length, w->oracleTest.length) / 4);
			[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
			[c setComputePipelineState:w->oracleCopy];
			[c setBuffer:w->uoccVis offset:0 atIndex:0];
			[c setBuffer:w->oracleTest offset:0 atIndex:1];
			[c setBytes:&n length:4 atIndex:2];
			[c dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		}
		w->oracleTest = nil;
	}
	mc_render_resume(enc, c);
	return 1;
}

// The frag occlusion's buffers: masks (a uint per unit record, read in phase A and rewritten in phase B), the emitted-quad counters
// (4 uints at statsOffset in stats, counted when on).
void mco_frag_masks(Own *w, id<MTLBuffer> masks, id<MTLBuffer> stats, int64_t statsOffset, int on) {
	w->fragMasks = masks;
	w->fragStats = stats;
	w->fragStatsOffset = (uint64_t) statsOffset;
	w->fragStatsOn = on;
}

// The per-quad path's phase A, in the pre command buffer after mco_cull (run with occ = 2, which lists every unit it passes in
// T): clear this frame's quad visibility, size the quad threads, list last frame's visible quads (solid from the front of
// region 0, cutout from its back), finish the draws' arguments.
void mco_quads_a(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> recs, id<MTLBuffer> args, id<MTLBuffer> tested, id<MTLBuffer> prevVis,
	id<MTLBuffer> curVis, int visWords, id<MTLBuffer> idx, id<MTLBuffer> qargs, id<MTLBuffer> tfat) {
	mc_pre_end_encoders(enc);
	@autoreleasepool {
		id<MTLComputeCommandEncoder> c = opCompute(mc_pre(enc), 1, MTLDispatchTypeSerial);
		c.label = @"own quads A";
		[c setBuffer:tfat offset:0 atIndex:10];
		[c setBytes:frame length:frameLength atIndex:0];
		[c setBuffer:recs offset:0 atIndex:2];
		[c setBuffer:args offset:0 atIndex:3];
		[c setBuffer:tested offset:0 atIndex:9];
		[c setBuffer:qargs offset:0 atIndex:11];
		[c setBuffer:prevVis offset:0 atIndex:12];
		[c setBuffer:idx offset:0 atIndex:13];
		[c setBuffer:curVis offset:0 atIndex:14];
		[c setBytes:&visWords length:4 atIndex:7];
		[c setComputePipelineState:w->clearWords];
		[c dispatchThreads:MTLSizeMake((NSUInteger) MAX(1, visWords), 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c setComputePipelineState:w->qReset];
		[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qSize];
		[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qA];
		[c dispatchThreadgroupsWithIndirectBuffer:qargs indirectBufferOffset:24 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qFinish];
		[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		[c endEncoding];
	}
}

// The per-quad path's phase B, in the level pass after phase A's draws: split once, pyramid, every listed quad tested
// (visible -> this frame's visibility; not drawn in A -> region 1), finish, reopen. 1 done, 0 no pass or depth.
int mco_quads_b(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args, id<MTLBuffer> tested,
	id<MTLBuffer> prevVis, id<MTLBuffer> curVis, id<MTLBuffer> idx, id<MTLBuffer> qargs, id<MTLBuffer> arena, id<MTLBuffer> boxes, id<MTLBuffer> tfat) {
	if (!enc->render || !enc->depth) return 0;
	uint8_t qf[256];
	if (frameLength > (int) sizeof qf) return 0;
	memcpy(qf, frame, (size_t) frameLength);
	id<MTLTexture> depth = enc->depth;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	if (opOn == 1) {
		// (timed: our own encoder in place of the backend's, on the same command buffer; resume ends and releases it as it would)
		[c endEncoding];
		[c release];
		c = [opCompute(mc_frame_cmd(enc), 2, MTLDispatchTypeConcurrent) retain];
	}
	c.label = @"own quads B";
	ownPyramid(w, enc, c, depth, qf);
	if (opOn == 1) {
		// (timed apart: the pyramid's encoder ends here, the test gets its own)
		[c endEncoding];
		[c release];
		c = [opCompute(mc_frame_cmd(enc), 5, MTLDispatchTypeConcurrent) retain];
		c.label = @"own quads B test";
	}
	[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
	uint32_t units = 0, listCap = 0;
	if (frameLength >= 152) memcpy(&units, qf + 148, 4);  // QuadFrame.units
	memcpy(&listCap, qf + 128, 4);                        // QuadFrame.listCap
	if (units && (!w->qUnits || w->qUnits.length < (NSUInteger) listCap * 4)) {
		// (the old one is left alive, not released: a frame still in flight may read it; growth is rare and doubles)
		w->qUnits = [w->ctx->device newBufferWithLength:MAX((NSUInteger) listCap * 8, 4) options:MTLResourceStorageModePrivate];
	}
	uint32_t flat = 0;
	if (frameLength >= 168) memcpy(&flat, qf + 164, 4);  // QuadFrame.flat
	[c setComputePipelineState:units ? w->qBu : flat && boxes ? w->qBf : w->qB];
	[c setBytes:qf length:(NSUInteger) frameLength atIndex:0];
	[c setBuffer:sections offset:0 atIndex:1];
	[c setBuffer:recs offset:0 atIndex:2];
	[c setBuffer:args offset:0 atIndex:3];
	[c setBuffer:tested offset:0 atIndex:9];
	[c setBuffer:qargs offset:0 atIndex:11];
	[c setBuffer:prevVis offset:0 atIndex:12];
	[c setBuffer:idx offset:0 atIndex:13];
	[c setBuffer:curVis offset:0 atIndex:14];
	[c setBuffer:arena offset:0 atIndex:15];
	[c setBuffer:boxes ? boxes : arena offset:0 atIndex:17];  // (bound either way; read only with QuadFrame.box)
	[c setBuffer:tfat offset:0 atIndex:10];  // (the cull's TUnit entries; read only with QuadFrame.fatT)
	[c setTexture:w->hiz atIndex:0];
	if (units) {
		// a thread per unit (phase A's dispatch size), then a thread per quad of the units it listed
		[c setBuffer:w->qUnits offset:0 atIndex:16];
		[c dispatchThreadgroupsWithIndirectBuffer:qargs indirectBufferOffset:24 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qSize2];
		[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qBq];
		[c dispatchThreadgroupsWithIndirectBuffer:qargs indirectBufferOffset:29 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	} else {
		[c dispatchThreadgroupsWithIndirectBuffer:qargs indirectBufferOffset:20 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	}
	[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
	[c setComputePipelineState:w->qFinish];
	[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
	mc_render_resume(enc, c);
	return 1;
}

// The drawn-quad tally (-Dmcopt.own.qstats, measurement only): after the opaque lists are drawn, split the pass, build the
// pyramid of its depth, classify every quad of the lists (own_qstat), reopen. 1 done, 0 nothing to split.
int mco_qstats(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args, id<MTLBuffer> lists,
	id<MTLBuffer> arena, id<MTLBuffer> stats, int threads) {
	if (!enc->render || !enc->depth) return 0;
	uint8_t qf[256];
	if (frameLength > (int) sizeof qf) return 0;
	memcpy(qf, frame, (size_t) frameLength);
	id<MTLTexture> depth = enc->depth;
	id<MTLComputeCommandEncoder> c = mc_render_suspend(enc);
	c.label = @"own quad tally";
	ownPyramid(w, enc, c, depth, qf);
	[c memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
	[c setComputePipelineState:w->qStat];
	[c setBytes:qf length:(NSUInteger) frameLength atIndex:0];
	[c setBuffer:sections offset:0 atIndex:1];
	[c setBuffer:recs offset:0 atIndex:2];
	[c setBuffer:args offset:0 atIndex:3];
	[c setBuffer:lists offset:0 atIndex:4];
	[c setBuffer:arena offset:0 atIndex:15];
	[c setBuffer:stats offset:0 atIndex:18];
	[c setTexture:w->hiz atIndex:0];
	[c dispatchThreads:MTLSizeMake((NSUInteger) threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
	mc_render_resume(enc, c);
	return 1;
}

// The exact per-quad prefilter (-Dmcopt.own.prefilter), in the pre command buffer after mco_cull (occ = 2: every passed unit
// in T): size the quad threads, list the quads that can make a fragment (own_q_pre) into region 0, finish the arguments.
void mco_quads_pre(Own *w, Enc *enc, const void *frame, int frameLength, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> args,
	id<MTLBuffer> tested, id<MTLBuffer> idx, id<MTLBuffer> qargs, id<MTLBuffer> arena) {
	mc_pre_end_encoders(enc);
	@autoreleasepool {
		id<MTLComputeCommandEncoder> c = opCompute(mc_pre(enc), 3, MTLDispatchTypeSerial);
		c.label = @"own quad prefilter";
		[c setBytes:frame length:frameLength atIndex:0];
		[c setBuffer:sections offset:0 atIndex:1];
		[c setBuffer:recs offset:0 atIndex:2];
		[c setBuffer:args offset:0 atIndex:3];
		[c setBuffer:tested offset:0 atIndex:9];
		[c setBuffer:qargs offset:0 atIndex:11];
		[c setBuffer:idx offset:0 atIndex:13];
		[c setBuffer:arena offset:0 atIndex:15];
		[c setComputePipelineState:w->qReset];
		[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qSize];
		[c dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qPre];
		[c dispatchThreadgroupsWithIndirectBuffer:qargs indirectBufferOffset:20 * 4 threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c memoryBarrierWithScope:MTLBarrierScopeBuffers];
		[c setComputePipelineState:w->qFinish];
		[c dispatchThreads:MTLSizeMake(4, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
		[c endEncoding];
	}
}

// -Dmcopt.own.mesh.qrecVerify: in the pre command buffer, every section slot's solid / cutout records compared with their 64-byte
// copies as the per-quad readers and the vertex stage decode them (own_qrec_verify; counts added to stats).
void mco_qrec_verify(Own *w, Enc *enc, id<MTLBuffer> sections, id<MTLBuffer> recs, id<MTLBuffer> arena, id<MTLBuffer> stats, int slots) {
	if (slots <= 0) return;
	mc_pre_end_encoders(enc);
	@autoreleasepool {
		id<MTLComputeCommandEncoder> c = [mc_pre(enc) computeCommandEncoder];
		c.label = @"own qrec verify";
		uint32_t n = (uint32_t) slots;
		[c setComputePipelineState:w->qrecVerify];
		[c setBuffer:sections offset:0 atIndex:1];
		[c setBuffer:recs offset:0 atIndex:2];
		[c setBuffer:arena offset:0 atIndex:15];
		[c setBuffer:stats offset:0 atIndex:18];
		[c setBytes:&n length:4 atIndex:7];
		[c dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
		[c endEncoding];
	}
}

// The visibility oracle's buffers and this sample's frame number (OwnFrag; kind bit 30 draws bind them).
// -Dmcopt.own.vcount: own_vs' invocation counters (terrain.metal OWN_VCOUNT), bound to every vertex-stage draw.
void mco_set_vcount(Own *w, id<MTLBuffer> counters) {
	w->vcount = counters;
}

void mco_oracle(Own *w, id<MTLBuffer> kept, id<MTLBuffer> vis, uint32_t frame) {
	w->oracleKept = kept;
	w->oracleVis = vis;
	w->oracleFrame = frame;
}

// The oracle's unit-test copy for this frame's mco_frag_uocc (one use; OwnFrag keeps the buffer).
void mco_oracle_test(Own *w, id<MTLBuffer> test) {
	w->oracleTest = test;
}

// -Dmcopt.own.int.preEarly: commit the pre command buffer now (right after our cull is encoded) instead of with the frame's main
// buffer, so the GPU can start the cull while the CPU still encodes the rest of the frame. Anything recorded into the pre buffer later
// in the frame goes into a new one (mc_pre makes it on demand), committed with the frame as before; the queue keeps the order.
void mco_pre_commit(Enc *enc) {
	if (!enc->pre) return;
	mc_pre_end_encoders(enc);
	[enc->pre commit];
	[enc->pre release];
	enc->pre = nil;
}

// -Dmcopt.own.int.animCopy + atlasWrite: count rectangles (rects: 6 uints each) copied from src's mip into dst's mip in one dispatch, in the
// frame's command buffer (whatever pass or blit is open ends first; the scratch passes before it are tracked hazards). 0 if the kernel
// isn't there.
int mco_anim_copy(Own *w, Enc *enc, id<MTLTexture> src, id<MTLTexture> dst, int mip, const uint32_t *rects, int count, int maxW, int maxH) {
	if (count <= 0) return 1;
	if (!ownLazyKernel(w, &w->animCopy, "anim_copy")) return 0;
	@autoreleasepool {
		id<MTLTexture> s = [[src newTextureViewWithPixelFormat:src.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(mip, 1) slices:NSMakeRange(0, 1)] autorelease];
		id<MTLTexture> d = [[dst newTextureViewWithPixelFormat:dst.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(mip, 1) slices:NSMakeRange(0, 1)] autorelease];
		id<MTLComputeCommandEncoder> c = [mc_profiled_compute(enc, mc_frame_cmd(enc), MTLDispatchTypeSerial) autorelease];
		c.label = @"mcopt animation copy";
		[c setComputePipelineState:w->animCopy];
		[c setTexture:s atIndex:0];
		[c setTexture:d atIndex:1];
		[c setBytes:rects length:(NSUInteger) count * 24 atIndex:0];
		[c dispatchThreads:MTLSizeMake((NSUInteger) maxW, (NSUInteger) maxH, (NSUInteger) count) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		[c endEncoding];
	}
	return 1;
}

// -Dmcopt.own.int.animOnePass: count rectangles (7 uints each: srcX, srcY, dstX, dstY, w, h, mip; sorted by mip) copied from the scratch
// (one level) into dst's mips, all in ONE compute encoder (a dispatch a mip on a single-level view of dst). 0 if the kernel isn't there.
// AnimOnePass's copies as blits (no ShaderWrite usage on the atlas needed, so it keeps its lossless compression): count rects (7 ints each:
// src x, y, dst x, y (at the mip), w, h, mip) from the single-level scratch src into dst's mips, all in ONE blit encoder.
int mco_anim_blit_mips(Own *w, Enc *enc, id<MTLTexture> src, id<MTLTexture> dst, const uint32_t *rects, int count) {
	(void) w;
	if (count <= 0) return 1;
	@autoreleasepool {
		id<MTLBlitCommandEncoder> b = [mc_profiled_blit(enc, mc_frame_cmd(enc)) autorelease];
		b.label = @"mcopt animation copy (one blit encoder)";
		for (int i = 0; i < count; i++) {
			const uint32_t *r = rects + i * 7;
			[b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r[0], r[1], 0) sourceSize:MTLSizeMake(r[4], r[5], 1)
				toTexture:dst destinationSlice:0 destinationLevel:r[6] destinationOrigin:MTLOriginMake(r[2], r[3], 0)];
		}
		[b endEncoding];
	}
	return 1;
}

// AnimOnePass's preflight: the compute copy's kernel loads (1) or doesn't (0), before an atlas's upload is taken over.
int mco_anim_kernel_ready(Own *w) {
	return ownLazyKernel(w, &w->animCopy, "anim_copy") ? 1 : 0;
}

int mco_anim_copy_mips(Own *w, Enc *enc, id<MTLTexture> src, id<MTLTexture> dst, const uint32_t *rects, int count) {
	if (count <= 0) return 1;
	if (!ownLazyKernel(w, &w->animCopy, "anim_copy")) return 0;
	@autoreleasepool {
		id<MTLComputeCommandEncoder> c = [mc_profiled_compute(enc, mc_frame_cmd(enc), MTLDispatchTypeSerial) autorelease];
		c.label = @"mcopt animation copy (one encoder)";
		[c setComputePipelineState:w->animCopy];
		[c setTexture:src atIndex:0];
		uint32_t group[6 * 512];
		int i = 0;
		while (i < count) {
			int mip = (int) rects[i * 7 + 6], n = 0, maxW = 0, maxH = 0;
			while (i < count && (int) rects[i * 7 + 6] == mip && n < 512) {
				for (int k = 0; k < 6; k++) group[n * 6 + k] = rects[i * 7 + k];
				if ((int) rects[i * 7 + 4] > maxW) maxW = (int) rects[i * 7 + 4];
				if ((int) rects[i * 7 + 5] > maxH) maxH = (int) rects[i * 7 + 5];
				n++;
				i++;
			}
			id<MTLTexture> d = [[dst newTextureViewWithPixelFormat:dst.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(mip, 1) slices:NSMakeRange(0, 1)] autorelease];
			[c setTexture:d atIndex:1];
			[c setBytes:group length:(NSUInteger) n * 24 atIndex:0];
			[c dispatchThreads:MTLSizeMake((NSUInteger) maxW, (NSUInteger) maxH, (NSUInteger) n) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
		}
		[c endEncoding];
	}
	return 1;
}

// -Dmcopt.own.tl.a1Split: the next cull's encoder (mco_frag_cull) also writes list `list`'s draw arguments as two draws into
// out (terrain.metal own_tl_a1split: the first num/den of its instances, then the rest), so phase A's first part can be drawn as two render
// passes with the same units in the same order. out nil: off. The cull's arguments buffer is the one mco_frag_cull binds at 3.
// Fails closed: 0 (nothing requested) when the kernel can't be made (or -Dmcopt.own.tl.a1SplitFailTest stubs that to fail); the caller
// then draws the list unsplit. After the cull, mco_tl_a1split_written says whether this frame's arguments were actually written.
static int a1sFailTest;
void mco_tl_a1split_test(int fail) { a1sFailTest = fail; }
int mco_tl_a1split_written(Own *w) { return w->a1sWritten; }
int mco_tl_a1split_req(Own *w, id<MTLBuffer> out, int list, int num, int den) {
	w->a1sWritten = 0;
	w->a1sOut = nil;
	if (!out || num <= 0 || num >= den || a1sFailTest || !ownLazyKernel(w, &w->a1sKernel, "own_tl_a1split")) return 0;
	w->a1sOut = out;
	w->a1sParams[0] = (uint32_t) list;
	w->a1sParams[1] = (uint32_t) num;
	w->a1sParams[2] = (uint32_t) den;
	w->a1sParams[3] = 0;
	return 1;
}

// vGroup telemetry: out[0..5] = culls grouped, culls requested but ungrouped, class draws grouped from phase A's args, from phase B's,
// tl.a1Split halves drawn grouped, class draws drawn ungrouped while requested (totals since start)
void mco_vgroup_stats(Own *w, uint64_t *out) {
	for (int i = 0; i < 6; i++) out[i] = w->vgStat[i];
}
