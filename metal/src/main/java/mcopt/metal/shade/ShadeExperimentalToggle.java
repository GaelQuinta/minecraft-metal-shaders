// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import net.minecraft.ChatFormatting;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.components.Button;
import net.minecraft.client.gui.components.OptionsList;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.Component;

/**
 * The settings screen's "Experimental" section: the switch for {@link ShadeExperimental} (off by default, applied at the
 * next start, as ShadeToggle's) and, once it is on, the experimental features' own pages. With the switch off none of
 * their options, keys or mixins exist.
 */
final class ShadeExperimentalToggle {
	/** What the config file holds after a click this session; null: untouched (the running state). */
	static Boolean pending;

	private ShadeExperimentalToggle() {
	}

	private static boolean target() {
		String draft = ShadeSettings.deferredValue(ShadeExperimental.KEY);
		if (draft != null) return Boolean.parseBoolean(draft);
		return pending != null ? pending : ShadeExperimental.ON;
	}

	private static Component label() {
		String state = target() ? ShadeLang.t("Sí", "On") : ShadeLang.t("No", "Off");
		String later = target() != ShadeExperimental.ON ? ShadeLang.t(" (al reiniciar)", " (after restart)") : "";
		return Component.literal(ShadeLang.t("Funciones experimentales", "Experimental features") + ": " + state + later);
	}

	/** The main page's last section (ShadeSettingsScreen.addOptions). */
	static void addTo(ShadeSettingsScreen screen, OptionsList list) {
		Minecraft mc = Minecraft.getInstance();
		list.addHeader(Component.literal(ShadeLang.t("Experimental", "Experimental")).withStyle(ChatFormatting.UNDERLINE, ChatFormatting.BOLD));
		// full-width rows, as the Shaders switch and the Fantasy page above them
		list.addBig(Button.builder(label(), b -> {
			set(mc.gameDirectory.toPath(), !target());
			b.setMessage(label());
		}).tooltip(Tooltip.create(Component.literal(ShadeLang.t(
			"Muestra funciones aún en pruebas, como la iluminación trazada. Pueden tener errores o costar rendimiento. Se aplica al reiniciar el juego.",
			"Show features that are still being tested, such as path-traced lighting. They may have bugs or cost performance. Applies after restarting the game.")))).build());
		if (ShadeExperimental.PTGI) {
			ShadeOptions.Page page = ShadeGiOptions.PAGE;
			list.addBig(Button.builder(Component.literal(page.title() + "..."), b -> screen.open(page))
				.tooltip(Tooltip.create(Component.literal(ShadeLang.t(page.tipEs(), page.tipEn())))).build());
		}
	}

	/** Writes mcopt.shade.experimental=true or false to config/mcopt.properties (its line replaced, or added at the end). */
	private static synchronized void set(Path gameDir, boolean on) {
		if (ShadeSettings.defer(ShadeExperimental.KEY, Boolean.toString(on))) return;
		Path file = gameDir.resolve("config").resolve("mcopt.properties");
		try {
			List<String> lines = Files.exists(file) ? new ArrayList<>(Files.readAllLines(file, StandardCharsets.UTF_8)) : new ArrayList<>();
			boolean found = false;
			for (int i = 0; i < lines.size(); i++) {
				if (lines.get(i).trim().matches("mcopt\\.shade\\.experimental\\s*[=:].*")) {
					lines.set(i, ShadeExperimental.KEY + "=" + on);
					found = true;
				}
			}
			if (!found) lines.add(ShadeExperimental.KEY + "=" + on);
			Files.createDirectories(file.getParent());
			Files.write(file, lines, StandardCharsets.UTF_8);
			pending = on;
			System.out.println("[mcopt] shade: " + ShadeExperimental.KEY + "=" + on + " written to " + file + " (applies at the next start)");
		} catch (IOException e) {
			System.out.println("[mcopt] shade: could not write " + ShadeExperimental.KEY + ": " + e);
		}
	}
}
