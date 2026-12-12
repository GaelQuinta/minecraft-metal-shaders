// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import com.mojang.serialization.Codec;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import net.minecraft.ChatFormatting;
import net.minecraft.client.Minecraft;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.Options;
import net.minecraft.client.gui.components.AbstractWidget;
import net.minecraft.client.gui.components.Button;
import net.minecraft.client.gui.components.OptionsList;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.Component;

/**
 * The Path-traced lighting page and its Advanced sub-page, laid out as the settings screen lays out every page (headers,
 * options two to a row, an odd one on the left, full-width rows for the main switch and for buttons to a page), with three
 * rows of its own on top: the preset (its tooltip says what each preset gives), Hold frame rate and Back to preset. Each
 * option a preset sets says in its tooltip what the current preset gives it, and whether it was changed by hand. ShadeSettingsScreen.addOptions calls addTo for every page
 * while path tracing exists; it takes only these two.
 */
final class ShadeGiPage {
	/** Rows of the main page that are not plain options (ShadeGiOptions.TOP, MAIN_END). */
	enum Row {
		PRESET, BACK_TO_PRESET, ADVANCED
	}

	/** The English section headers of the page laid out last, lower case, by entry index (a test aid scrolls to them). */
	static final Map<String, Integer> SECTIONS = new LinkedHashMap<>();

	private ShadeGiPage() {
	}

	private static String t(String es, String en) {
		return ShadeLang.t(es, en);
	}

	/** Lays out page if it is one of path tracing's (true), else leaves it to the screen (false). */
	static boolean addTo(ShadeSettingsScreen screen, ShadeOptions.Page page, OptionsList list) {
		if (page != ShadeGiOptions.PAGE && page != ShadeGiOptions.ADVANCED) return false;
		SECTIONS.clear();
		Options options = Minecraft.getInstance().options;
		List<Object> row = new ArrayList<>(); // OptionInstance or AbstractWidget, two to a row
		for (Object item : page == ShadeGiOptions.PAGE ? ShadeGiOptions.main() : page.items()) {
			if (item instanceof String[] h) {
				flush(list, row, options);
				SECTIONS.put(h[1].toLowerCase(java.util.Locale.ROOT), list.children().size());
				list.addHeader(Component.literal(t(h[0], h[1])).withStyle(ChatFormatting.UNDERLINE, ChatFormatting.BOLD));
			} else if (item == ShadeGiOptions.PATH_TRACING) {
				flush(list, row, options);
				String why = ShadePathGi.unavailable();
				if (why == null) {
					list.addBig(mainSwitch(screen, ShadeGiOptions.PATH_TRACING));
					if (ShadeGiOptions.PATH_TRACING.pos() != 0 && !GiWarmUp.tracedRecently()) list.addBig(new StatusRow(screen, list));
				} else list.addBig(unavailable(ShadeGiOptions.PATH_TRACING, why));
			} else if (item == Row.PRESET) {
				flush(list, row, options);
				list.addBig(new PresetRow(screen));
			} else if (item == Row.ADVANCED) {
				flush(list, row, options);
				ShadeOptions.Page advanced = ShadeGiOptions.ADVANCED;
				list.addBig(Button.builder(Component.literal(advanced.title() + "..."),
						b -> Minecraft.getInstance().gui.setScreen(new ShadeSettingsScreen(screen, advanced)))
					.tooltip(Tooltip.create(Component.literal(t(advanced.tipEs(), advanced.tipEn())))).build());
			} else if (item == Row.BACK_TO_PRESET) {
				row.add(new BackToPreset(screen));
			} else if (item instanceof ShadeOption o) {
				if (ShadeGiOptions.shown(o)) row.add(instance(o)); // (the bounce light's resolution only with the developer switch or set)
			} else if (item instanceof ShadeGiOptions.Merged m) {
				row.add(instance(m.option(), m.knob(), m.get().getAsInt(), m.set()));
			}
			if (row.size() == 2) flush(list, row, options);
		}
		flush(list, row, options);
		return true;
	}

	/**
	 * The main switch greyed out (as Back to preset is when there is nothing to undo), its value replaced by why path tracing
	 * cannot run here (ShadePathGi.unavailable); the tooltip stays the option's, which lists what it needs.
	 */
	private static AbstractWidget unavailable(ShadeOption o, String why) {
		Button b = Button.builder(Options.genericValueLabel(Component.literal(o.caption().replace("%", "")), Component.literal(why)), x -> {
		}).tooltip(Tooltip.create(Component.literal(o.tooltip()))).build();
		b.active = false;
		return b;
	}

	/**
	 * The main switch as ShadeSettingsScreen.instance builds it, but the page is built again when it is turned on or off, so the
	 * status row below it comes and goes with it.
	 */
	private static OptionInstance<Integer> mainSwitch(ShadeSettingsScreen screen, ShadeOption o) {
		String tip = o.tooltip();
		return new OptionInstance<>(o.caption().replace("%", ""), tip == null ? OptionInstance.noTooltip() : OptionInstance.cachedConstantTooltip(Component.literal(tip)),
			(c, v) -> Component.literal(o.valueText(v)), new OptionInstance.Enum<>(List.of(0, 1), Codec.INT), o.pos(), v -> {
				o.set(v);
				screen.reopen();
			});
	}

	/** The status row's text, read when drawn: "Status: preparing the scene" (GiWarmUp.phase). */
	static Component statusLabel() {
		return Options.genericValueLabel(Component.literal(t("Estado", "Status")), Component.literal(GiWarmUp.phase()));
	}

	/**
	 * Greyed out under the main switch while it is on and traced light is not on screen yet: what path tracing is preparing,
	 * live. Once a frame is traced the page is built again without it, at the same scroll position.
	 */
	private static final class StatusRow extends Button.Plain {
		private final ShadeSettingsScreen screen;
		private final OptionsList list;
		private boolean gone;

		StatusRow(ShadeSettingsScreen screen, OptionsList list) {
			super(0, 0, BIG_WIDTH, DEFAULT_HEIGHT, statusLabel(), b -> {
			}, DEFAULT_NARRATION);
			this.screen = screen;
			this.list = list;
			this.active = false;
		}

		@Override
		public Component getMessage() {
			if (!gone && GiWarmUp.tracedRecently()) {
				gone = true;
				Minecraft mc = Minecraft.getInstance();
				mc.schedule(() -> { // (not while the page is being drawn)
					if (mc.gui.screen() != screen) return;
					double scroll = list.scrollAmount();
					screen.reopen();
					if (mc.gui.screen() instanceof ShadeSettingsScreen next) {
						for (var child : next.children()) if (child instanceof OptionsList l) l.setScrollAmount(Math.max(0, scroll - ROW));
					}
				});
			}
			return statusLabel();
		}
	}

	/** The options list's row height (OptionsList: 25), the scroll the status row took. */
	private static final int ROW = 25;

	private static void flush(OptionsList list, List<Object> row, Options options) {
		if (row.isEmpty()) return;
		if (row.stream().allMatch(o -> o instanceof OptionInstance)) {
			list.addSmall(row.toArray(OptionInstance[]::new));
		} else {
			List<AbstractWidget> widgets = new ArrayList<>();
			for (Object o : row) widgets.add(o instanceof OptionInstance<?> i ? i.createButton(options) : (AbstractWidget) o);
			list.addSmall(widgets);
		}
		row.clear();
	}

	/** The knob a quality level sets with this option's property, or -1. */
	private static int knob(ShadeOption o) {
		for (int k = 0; k < GiBudget.KNOBS.length; k++) if (GiBudget.KNOBS[k].equals(o.key)) return k;
		return -1;
	}

	/** The author's preset name of a level (ShadeOptions.PRESET: Performance .. Ultra). */
	private static String levelName(int level) {
		return ShadeOptions.PRESET.valueText(level - GiBudget.PERFORMANCE);
	}

	/**
	 * ShadeSettingsScreen.instance's widget, with a last tooltip line read for the value shown: what the current preset gives
	 * a setting it sets, and whether it was changed by hand or lowered by Hold frame rate; for a switch no preset sets, that.
	 */
	static OptionInstance<Integer> instance(ShadeOption o) {
		if (o == ShadeGiOptions.PATH_TRACING || o == ShadeGiOptions.BUDGET || o == ShadeGiOptions.BUDGET_FPS) return ShadeSettingsScreen.instance(o);
		int knob = knob(o);
		if (knob < 0 && o.kind == ShadeOption.Kind.SLIDER) return ShadeSettingsScreen.instance(o);
		return instance(o, knob, o.pos(), o::set);
	}

	/** The widget of option o's texts showing position value and calling set on a change (a merged row: ShadeGiOptions.Merged). */
	private static OptionInstance<Integer> instance(ShadeOption o, int knob, int value, java.util.function.IntConsumer set) {
		String cap = o.caption().replace("%", "");
		String tip = o.tooltip();
		OptionInstance.TooltipSupplier<Integer> tooltip = v -> {
			String line = presetLine(o, knob, v);
			return Tooltip.create(Component.literal(tip == null ? line : line.isEmpty() ? tip : tip + "\n" + line));
		};
		if (o.kind == ShadeOption.Kind.SLIDER) {
			return new OptionInstance<>(cap, tooltip, (c, v) -> Options.genericValueLabel(c, Component.literal(o.valueText(v))),
				new OptionInstance.IntRange(o.min, o.max), value, set::accept);
		}
		List<Integer> values = new ArrayList<>();
		for (int i = o.min; i <= o.max; i++) values.add(i);
		return new OptionInstance<>(cap, tooltip, (c, v) -> Component.literal(o.valueText(v)), new OptionInstance.Enum<>(values, Codec.INT), value, set::accept);
	}

	private static String presetLine(ShadeOption o, int knob, int v) {
		if (knob < 0) return ""; // (no preset sets it: nothing to add)
		int level = ShadeGiQuality.level();
		if (level == GiBudget.OFF) return t("Lo elige el preset (ahora Ninguno).", "The preset sets it (now None).");
		int given = o.defaultPos(); // (the level's value)
		String line = String.format(java.util.Locale.ROOT, t("Preset %s: ", "%s preset: "), levelName(level)) + o.valueText(given) + ".";
		if (v != given) line += ShadeGiQuality.written(knob) ? t(" Bajado por Mantener FPS.", " Lowered by Hold frame rate.")
			: t(" Cambiado a mano.", " Changed by hand.");
		return line;
	}

	/** The preset row's text, read when drawn: a setting changed further down shows Custom at once. */
	static Component presetLabel() {
		int level = ShadeGiQuality.level();
		String name;
		if (level == GiBudget.OFF) name = ShadeGiOptions.LEVEL.valueText(5); // None
		else if (ShadeGiQuality.custom()) name = t("Personalizado", "Custom") + " (" + levelName(level) + ")";
		else if (ShadeGiOptions.LEVEL.pos() == 0) name = ShadeGiOptions.LEVEL.valueText(0) + " (" + levelName(level) + ")";
		else name = levelName(level);
		// (the game's own "caption: value" pattern, as the other rows: a full-width colon in Chinese)
		return Options.genericValueLabel(Component.literal(ShadeGiOptions.LEVEL.caption()), Component.literal(name));
	}

	/**
	 * What each preset gives, for the preset row's tooltip: each adds to the one before (GiBudget.LEVELS), in a player's
	 * words. The one in effect is white, the others grey.
	 */
	private static Component presetTooltip() {
		String[] lines = {
			t("Rendimiento: rayos a un tercio de la resolución, un rebote, sin reflejos.",
				"Performance: rays at a third of the screen's resolution, one bounce, no reflections."),
			t("Balanceado: añade un segundo rebote, reflejos del agua y del vidrio con tu reflejo, brillos y la forma real de los bloques.",
				"Balanced: adds a second bounce, water and glass reflections with you in them, highlights and real block shapes."),
			t("Calidad: añade todos los reflejos con todo su detalle, mobs y objetos, luz más suave y rayos a media resolución.",
				"Quality: adds every reflection at full detail, mobs and items, smoother light and rays at half resolution."),
			t("Ultra: añade un tercer rebote, una escena de 96 bloques y luz rebotada en el terreno lejano.",
				"Ultra: adds a third bounce, a 96-block scene and bounced light on distant terrain.")};
		int level = ShadeGiQuality.level();
		var tip = Component.literal(ShadeGiOptions.LEVEL.tooltip());
		for (int l = GiBudget.PERFORMANCE; l <= GiBudget.ULTRA; l++)
			tip.append(Component.literal("\n" + lines[l - GiBudget.PERFORMANCE]).withStyle(l == level ? ChatFormatting.WHITE : ChatFormatting.GRAY));
		return tip;
	}

	/**
	 * The preset row's click: the next of Same as shaders, Performance .. Ultra, None, and every setting the new preset sets
	 * goes to its value, also those changed by hand before (a preset chosen is that preset; Custom shows only after a later
	 * change). None sets nothing, so there the settings stay as they are.
	 */
	static void nextPreset() {
		if (!ShadeGiQuality.on()) { // (levels switched off by mcopt.shade.ptgi.test.presets=false: a click turns them on)
			System.clearProperty(ShadeGiQuality.KEY);
			ShadeSettings.changed(ShadeGiQuality.KEY, null);
		} else {
			ShadeOption l = ShadeGiOptions.LEVEL;
			l.set(l.pos() == l.max ? l.min : l.pos() + 1);
		}
		if (ShadeGiQuality.level() != GiBudget.OFF) ShadeGiQuality.backToPreset();
		else ShadeGiQuality.refresh();
	}

	/** Cycles the presets (nextPreset). */
	private static final class PresetRow extends Button.Plain {
		PresetRow(ShadeSettingsScreen screen) {
			super(0, 0, BIG_WIDTH, DEFAULT_HEIGHT, presetLabel(), b -> {
				nextPreset();
				screen.reopen(); // the rows below show the values they were built with
			}, DEFAULT_NARRATION);
			setTooltip(Tooltip.create(presetTooltip()));
		}

		@Override
		public Component getMessage() {
			return presetLabel();
		}
	}

	/** Every setting changed by hand back to the preset's value; greyed out while nothing differs. */
	private static final class BackToPreset extends Button.Plain {
		BackToPreset(ShadeSettingsScreen screen) {
			super(0, 0, DEFAULT_WIDTH, DEFAULT_HEIGHT, Component.literal(t("Volver al preset", "Back to preset")), b -> {
				ShadeGiQuality.backToPreset();
				screen.reopen();
			}, DEFAULT_NARRATION);
			setTooltip(Tooltip.create(Component.literal(t("Los ajustes que cambiaste a mano y que elige el preset vuelven al valor del preset.",
				"Settings the preset sets that you changed by hand go back to the preset's value."))));
		}

		/** Read when drawn (the sprite and the click follow the field): greyed out at once when nothing differs any more. */
		@Override
		public Component getMessage() {
			this.active = ShadeGiQuality.custom();
			return super.getMessage();
		}
	}
}
