// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.blaze3d.platform.InputConstants;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.invoke.MethodHandle;
import java.nio.ByteBuffer;
import java.nio.file.Path;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.Locale;
import java.util.TreeMap;
import mcopt.metal.MetalBridge;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.client.KeyMapping;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.network.chat.Component;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import static java.lang.foreign.ValueLayout.*;

/**
 * GI test capture: writes everything the native GI resolve consumes over a run of frames to a directory, for
 * tools/shade/gipixelcheck/replay.m (mcgicapture.m). Started by the key below or, without a keyboard, by
 * mcopt.gi.capture.after=<seconds> once a world has been loaded that long. Nothing runs until one of them fires.
 * mcopt.gi.capture.dir     destination (default: ptgi-captures in the game directory); each capture is a gi-<time> folder in it
 * mcopt.gi.capture.frames  consecutive frames (default 96)
 * mcopt.gi.capture.codec   lz4 (default), lzfse (smaller, slower) or none
 * mcopt.gi.capture.sceneColour  false leaves out the scene colour, which only the final composite reads
 */
public final class GiCapture {
	static final String DIR = "mcopt.gi.capture.dir", FRAMES = "mcopt.gi.capture.frames", AFTER = "mcopt.gi.capture.after",
		CODEC = "mcopt.gi.capture.codec", COLOUR = "mcopt.gi.capture.sceneColour";
	private static boolean requested, autoDone, running;
	private static ClientLevel autoWorld;
	private static long worldSeen;
	private static int lastProgress = -1;

	private GiCapture() {}

	private static final class Native {
		static MethodHandle function(String name, MemoryLayout result, MemoryLayout... args) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), FunctionDescriptor.of(result, args));
		}
		static final MethodHandle BEGIN = function("mc_gicap_begin", JAVA_INT, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT),
			POLL = function("mc_gicap_poll", JAVA_INT, JAVA_LONG, JAVA_INT),
			STOP = Linker.nativeLinker().downcallHandle(MetalBridge.library().find("mc_gicap_stop").orElseThrow(), FunctionDescriptor.ofVoid());
	}

	/** "Capture GI scene (test)": press it where something looks wrong. Unbound until assigned: a capture is gigabytes. */
	public static final class Key extends KeyMapping {
		public Key() {
			super("Capture GI scene (test)", InputConstants.UNKNOWN.getValue(), KeyMapping.Category.GAMEPLAY);
		}

		@Override
		protected boolean shouldSetOnIngameFocus() {
			return false;
		}

		@Override
		public void setDown(boolean down) {
			boolean pressed = down && !isDown();
			super.setDown(down);
			if (!pressed) return;
			Minecraft mc = Minecraft.getInstance();
			if (mc.player == null || mc.gui.screen() != null || mc.gui.overlay() != null) return;
			if (!ShadePathGi.running()) {
				say(mc, ShadeLang.t("Iluminación trazada desactivada: no hay escena que capturar", "Path-traced lighting is off: nothing to capture"));
				return;
			}
			requested = true;
		}
	}

	/** Every frame ShadePathGi traces a level, before the frame's resolve. A capture failure never stops tracing. */
	static void frame(ClientLevel level, ShadeFrame frame) {
		try {
			step(level, frame);
		} catch (Throwable e) {
			running = false;
			System.err.println("[mcopt] GI capture unavailable: " + e);
		}
	}

	private static void step(ClientLevel level, ShadeFrame frame) throws Throwable {
		if (level != autoWorld) {
			autoWorld = level;
			worldSeen = System.nanoTime();
			autoDone = false;
		}
		float after = Live.f(AFTER, -1);
		if (after >= 0 && !autoDone && System.nanoTime() - worldSeen >= (long) (after * 1e9)) {
			autoDone = true;
			requested = true;
		}
		Minecraft mc = Minecraft.getInstance();
		if (requested) {
			requested = false;
			start(mc, level, frame);
		}
		if (running) poll(mc);
	}

	/** Leaving the world writes a running capture with the frames it has; the next world reports it. */
	static void close() {
		if (!running) return;
		try {
			Native.STOP.invokeExact();
		} catch (Throwable e) {
			running = false;
			System.err.println("[mcopt] GI capture could not stop: " + e);
		}
	}

	private static void start(Minecraft mc, ClientLevel level, ShadeFrame frame) throws Throwable {
		if (running) {
			say(mc, ShadeLang.t("Ya hay una captura de GI en curso", "A GI capture is already running"));
			return;
		}
		String base = System.getProperty(DIR);
		Path dir = base != null && !base.isBlank() ? Path.of(base.trim()) : mc.gameDirectory.toPath().resolve("ptgi-captures");
		String name = "gi-" + LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss", Locale.ROOT));
		Path target = dir.resolve(name).toAbsolutePath();
		int frames = Math.clamp(Live.i(FRAMES, 96), 1, 10000);
		int options = switch (Live.s(CODEC, "lz4")) {
			case "none" -> 1;
			case "lzfse" -> 2;
			default -> 0;
		} | (Live.b(COLOUR, true) ? 0 : 4);
		ByteBuffer path = MemoryUtil.memUTF8(target.toString()), notes = MemoryUtil.memUTF8(notes(mc, level, frame, frames));
		try {
			int ok = (int) Native.BEGIN.invokeExact(MemoryUtil.memAddress(path), MemoryUtil.memAddress(notes), frames, options);
			if (ok == 0) {
				say(mc, ShadeLang.t("No se pudo crear ", "Could not create ") + target);
				return;
			}
		} finally {
			MemoryUtil.memFree(path);
			MemoryUtil.memFree(notes);
		}
		running = true;
		lastProgress = -1;
		System.out.println("[mcopt] GI capture of " + frames + " frames into " + target);
		say(mc, ShadeLang.t("Capturando escena de GI: ", "Capturing GI scene: ") + name);
	}

	private static void poll(Minecraft mc) throws Throwable {
		try (MemoryStack stack = MemoryStack.stackPush()) {
			long message = stack.ncalloc(1, 1, 1200);
			int state = (int) Native.POLL.invokeExact(message, 1200);
			String text = MemoryUtil.memUTF8(message);
			if (state == 4) {
				running = false;
				say(mc, ShadeLang.t("Escena de GI capturada: ", "GI scene captured: ") + Path.of(text).getFileName());
				System.out.println("[mcopt] GI capture written to " + text);
			} else if (state == -1) {
				running = false;
				say(mc, ShadeLang.t("Falló la captura de GI: ", "GI capture failed: ") + text);
			} else if (state == 0) {
				running = false; // reported by an earlier poll
			} else if (state == 2) {
				int done = text.isEmpty() ? 0 : Integer.parseInt(text.substring(0, text.indexOf('/')));
				if (done / 16 != lastProgress / 16) say(mc, ShadeLang.t("Capturando escena de GI: ", "Capturing GI scene: ") + text);
				lastProgress = done;
			}
		}
	}

	private static void say(Minecraft mc, String text) {
		if (mc.player != null) mc.player.sendOverlayMessage(Component.literal(text));
	}

	// For people identifying a capture, stored as "game" in its manifest.json.
	private static String notes(Minecraft mc, ClientLevel level, ShadeFrame frame, int frames) {
		StringBuilder b = new StringBuilder("{");
		field(b, "minecraft", version("minecraft"));
		field(b, "mod", version("mcopt-metal"));
		field(b, "java", System.getProperty("java.version"));
		field(b, "os", System.getProperty("os.name") + " " + System.getProperty("os.version"));
		field(b, "dimension", level.dimension().identifier().toString());
		b.append(String.format(Locale.ROOT, "\"camera\":[%.4f,%.4f,%.4f],", frame.cameraX, frame.cameraY, frame.cameraZ));
		var player = mc.getCameraEntity() != null ? mc.getCameraEntity() : mc.player;
		if (player != null)
			b.append(String.format(Locale.ROOT, "\"feet\":[%.4f,%.4f,%.4f],\"yaw\":%.3f,\"pitch\":%.3f,", player.getX(), player.getY(), player.getZ(),
				player.getYRot(), player.getXRot()));
		b.append(String.format(Locale.ROOT, "\"gameTime\":%d,\"sunPhase\":%.5f,\"raining\":%b,\"thundering\":%b,\"frames\":%d,",
			level.getGameTime(), frame.dayTime, level.isRaining(), level.isThundering(), frames));
		field(b, "status", ShadePixelGi.status());
		// Every mcopt option in effect: the GI page, the test switches and the renderer settings it depends on.
		b.append("\"options\":{");
		TreeMap<String, String> options = new TreeMap<>();
		System.getProperties().forEach((k, v) -> { if (k.toString().startsWith("mcopt.")) options.put(k.toString(), v.toString()); });
		options.forEach((k, v) -> field(b, k, v));
		if (!options.isEmpty()) b.setLength(b.length() - 1);
		return b.append("}}").toString();
	}

	private static String version(String mod) {
		return FabricLoader.getInstance().getModContainer(mod).map(c -> c.getMetadata().getVersion().getFriendlyString()).orElse("unknown");
	}

	private static void field(StringBuilder b, String key, String value) {
		b.append('"').append(escape(key)).append("\":\"").append(escape(value)).append("\",");
	}

	private static String escape(String s) {
		StringBuilder b = new StringBuilder();
		for (char c : (s == null ? "" : s).toCharArray()) {
			if (c == '"' || c == '\\') b.append('\\').append(c);
			else if (c < 0x20) b.append(String.format(Locale.ROOT, "\\u%04x", (int) c));
			else b.append(c);
		}
		return b.toString();
	}
}
