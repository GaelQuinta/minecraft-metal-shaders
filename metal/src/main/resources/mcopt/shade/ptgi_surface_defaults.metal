// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Built-in surface defaults for vanilla blocks without labPBR data: Fresnel F0 at normal incidence
// (linear RGB) and perceptual roughness (GGX alpha = roughness squared), one row per class. The
// index is the class ShadeGiSurfaces writes into the fraction of a cell's block state id (sky.y =
// id + class / 128, exact for ids below 2^17; nothing else on the GPU reads sky.y). Rows are in the
// order of ShadeGiSurfaces.Surface and must keep its values: GI_HIGHLIGHTS_ONLY in the pixel
// fixture compares the two tables and decodes every class here.
// Where each family's numbers come from is written beside the Java table.
constant uint GI_SURFACE_CLASSES = 34;
constant float4 giSurfaceTable[GI_SURFACE_CLASSES] = {
	{0, 0, 0, 1},                 // NONE
	{.02, .02, .02, .05},         // WATER
	{.018, .018, .018, .10},      // ICE
	{.018, .018, .018, .30},      // PACKED_ICE
	{.018, .018, .018, .15},      // BLUE_ICE
	{.04, .04, .04, .03},         // GLASS
	{.045, .045, .045, .50},      // POLISHED_STONE
	{.04, .04, .04, .55},         // POLISHED_DEEPSLATE
	{.04, .04, .04, .50},         // POLISHED_BLACKSTONE
	{.04, .04, .04, .55},         // POLISHED_BASALT
	{.04, .04, .04, .55},         // POLISHED_TUFF
	{.045, .045, .045, .35},      // QUARTZ
	{.045, .045, .045, .25},      // SMOOTH_QUARTZ
	{.04, .04, .04, .80},         // TERRACOTTA (no block maps to it: ShadeGiSurfaces)
	{.04, .04, .04, .15},         // GLAZED_TERRACOTTA
	{.04, .04, .04, .65},         // CONCRETE (no block maps to it: ShadeGiSurfaces)
	{.56, .57, .58, .35},         // IRON
	{1, .71, .29, .30},           // GOLD
	{.95, .64, .54, .35},         // COPPER
	{.80, .56, .47, .45},         // EXPOSED_COPPER
	{.25, .30, .27, .65},         // WEATHERED_COPPER
	{.04, .04, .04, .75},         // OXIDIZED_COPPER
	{.30, .28, .28, .35},         // NETHERITE
	{.04, .04, .04, .20},         // OBSIDIAN
	{.045, .045, .045, .25},      // AMETHYST
	{.02, .02, .02, .40},         // MUD (no block maps to it: ShadeGiSurfaces)
	{.17, .17, .17, .10},         // DIAMOND (new: added with the built-in materials)
	{.05, .05, .05, .15},         // EMERALD (new: added with the built-in materials)
	{.56, .57, .58, .55},         // CAST_IRON (new: added with the built-in materials)
	{.95, .64, .54, .25},         // WAXED_COPPER (new: added with the built-in materials)
	{.80, .56, .47, .35},         // WAXED_EXPOSED_COPPER (new: added with the built-in materials)
	{.25, .30, .27, .55},         // WAXED_WEATHERED_COPPER (new: added with the built-in materials)
	{.04, .04, .04, .65},         // WAXED_OXIDIZED_COPPER (new: added with the built-in materials)
	{.045, .045, .045, .70},      // QUARTZ_BRICKS (quartz bricks, chiseled quartz, quartz pillar)
};
// The class of a cell, 0 (no default) for a cell without one, a negative id (unloaded) or an id too
// large to carry a fraction. The fraction's top bit (64 / 128) is not part of the class: giFullBrightRaster.
static uint giSurfaceClass(float id) {
	if (!(id >= 0) || id >= 131072) return 0;
	uint code = uint(round((id - floor(id)) * 128)) & 63u;
	return code < GI_SURFACE_CLASSES ? code : 0;
}
// A block vanilla draws at sky and block light 15 whatever surrounds it (BlockState.emissiveRendering: magma, an active
// sculk sensor): ShadeGiSurfaces.encode adds 64 to the class code in the fraction of the cell's sky.y.
static bool giFullBrightRaster(float id) {
	return id >= 0 && id < 131072 && uint(round((id - floor(id)) * 128)) >= 64u;
}
static float4 giSurfaceDefaults(uint surface) {
	return giSurfaceTable[min(surface, GI_SURFACE_CLASSES - 1)];
}
// mcopt.shade.ptgi.test.materials (docs/dev/PTGI_ISOLATION.md): built-in materials for reflections and emission.
// Function constant 58 is set only in the pipelines of frames that have the switch on: the rough-reflection trace and
// composition (ptgi_rough_reflections.metal), the highlights (ptgi_highlights.metal) and the composition of visible
// emission (ptgi_compose.metal). Undefined, everything it guards compiles out.
constant bool GI_MATERIALS_SET [[function_constant(58)]];
constant bool GI_MATERIALS = is_function_constant_defined(GI_MATERIALS_SET) && GI_MATERIALS_SET;
// A class the built-in rough reflections cover: opaque (water, ice and glass are drawn after the guides and have mirrors
// of their own) and at most .6 rough (quartz bricks, oxidized copper and the other matte classes keep the highlights alone).
static bool giSurfaceReflects(uint surface) {
	return surface != 0 && surface != 1 && surface != 2 && surface != 5 && giSurfaceDefaults(surface).w <= .6;
}
// A metal's F0 is coloured or high; a dielectric's is the same few percent in every channel.
static bool giSurfaceMetal(float4 surface) { return max3(surface.r, surface.g, surface.b) > .2; }
