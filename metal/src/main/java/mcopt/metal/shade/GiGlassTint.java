// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * Stained glass panes tint traced light as fully as the raster's coloured shadow does, a look test switch
 * (mcopt.shade.ptgi.test.look.glassTint, off by default; docs/dev/PTGI_ISOLATION.md).
 *
 * <p>A glass cell stores a base-2 optical depth per block (ShadeGiMaterials.glassDensity: the mean transmission T of the
 * author's shadow_tint_fs colour rule over the glass texture), and the trace's absorption march integrates it over the
 * distance a ray spends inside the glass. Through a full block that is T, as the author's tint map gives the floor. A pane is
 * the same texture on a bar 2/16 of a block thick (giPaneOpticalDepth in ptgi.metal), so straight through it the trace passed
 * T^(1/8): a red pane that colours the floor deep red in the raster gave the traced bounce, sky and lamp light behind it only a
 * faint pink. With the switch a pane's optical depth is scaled by the bar's inverse thickness, so straight through a pane the
 * trace passes T, as through a block and as the raster's patch shows; slanting rays pass T to the power of their path length
 * over the bar's thickness, as a slanting ray through a block does. Every traced consumer of the march takes it at once (the
 * sun at path vertices, the window sun's donors, sky light, lamps, light shafts, the light volume of translucents, the
 * mirrors). A zero density stays zero, so clear and white, light grey and grey stained panes stay neutral and a scene's set
 * of absorbers, and so its pipelines, are unchanged; densities only grow, so the switch only removes light. Pure maths, no
 * game types: the pixel fixture's LookGlass tool checks it against the shader's bar.
 */
public final class GiGlassTint {
	public static final String KEY = "mcopt.shade.ptgi.test.look.glassTint";
	/** A pane's bar in blocks across, as giPaneOpticalDepth draws it (7/16 to 9/16 of the cell). */
	public static final float PANE_BAR = 2f / 16f;

	private GiGlassTint() {
	}

	/** What a cell's glass optical depth is multiplied by: the bar's inverse thickness for a pane with the switch on, else 1. */
	public static float scale(boolean pane, boolean on) {
		return pane && on ? 1f / PANE_BAR : 1f;
	}
}
