// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import static mcopt.metal.shade.ShadeGiOptions.*;

import net.minecraft.client.gui.components.OptionsList;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.Component;

/**
 * "Path tracing quality": one row at the top of the GI page that sets its cost options together. It stores nothing of its
 * own: the preset shown is whichever one the options match, and any other combination is Custom. Medium is the options'
 * defaults. Strength and the lighting view are left alone: they are a look and a diagnostic, not a cost.
 */
final class ShadeGiPreset {
	static final int LOW = 0, MEDIUM = 1, HIGH = 2, ULTRA = 3, CUSTOM = 4;
	static final ShadeOption[] OPTIONS = {RANGE, DISTANT, SCALE, BOUNCES, DEEP_BOUNCES, PIXEL_SAMPLES, DENOISE, DENOISER, BLOCK_LIGHTS,
		EMITTER_PATHS, SECONDARY_PATHS, CONDUCTORS, MIRROR_POINTS, REFLECTIONS, PLANTS, ENTITIES, MOVING_LIGHTS};
	/**
	 * Positions by preset, in OPTIONS order. Range 0/1/2 = 32/64/96 blocks; scale 0 auto, 1 25%, 4 50%; rays per pixel are
	 * positions of quarter rays (4 = 1 ray); denoiser 0 automatic (MetalFX), 1 Metal compute. Medium is filled from the defaults.
	 */
	private static final int[][] POSITIONS = {
		// range distant scale bounces deep rays denoise denoiser lights emitter secondary metals mirrorLights reflections plants models moving
		{1, 0, 1, 1, 0, 4, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0},
		new int[OPTIONS.length],
		{1, 1, 4, 3, 0, 8, 1, 0, 1, 1, 1, 1, 0, 1, 0, 1, 1},
		{2, 1, 4, 4, 1, 16, 1, 0, 1, 2, 1, 1, 1, 1, 1, 1, 1}};

	static {
		for (int i = 0; i < OPTIONS.length; i++) POSITIONS[MEDIUM][i] = OPTIONS[i].defaultPos();
	}

	private ShadeGiPreset() {
	}

	/** The preset the options match now, or CUSTOM. */
	static int current() {
		preset:
		for (int p = 0; p < POSITIONS.length; p++) {
			for (int i = 0; i < OPTIONS.length; i++) if (OPTIONS[i].pos() != POSITIONS[p][i]) continue preset;
			return p;
		}
		return CUSTOM;
	}

	static void apply(int preset) {
		for (int i = 0; i < OPTIONS.length; i++) OPTIONS[i].set(POSITIONS[preset][i]);
	}

	private static Component label() {
		int p = current();
		return Component.literal(ShadeLang.t("Calidad del trazado: ", "Path tracing quality: ") + name(p));
	}

	/** The GI page's first row (ShadeSettingsScreen.addOptions). A click moves to the next preset and rebuilds the page. */
	static void addTo(ShadeSettingsScreen screen, OptionsList list) {
		Row row = new Row(b -> {
			int p = current();
			apply(p == CUSTOM || p == ULTRA ? LOW : p + 1);
			screen.reopen(); // the rows below show the values they were built with
		});
		row.setTooltip(Tooltip.create(Component.literal(ShadeLang.t(
			"Ajusta juntas las opciones que más cuestan: Baja para más FPS en GPU pequeñas, Media como viene, Alta y Ultra para GPU más rápidas. Cambiar una opción la deja en Personalizada. La intensidad y la vista de iluminación no cambian.",
			"Sets the costly options together: Low for more FPS on smaller GPUs, Medium as shipped, High and Ultra for faster GPUs. Changing any option makes it Custom. Strength and the lighting view stay as they are."))));
		list.addBig(row);
	}

	/** A button whose label is read when drawn: an option changed further down the page shows Custom at once. */
	private static final class Row extends net.minecraft.client.gui.components.Button.Plain {
		Row(OnPress press) {
			super(0, 0, BIG_WIDTH, DEFAULT_HEIGHT, label(), press, DEFAULT_NARRATION);
		}

		@Override
		public Component getMessage() {
			return label();
		}
	}

	/** The preset's name (ShadeLang.t pairs, so that tools/lang/check.py sees them). */
	private static String name(int p) {
		return switch (p) {
			case 0 -> ShadeLang.t("Baja", "Low");
			case 1 -> ShadeLang.t("Media", "Medium");
			case 2 -> ShadeLang.t("Alta", "High");
			case 3 -> ShadeLang.t("Ultra", "Ultra");
			default -> ShadeLang.t("Personalizada", "Custom");
		};
	}
}
