// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.Locale;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.util.Util;

/**
 * Unattended screenshots for tests (nobody can press F2 or record the screen during a scripted run): the final frame,
 * HUD included, as the game's own F2 grab sees it, written to PNG.
 * mcopt.test.screenshot.after=<seconds>  first shot once a world has been loaded that long (unset: off, the default)
 * mcopt.test.screenshot.every=<seconds>  interval between shots (default 5)
 * mcopt.test.screenshot.count=<n>        shots per world (default 1)
 * mcopt.test.screenshot.dir=<path>       destination (default: screenshots in the game directory)
 * mcopt.test.screenshot.flip=<property>  a boolean property (live ones only, such as mcopt.shade.ptgi) flipped in memory
 *                                        after each shot but the last, for A/B pairs of one held view in one run
 * mcopt.test.screenshot.samples=<n>     while the GI reference image is on (mcopt.shade.ptgi.test.reference), each shot
 *                                        also waits until it holds n paths per texel; the log line gives the count
 * mcopt.test.screen=<page>               opens a settings page once a world has been loaded mcopt.test.screen.after seconds
 *                                        (default 3), so a shot shows it: ptgi (Path-traced lighting), ptgi-advanced, shaders
 *                                        (the main settings page); once per world
 * mcopt.test.screen.scroll=<where>       then scrolls its list: a number of GUI pixels, "end", or a section of the
 *                                        Path-traced lighting pages by its English header ("reflections", "sky")
 * mcopt.test.screen.tour=<shots>         a screenshot tour in one launch instead: shots separated by commas, each a page and
 *                                        optionally ":" and a scroll as above (ptgi,ptgi:reflections,ptgi:end,ptgi-advanced),
 *                                        starting mcopt.test.screen.after seconds after the world loads
 * mcopt.test.screen.scales=<n,...>       GUI scales to take the tour at, set live between rounds as the video options do
 *                                        (default: the current one; the window may cap a scale, the log gives the one used)
 * mcopt.test.screen.wait=<seconds>       how long each page shows before its shot (default 1.5)
 *   Each shot is mcopt-screen-<page>-<scroll>-gui<scale>.png in the screenshot directory; at the end the GUI scale is put
 *   back, the screen closed and the log says "[mcopt] test screen tour done: <n> shots".
 * Read from system properties or config/mcopt.properties; nothing writes them back. Applied with the experimental switch
 * (PathGiScreenshotMixin), with path tracing on or off. Unset, each costs one property read a frame.
 */
public final class TestScreenshot {
	private static final String AFTER = "mcopt.test.screenshot.after", EVERY = "mcopt.test.screenshot.every",
		COUNT = "mcopt.test.screenshot.count", DIR = "mcopt.test.screenshot.dir", FLIP = "mcopt.test.screenshot.flip",
		SAMPLES = "mcopt.test.screenshot.samples", SCREEN = "mcopt.test.screen", SCREEN_AFTER = "mcopt.test.screen.after",
		SCREEN_SCROLL = "mcopt.test.screen.scroll", TOUR = "mcopt.test.screen.tour", SCALES = "mcopt.test.screen.scales",
		WAIT = "mcopt.test.screen.wait";
	private static ClientLevel world;
	private static long worldSeen;
	private static int taken;
	private static boolean screenShown;
	/** The tour: the next shot (scale round * shots + shot), when its page opened (0: not yet), the GUI scale found. */
	private static int tourStep, tourScaleFound = -1;
	private static long tourOpened;
	private static boolean tourDone;

	private TestScreenshot() {}

	/** End of GameRenderer.render: the frame is complete in the main target. */
	public static void frameEnd() {
		String screen = System.getProperty(SCREEN), tour = System.getProperty(TOUR);
		float after = Live.f(AFTER, -1);
		if (after < 0 && screen == null && tour == null) return;
		Minecraft mc = Minecraft.getInstance();
		if (mc.level != world) {
			world = mc.level;
			worldSeen = System.nanoTime();
			taken = 0;
			screenShown = false;
		}
		if (tour != null) {
			tour(mc, tour);
			return;
		}
		if (screen != null && !screenShown && world != null && mc.player != null
			&& System.nanoTime() - worldSeen >= (long) (Math.max(0f, Live.f(SCREEN_AFTER, 3)) * 1e9)) {
			screenShown = true;
			mc.execute(() -> showScreen(mc, screen.trim(), System.getProperty(SCREEN_SCROLL, "")));
		}
		if (after < 0) return;
		int count = Math.max(1, Live.i(COUNT, 1));
		if (world == null || mc.player == null || taken >= count) return;
		double due = after + taken * Math.max(0.0f, Live.f(EVERY, 5));
		if (System.nanoTime() - worldSeen < (long) (due * 1e9)) return;
		// The reference image restarts on any change, so the wait is for this frame's count, not a time.
		long paths = ShadePixelGi.referencePaths(), wanted = Live.i(SAMPLES, 0);
		if (wanted > 0 && paths >= 0 && paths < wanted) return;
		int index = ++taken;
		String flip = System.getProperty(FLIP, "").trim(), state = (flip.isEmpty() ? "" : " (" + flip + "=" + Live.b(flip, false) + ")")
			+ (paths >= 0 ? " (reference " + paths + " paths)" : "");
		grab(mc, String.format(Locale.ROOT, "mcopt-%s-%02d.png",
			LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss", Locale.ROOT)), index), "test screenshot " + index + state);
		// the grab above has already copied this frame on the GPU timeline: the flip shows from the next frame
		if (!flip.isEmpty() && index < count) System.setProperty(flip, Boolean.toString(!Live.b(flip, false)));
	}

	/** This frame to PNG under the screenshot directory (written on the IO pool; the log names the file). */
	private static void grab(Minecraft mc, String name, String what) {
		String base = System.getProperty(DIR);
		Path dir = base != null && !base.isBlank() ? Path.of(base.trim()) : mc.gameDirectory.toPath().resolve("screenshots");
		Path file = dir.resolve(name).toAbsolutePath();
		try {
			Screenshot.takeScreenshot(mc.gameRenderer.mainRenderTarget(), image -> Util.ioPool().execute(() -> {
				try (image) {
					Files.createDirectories(dir);
					image.writeToFile(file);
					System.out.println("[mcopt] " + what + " written to " + file);
				} catch (Exception e) {
					System.err.println("[mcopt] " + what + " failed: " + e);
				}
			}));
		} catch (RuntimeException e) {
			System.err.println("[mcopt] " + what + " failed: " + e);
		}
	}

	/** mcopt.test.screen.tour: one shot per page and scroll at each GUI scale, one step a frame. */
	private static void tour(Minecraft mc, String tour) {
		if (tourDone || world == null || mc.player == null) return;
		long now = System.nanoTime();
		if (now - worldSeen < (long) (Math.max(0f, Live.f(SCREEN_AFTER, 3)) * 1e9)) return;
		String[] shots = tour.split(",");
		String[] scaleList = System.getProperty(SCALES, "").isBlank() ? new String[0] : System.getProperty(SCALES).split(",");
		if (tourScaleFound < 0) tourScaleFound = mc.options.guiScale().get();
		int rounds = Math.max(1, scaleList.length);
		if (tourStep >= rounds * shots.length) {
			tourDone = true;
			mc.execute(() -> {
				mc.gui.setScreen(null);
				mc.options.guiScale().set(tourScaleFound);
				mc.resizeGui();
				System.out.println("[mcopt] test screen tour done: " + tourStep + " shots");
			});
			return;
		}
		String[] shot = shots[tourStep % shots.length].trim().split(":", 2);
		String page = shot[0].trim(), where = shot.length > 1 ? shot[1].trim() : "";
		int scale = scaleList.length > 0 ? Integer.parseInt(scaleList[tourStep / shots.length].trim()) : tourScaleFound;
		if (tourOpened == 0) {
			tourOpened = now;
			mc.execute(() -> {
				if (mc.options.guiScale().get() != scale) {
					mc.options.guiScale().set(scale);
					mc.resizeGui();
				}
				showScreen(mc, page, where);
			});
			return;
		}
		if (now - tourOpened < (long) (Math.max(0.2f, Live.f(WAIT, 1.5f)) * 1e9)) return;
		int used = mc.getWindow().getGuiScale();
		String name = String.format(Locale.ROOT, "mcopt-screen-%s-%s-gui%d%s.png", page, where.isEmpty() ? "top" : where.replaceAll("[^A-Za-z0-9]", ""),
			scale, used != scale ? "-used" + used : "");
		grab(mc, name, "test screen " + page + (where.isEmpty() ? "" : ":" + where) + " at GUI scale " + scale + " (used " + used + ")");
		tourStep++;
		tourOpened = 0;
	}

	/** mcopt.test.screen: the page opened as its button opens it, then its list scrolled. */
	private static void showScreen(Minecraft mc, String page, String scroll) {
		ShadeSettingsScreen screen;
		switch (page) {
			case "shaders" -> screen = new ShadeSettingsScreen(null);
			case "ptgi" -> screen = ShadeExperimental.PTGI ? new ShadeSettingsScreen(null, ShadeGiOptions.PAGE) : null;
			case "ptgi-advanced" -> screen = ShadeExperimental.PTGI ? new ShadeSettingsScreen(null, ShadeGiOptions.ADVANCED) : null;
			default -> screen = null;
		}
		if (screen == null) {
			System.err.println("[mcopt] test screen: no page \"" + page + "\" (ptgi and ptgi-advanced need the experimental switch)");
			return;
		}
		mc.gui.setScreen(screen);
		String where = scroll.trim().toLowerCase(Locale.ROOT);
		for (var child : screen.children()) {
			if (!(child instanceof net.minecraft.client.gui.components.OptionsList list)) continue;
			double y = 0;
			if (where.equals("end")) {
				y = list.maxScrollAmount();
			} else if (!where.isEmpty() && Character.isDigit(where.charAt(0))) {
				y = Double.parseDouble(where);
			} else if (!where.isEmpty()) {
				for (var e : ShadeGiPage.SECTIONS.entrySet())
					if (e.getKey().startsWith(where)) { y = list.getRowTop(e.getValue()) - list.getRowTop(0); break; }
			}
			list.setScrollAmount(y);
			System.out.println("[mcopt] test screen " + page + " open, scrolled to " + (int) list.scrollAmount() + " of " + list.maxScrollAmount()
				+ (ShadeGiPage.SECTIONS.isEmpty() ? "" : " (sections " + ShadeGiPage.SECTIONS.keySet() + ")"));
		}
	}
}
