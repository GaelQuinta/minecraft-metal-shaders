// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// A red, clear, blue and half-linear-red texture on a finite architectural surface.
static void publishCutoutDonor(GiState *g, GiCell *cells, GiParams *gp, uint16_t depth, bool reverse) {
	GiModelFace face = {.minimum={0,0,depth},.maximum={32768,32768,depth},.flags=8u|(reverse?5u:4u),.material=2};
	uint32_t texels[] = {0xffff0000,0x00ff0000,0xff0000ff,0xffbc0000};
	GiDetail detail = {.u={1,0,0,0},.v={0,1,0,0},.texture={0,2,2,0},.mean={.5,0,.25,0}};
	check(mc_gi_details(g,&detail,1,texels,4),"quad donor material");
	publishModels(g,cells,gp,&face,1);
}
static double donorRed(simd_double3 at) {
	bool right=at.x-floor(at.x)>.5, top=at.y-floor(at.y)>.5;
	if (!right && !top) return 1;
	if (right && top) return pow((188./255+.055)/1.055,2.4);
	return 0;
}
