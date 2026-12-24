package mcopt.metal;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What mcopt needs to know about Distant Horizons before the game starts, read without loading any DH or Minecraft class:
 * whether it is installed, its version, and the rendering engine its config asks for.
 * <p>
 * DH 3.3.x and 3.4.x on 26.3 draws through the game's renderpearl API ("Blaze3D" engine), which mcopt implements in Metal. The
 * only thing standing in the way is DH's backend check, which treats every backend that isn't called "Vulkan" as OpenGL
 * and then casts the lightmap to an OpenGL texture. {@code mcopt.metal.mixin.compat.DhRenderApiMixin} answers that check
 * for Metal (idea from mcopt PR #4 by CazzaCoder). It is version-gated: it applies only to the DH versions in
 * {@link #range()}; any other DH version keeps the old rule (OpenGL), so a DH update can't
 * crash the game. {@code -Dmcopt.dh.anyVersion=true} lifts the gate for testing a newer DH.
 */
public final class DhCompat {
	public static final String MOD_ID = "distanthorizons";
	public enum Format { LEGACY_33, MODEL_34, RECORD_35, UNKNOWN }

	private DhCompat() {
	}

	public static boolean loaded() {
		try {
			return net.fabricmc.loader.api.FabricLoader.getInstance().isModLoaded(MOD_ID);
		} catch (Throwable t) {
			return false;
		}
	}

	public static boolean irisLoaded() {
		try {
			return net.fabricmc.loader.api.FabricLoader.getInstance().isModLoaded("iris");
		} catch (Throwable t) {
			return false;
		}
	}

	/** DH's version string ("3.3.4"), or "" if DH is absent or unreadable. */
	public static String version() {
		try {
			return net.fabricmc.loader.api.FabricLoader.getInstance().getModContainer(MOD_ID)
				.map(c -> c.getMetadata().getVersion().getFriendlyString()).orElse("");
		} catch (Throwable t) {
			return "";
		}
	}

	/** The backend escape hatch never turns an unknown version into a known vertex or config layout. */
	public static boolean versionSupported() {
		return Boolean.getBoolean("mcopt.dh.anyVersion") || inRange(version());
	}

	static boolean inRange(String v) {
		return format(v) != Format.UNKNOWN;
	}

	public static Format format(String v) {
		if (v == null) return Format.UNKNOWN;
		// Allow release suffixes, but never infer a layout for a later patch (e.g. 3.3.5).
		return switch (v.trim().split("[-+]", 2)[0]) {
			case "3.3.3", "3.3.4" -> Format.LEGACY_33;
			case "3.4.0", "3.4.1" -> Format.MODEL_34;
			case "3.5.0" -> Format.RECORD_35;
			default -> Format.UNKNOWN;
		};
	}

	/** DH 3.5 asks for block ids and our stages, which read them, draw its terrain (mcopt.shade.dh.blocks=false: without them; at startup). */
	public static boolean blockIds() {
		return loaded() && format(version()) == Format.RECORD_35 && Boolean.getBoolean("mcopt.shade")
			&& Boolean.parseBoolean(System.getProperty("mcopt.metal", "true"))
			&& !"false".equals(System.getProperty("mcopt.shade.dh.light")) && !"false".equals(System.getProperty("mcopt.shade.dh.blocks"));
	}

	public static String range() {
		return "3.3.3-3.3.4, 3.4.0-3.4.1, 3.5.0";
	}

	/**
	 * DH's {@code renderingEngine} setting from {@code <game dir>/config/DistantHorizons.toml} ("AUTO", "OPEN_GL",
	 * "BLAZE_3D"), or "" when the file or the key is missing (DH then uses AUTO, which is BLAZE_3D on 26.x).
	 */
	public static String renderingEngine(Path gameDir) {
		Path toml = gameDir.resolve("config").resolve("DistantHorizons.toml");
		if (!Files.isRegularFile(toml)) return "";
		try {
			Matcher m = Pattern.compile("(?m)^\\s*renderingEngine\\s*=\\s*\"?([A-Za-z0-9_]+)\"?").matcher(Files.readString(toml, StandardCharsets.UTF_8));
			return m.find() ? m.group(1).toUpperCase(java.util.Locale.ROOT) : "";
		} catch (IOException | RuntimeException e) {
			return "";
		}
	}

	/**
	 * Before DH reads its config (Profile, from the first mixin config plugin; DH loads its config in its client entrypoint),
	 * makes {@code vanillaFadeMode} NONE in {@code <game dir>/config/DistantHorizons.toml} when it would be DOUBLE_PASS: the
	 * value in the file, or DH's default when the file or the key is missing. Under mcopt-shade DOUBLE_PASS wipes the near
	 * world (FT2.8 audit idx 100: only the LODs' dark silhouette is left under the sky), and DH settles the mode at startup,
	 * so a live override can't fix it (ShadeDh). Preserve explicit modes other than DOUBLE_PASS. DH 3.4 and 3.5 delete older
	 * configs before reading any entries. Their v6 retains all v5 keys and types, adding the three Graphics.Model settings
	 * that DH fills at load. Upgrade only the known v5 -> v6 pair, leaving comments and unrelated values intact.
	 */
	public static String fixVanillaFade(Path gameDir) {
		return fixVanillaFade(gameDir, format(version()));
	}

	static String fixVanillaFade(Path gameDir, Format format) {
		if (format == Format.UNKNOWN) return null;
		int schema = format == Format.LEGACY_33 ? 5 : 6;
		Path toml = gameDir.resolve("config").resolve("DistantHorizons.toml");
		String tableName = "[client.advanced.graphics.quality]";
		String setting = "\tvanillaFadeMode = \"NONE\"\n";
		try {
			if (!Files.exists(toml)) {
				Files.createDirectories(toml.getParent());
				Files.writeString(toml, "_version = " + schema + "\n\n" + tableName + "\n" + setting, StandardCharsets.UTF_8,
					java.nio.file.StandardOpenOption.CREATE_NEW, java.nio.file.StandardOpenOption.WRITE);
				return "wrote " + toml + " with vanillaFadeMode = \"NONE\" (DH's default DOUBLE_PASS hides the near world under the shaders)";
			}
			String text = Files.readString(toml, StandardCharsets.UTF_8);
			Matcher version = Pattern.compile("(?m)^\\h*_version\\h*=\\h*(\\d+)\\h*(?:#.*)?$").matcher(text);
			boolean upgrade = false;
			if (version.find()) {
				String v = version.group(1);
				if (!v.equals("5") && !v.equals("6")) return null;
				upgrade = schema == 6 && v.equals("5");
				if (upgrade) text = text.substring(0, version.start(1)) + "6" + text.substring(version.end(1));
			}
			Matcher key = Pattern.compile("(?m)^\\h*vanillaFadeMode\\h*=\\h*([^#\\r\\n]*)").matcher(text);
			boolean changeFade = true;
			if (key.find()) {
				String value = key.group(1).stripTrailing();
				changeFade = value.matches("(?i)(?:DOUBLE_PASS|\"DOUBLE_PASS\"|'DOUBLE_PASS')");
				if (changeFade) text = text.substring(0, key.start(1)) + "\"NONE\"" + text.substring(key.start(1) + value.length());
			} else {
				Matcher table = Pattern.compile("(?m)^\\h*" + Pattern.quote(tableName) + "[^\\n]*(?:\\n|$)").matcher(text);
				if (table.find()) {
					String header = text.substring(0, table.end());
					text = header + (header.endsWith("\n") ? "" : "\n") + setting + text.substring(table.end());
				} else {
					text += (text.endsWith("\n") || text.isEmpty() ? "" : "\n") + "\n" + tableName + "\n" + setting;
				}
			}
			if (!changeFade && !upgrade) return null;
			// Stage the entire change beside the real file so an interrupted write cannot truncate the user's config.
			Path target = toml.toRealPath();
			Path temp = Files.createTempFile(target.getParent(), "DistantHorizons-", ".tmp");
			try {
				Files.writeString(temp, text, StandardCharsets.UTF_8);
				Files.move(temp, target, java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
			} finally {
				Files.deleteIfExists(temp);
			}
			return (upgrade ? "upgraded config v5 to v6" + (changeFade ? " and " : "") : "")
				+ (changeFade ? "set vanillaFadeMode = \"NONE\"" : "") + " in " + toml;
		} catch (IOException | RuntimeException e) {
			return "can't check vanillaFadeMode in " + toml + ": " + e;
		}
	}
}
