// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

/**
 * The gate for experimental features, read once at startup like {@link Shade#ENABLED}: a static final, so with it off every
 * hook behind it is dead code, no experimental mixin is applied and no experimental option or key binding exists. The
 * settings screen writes it to config/mcopt.properties (ShadeExperimentalToggle); it applies at the next start.
 * System properties only: tools that pack ShadeLook can load this class without the game.
 */
public final class ShadeExperimental {
	public static final String KEY = "mcopt.shade.experimental";
	public static final boolean ON = Boolean.getBoolean("mcopt.shade") && Boolean.parseBoolean(System.getProperty("mcopt.metal", "true"))
		&& Boolean.getBoolean(KEY);
	/** Path-traced global illumination (docs/dev/PTGI.md), the only experimental feature so far. */
	public static final boolean PTGI = ON;
	public static final String DEV_KEY = "mcopt.shade.ptgi.dev";
	/**
	 * -Dmcopt.shade.ptgi.dev=true, on top of PTGI: path tracing's developer aids, the "(test)" key bindings (GiTestKey,
	 * GiCapture.Key), the GI scene capture (GiCapture, mcgicapture.m) and the unattended screenshot (TestScreenshot, through
	 * PathGiScreenshotMixin). Off by default; off, none of them is registered, applied or reachable.
	 */
	public static final boolean PTGI_DEV = PTGI && Boolean.getBoolean(DEV_KEY);

	private ShadeExperimental() {
	}
}
