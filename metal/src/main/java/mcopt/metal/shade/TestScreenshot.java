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
 * Read from system properties or config/mcopt.properties; nothing writes them back. Applied with the experimental switch
 * (PathGiScreenshotMixin), with path tracing on or off.
 */
public final class TestScreenshot {
	private static final String AFTER = "mcopt.test.screenshot.after", EVERY = "mcopt.test.screenshot.every",
		COUNT = "mcopt.test.screenshot.count", DIR = "mcopt.test.screenshot.dir", FLIP = "mcopt.test.screenshot.flip";
	private static ClientLevel world;
	private static long worldSeen;
	private static int taken;

	private TestScreenshot() {}

	/** End of GameRenderer.render: the frame is complete in the main target. */
	public static void frameEnd() {
		float after = Live.f(AFTER, -1);
		if (after < 0) return;
		Minecraft mc = Minecraft.getInstance();
		if (mc.level != world) {
			world = mc.level;
			worldSeen = System.nanoTime();
			taken = 0;
		}
		int count = Math.max(1, Live.i(COUNT, 1));
		if (world == null || mc.player == null || taken >= count) return;
		double due = after + taken * Math.max(0.0f, Live.f(EVERY, 5));
		if (System.nanoTime() - worldSeen < (long) (due * 1e9)) return;
		int index = ++taken;
		String flip = System.getProperty(FLIP, "").trim(), state = flip.isEmpty() ? "" : " (" + flip + "=" + Live.b(flip, false) + ")";
		String base = System.getProperty(DIR);
		Path dir = base != null && !base.isBlank() ? Path.of(base.trim()) : mc.gameDirectory.toPath().resolve("screenshots");
		Path file = dir.resolve(String.format(Locale.ROOT, "mcopt-%s-%02d.png",
			LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss", Locale.ROOT)), index)).toAbsolutePath();
		try {
			Screenshot.takeScreenshot(mc.gameRenderer.mainRenderTarget(), image -> Util.ioPool().execute(() -> {
				try (image) {
					Files.createDirectories(dir);
					image.writeToFile(file);
					System.out.println("[mcopt] test screenshot " + index + state + " written to " + file);
				} catch (Exception e) {
					System.err.println("[mcopt] test screenshot " + index + " failed: " + e);
				}
			}));
		} catch (RuntimeException e) {
			System.err.println("[mcopt] test screenshot " + index + " failed: " + e);
		}
		// the grab above has already copied this frame on the GPU timeline: the flip shows from the next frame
		if (!flip.isEmpty() && index < count) System.setProperty(flip, Boolean.toString(!Live.b(flip, false)));
	}
}
