// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.Locale;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Options;
import net.minecraft.network.chat.Component;

/**
 * The game's own world-loading screen kept open, when a single-player world is entered with path tracing on, until the first
 * frame drawn with traced light (PathGiLoadingScreenMixin), so that the world first shows with it, not with plain light for
 * the seconds a cold shader cache takes. The world is drawn behind that screen as soon as the client level exists
 * (GameRenderer.extract: the level is rendered whenever it exists and the game has loaded, whatever screen is open), so the
 * scene is built and frames are traced while it shows; GiWarmUp.traced, stamped by every resolve that traced, says when.
 *
 * <p>Held once a world session, at the first moment the screen would close (armed again when the world is left), and only:
 * entering a world (not a portal, a respawn or a dimension change), single-player not opened to LAN, path tracing switched on
 * and able to run, the warm-up and the background shader builds on (without them the first frame builds what it needs
 * itself), no warm-up failure, and traced light not on screen already (a warm cache: the screen closes as it would have).
 * Released on the first traced frame, the player's "Continue without waiting", 30 s (mcopt.shade.ptgi.loadHold.cap), or when nothing will be traced (the
 * switch turned off, a failure, or no world frame tracing for 1 s). While held the screen pauses a single-player game (as a
 * pause screen), shows one grey line with what is being prepared and the button. One log line says how it ended.
 *
 * <p>The warm-up stays at the low QoS while held: world frames are drawn behind the screen, so GiWarmUp.inWorld keeps it at
 * utility, and the builds the first traced frame waits for start at user-initiated ahead of it; raised, its hundreds of
 * pipelines queued ahead of them in Metal's compiler and the hold would only be longer.
 *
 * <p>mcopt.shade.ptgi.loadHold (default true, read live) false: never held. The K key, the settings page, resource reloads
 * and multiplayer keep the action bar's line (GiWarmUp.worldFrame) as before.
 */
public final class GiLoadHold {
	static final String KEY = "mcopt.shade.ptgi.loadHold";
	private static final long IDLE_NS = 1_000_000_000L;
	/** The longest hold in seconds (default 30, read live; 1 to 120): mcopt.shade.ptgi.loadHold.cap. */
	static final String CAP = KEY + ".cap";
	/** Whether the next screen that would close is decided on (once a world session). */
	private static boolean armed = true;
	private static volatile boolean skipped;
	/** The screen held, or null. */
	private static Object held;
	private static long startNs, idleNs;

	private GiLoadHold() {}

	/** PathGiLevelExtractorMixin: the world was left; the next one entered may be held again. */
	public static void arm() {
		armed = true;
		held = null;
		startNs = 0;
		GiWarmUp.worldLeft();
	}

	/** When the hold of this world session began (System.nanoTime), 0 if the screen was not held. */
	static long startedNs() {
		return startNs;
	}

	/**
	 * PathGiLoadingScreenMixin, at the client tick where the loading screen would close: true to keep it open this tick (the
	 * game asks again on the next). join: the screen is for entering a world (its reason is not a portal).
	 */
	public static boolean hold(Object screen, boolean join) {
		try {
			if (held != screen) {
				if (!armed) return false;
				armed = false;
				String why = notNeeded(join);
				if (why != null) {
					log(0, "not needed: " + why);
					return false;
				}
				held = screen;
				startNs = System.nanoTime();
				idleNs = 0;
				skipped = false;
				System.out.println("[mcopt] PTGI load hold: the loading screen waits for traced light (" + KEY + "=false: never)");
				return true;
			}
			String end = release();
			if (end == null) return true;
			log((System.nanoTime() - startNs) / 1e9, end);
			GiWarmUp.timeline("at the load hold's release (" + end + ")", startNs);
		} catch (Throwable t) { // (never keeps the screen open by an error)
			System.out.println("[mcopt] PTGI load hold: released: " + t);
		}
		held = null;
		return false;
	}

	/** Whether the loading screen is being held now (ShadeTerrain: no settle for layouts still arriving meanwhile). */
	public static boolean active() {
		return held != null;
	}

	/** Whether this screen is being held (it then pauses a single-player game and shows the line and the button). */
	public static boolean holding(Object screen) {
		return held != null && held == screen;
	}

	/** The button: released at the next tick. */
	public static void skip() {
		skipped = true;
	}

	public static String buttonText() {
		return ShadeLang.t("Continuar sin esperar", "Continue without waiting");
	}

	/** The grey line: "Path-traced lighting: preparing shaders 12 of 31" (GiWarmUp.phase: what the frames wait for). */
	public static Component line() {
		return Options.genericValueLabel(Component.literal(ShadeGiOptions.PATH_TRACING.caption()), Component.literal(GiWarmUp.phase()));
	}

	/** Why the screen is not held, or null to hold it. */
	private static String notNeeded(boolean join) {
		if (!Live.b(KEY, true)) return "turned off (" + KEY + "=false)";
		if (!join) return "not entering a world";
		Minecraft mc = Minecraft.getInstance();
		if (!mc.hasSingleplayerServer()) return "multiplayer";
		var server = mc.getSingleplayerServer();
		if (server != null && server.isPublished()) return "open to LAN";
		if (!Live.b(ShadePathGi.KEY, false)) return "path tracing off";
		if (!ShadePathGi.enabled()) return "path tracing cannot run here";
		if (!Live.b(GiWarmUp.KEY, true) || !ShadeCompile.PARALLEL) return "no background shader builds";
		if (GiWarmUp.failed()) return "shaders failed to build";
		if (ShadePathGi.failed()) return "path tracing stopped after an error";
		if (GiWarmUp.tracedRecently()) return "traced light already on screen";
		return null;
	}

	/** How the hold ends this tick, or null to go on holding. */
	private static String release() {
		long now = System.nanoTime();
		if (GiWarmUp.tracedRecently()) return "traced";
		if (skipped) return "skipped";
		if (!Live.b(KEY, true)) return "not needed: turned off";
		if (!ShadePathGi.enabled()) return "not needed: path tracing off";
		if (GiWarmUp.failed()) return "not needed: shaders failed to build";
		if (ShadePathGi.failed()) return "not needed: path tracing stopped after an error";
		if (ShadePathGi.running()) idleNs = 0;
		else if (idleNs == 0) idleNs = now;
		else if (now - idleNs > IDLE_NS) return "not needed: no frame traced behind the screen";
		if (now - startNs > (long) (Live.f(CAP, 30f, 1f, 120f) * 1e9)) return "timeout";
		return null;
	}

	private static void log(double seconds, String how) {
		System.out.println(String.format(Locale.ROOT, "[mcopt] PTGI load hold: released after %.1f s (%s)", seconds, how));
	}
}
