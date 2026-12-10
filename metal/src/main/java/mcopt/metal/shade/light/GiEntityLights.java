// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade.light;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedQueue;
import mcopt.metal.shade.Live;
import mcopt.metal.shade.Shade;
import mcopt.metal.shade.ShadeExperimental;
import mcopt.metal.shade.ShadePathGi;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LightningBolt;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.animal.squid.GlowSquid;
import net.minecraft.world.entity.boss.enderdragon.EndCrystal;
import net.minecraft.world.entity.decoration.ItemFrame;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.item.PrimedTnt;
import net.minecraft.world.entity.monster.Blaze;
import net.minecraft.world.entity.monster.cubemob.MagmaCube;
import net.minecraft.world.entity.projectile.FireworkRocketEntity;
import net.minecraft.world.entity.projectile.arrow.SpectralArrow;
import net.minecraft.world.entity.projectile.hurtingprojectile.DragonFireball;
import net.minecraft.world.entity.projectile.hurtingprojectile.LargeFireball;
import net.minecraft.world.entity.projectile.hurtingprojectile.SmallFireball;
import net.minecraft.world.entity.vehicle.minecart.AbstractMinecart;
import net.minecraft.world.item.component.FireworkExplosion;
import net.minecraft.world.phys.Vec3;

/**
 * Entity and effect lights for path-traced GI, a test switch (mcopt.shade.ptgi.test.entityLights, off by default;
 * docs/dev/PTGI_ISOLATION.md). Without it DynLights gathers the same entities as always.
 *
 * <p>With it, DynLights takes every non-player entity light from {@link #TABLE}, adds the brief events the game has no
 * entity for (explosions, firework bursts, from PathGiExplosionMixin and PathGiFireworksMixin), and tags the lights whose
 * timing matters in the moving-light ring: up to {@link DynLights#GI_SEPARATE} mobile lights and events a frame keep their direct
 * light out of the compute filter's history, as the camera's own light already does (ptgi_emitters.metal, function
 * constant 47). A moving light then lights the scene on the frame it is there and leaves no glow where it was, and a
 * flash comes and goes on its own frames without restarting anybody's history. Events light first surfaces only.
 *
 * <p>Levels are block light levels (the reach in blocks, as DynLights shades them), tints are relative to the block-light
 * colour as in DynLightTable, so a level-15 source of tint 1 matches a placed torch. Where the game has a number it is
 * used: an entity on fire gives the fire block's 15, dropped, framed and held items their block's emission. The game gives
 * blazes, magma cubes, glow squid, projectiles, lightning and explosions no light at all; their numbers are DynLights'
 * (chosen to look right beside placed lights), and those of the events are new. Render thread, except {@link #explosion}
 * and {@link #fireworks}, which only queue.
 */
public final class GiEntityLights {
	public static final String KEY = "mcopt.shade.ptgi.test.entityLights";
	/** Events alive at once (a TNT chain): the oldest goes first. */
	private static final int EVENTS = 16;
	/** Timing (DynLights.GI_*): steady as today (history, reactivity); mobile: its direct light bypasses the filter's
	 * history; event: that too, first surfaces only, no fade, its own lifetime. */
	static final int STEADY = DynLights.GI_STEADY, MOBILE = DynLights.GI_MOBILE, EVENT = DynLights.GI_EVENT;

	/**
	 * One kind of source. level: block light level (reach in blocks; -1: the item's or block's own emission); tint: rgb
	 * relative to the block-light colour (null: the item's); intensity: multiplies the tint; core: radius (blocks) inside
	 * which the light is flat; fire: flickers; timing: above; seconds: an event's lifetime (0: as long as its entity), its
	 * strength falling as (1 - age / seconds)^fall.
	 */
	record Source(String name, float level, float[] tint, float intensity, float core, boolean fire, int timing, float seconds, float fall) {
	}

	// a colour not in DynLightTable: warm white (about 4000 K), as linear rgb; its tint is this over the block-light colour
	private static final float[] WARM_WHITE = {1.69f, 1.35f, 1.01f};
	static final float[] EXPLOSION_TINT = overBlockLight(WARM_WHITE[0], WARM_WHITE[1], WARM_WHITE[2]);

	static final Source
		BURNING = new Source("entity on fire", 15, DynLightTable.FIRE, 1.15f, .75f, true, MOBILE, 0, 0), // fire block: 15
		BURNING_SMALL = new Source("small entity on fire", 12, DynLightTable.FIRE, 1.15f, .75f, true, MOBILE, 0, 0), // under .6 block
		BLAZE = new Source("blaze", 12, DynLightTable.BLAZE, 1f, .75f, true, MOBILE, 0, 0),
		MAGMA_CUBE = new Source("magma cube", 6, DynLightTable.MAGMA, .9f, .75f, false, MOBILE, 0, 0), // + 2 a size, at most 13
		GLOW_SQUID = new Source("glow squid", 7, DynLightTable.SQUID, .7f, .75f, false, MOBILE, 0, 0), // none while dark after a hit
		DROPPED_ITEM = new Source("dropped light item", -1, null, 1f, .75f, false, STEADY, 0, 0), // the item's block emission (DynLightTable)
		FRAMED_ITEM = new Source("light item in an item frame", -1, null, 1f, .75f, false, STEADY, 0, 0), // .85 of its level; glow frames give none
		HELD_ITEM = new Source("light item held by a mob or player", -1, null, 1f, .75f, false, MOBILE, 0, 0), // DynLights.heldBy
		SPECTRAL_ARROW = new Source("spectral arrow", 8, DynLightTable.SPECTRAL, .8f, .75f, false, MOBILE, 0, 0),
		DRAGON_FIREBALL = new Source("dragon fireball", 12, DynLightTable.DRAGON, 1f, .75f, true, MOBILE, 0, 0),
		LARGE_FIREBALL = new Source("ghast fireball", 14, DynLightTable.FIRE, 1.1f, .75f, true, MOBILE, 0, 0),
		SMALL_FIREBALL = new Source("blaze fireball", 11, DynLightTable.FIRE, 1f, .75f, true, MOBILE, 0, 0),
		PRIMED_TNT = new Source("lit TNT", 11, DynLightTable.FLASH, 1f, .75f, false, MOBILE, 0, 0), // .35 between the game's white flashes
		ROCKET = new Source("firework rocket in flight", 13, DynLightTable.ROCKET, 1.1f, .75f, true, MOBILE, 0, 0),
		END_CRYSTAL = new Source("end crystal", 10, DynLightTable.CRYSTAL, .9f, .75f, false, STEADY, 0, 0),
		MINECART = new Source("minecart carrying a light block", -1, DynLightTable.FIRE, 1f, .75f, true, MOBILE, 0, 0), // its block's emission
		LIGHTNING = new Source("lightning", 24, DynLightTable.LIGHTNING, 3f, 1.5f, false, EVENT, 0, 0), // while the bolt exists
		EXPLOSION = new Source("explosion", 8, EXPLOSION_TINT, 3f, 1.5f, false, EVENT, .4f, 2), // + 2 a block of radius, at most 24
		FIREWORK = new Source("firework burst", 15, DynLightTable.ROCKET, 2f, 1.5f, false, EVENT, 1.2f, 2); // the burst's colours

	/** Every source, in order of value: steady and mobile sources first, then the brief events. */
	static final List<Source> TABLE = List.of(BURNING, BURNING_SMALL, BLAZE, MAGMA_CUBE, GLOW_SQUID, DROPPED_ITEM, FRAMED_ITEM, HELD_ITEM,
		SPECTRAL_ARROW, DRAGON_FIREBALL, LARGE_FIREBALL, SMALL_FIREBALL, PRIMED_TNT, ROCKET, END_CRYSTAL, MINECART, LIGHTNING, EXPLOSION, FIREWORK);

	/** A queued or live event: where, its source, level and tint (a firework's own colours), and when it began. */
	private record Event(long key, Source source, double x, double y, double z, float level, float[] tint, long start) {
	}

	private static final ConcurrentLinkedQueue<Event> QUEUED = new ConcurrentLinkedQueue<>();
	private static final ArrayList<Event> LIVE = new ArrayList<>();
	private static long nextKey;

	private GiEntityLights() {
	}

	/** The switch, read live: only while moving lights are traced (DynLights asks once a frame). */
	static boolean on() {
		return ShadeExperimental.PTGI && ShadePathGi.traceMovingLights() && Live.b(KEY, false);
	}

	/** An explosion the server reported (PathGiExplosionMixin, at the end of ClientPacketListener.handleExplosion). */
	public static void explosion(Vec3 center, float radius) {
		if (!on()) return;
		float level = Math.min(EXPLOSION.level + 2f * radius, 24f);
		QUEUED.add(new Event(0, EXPLOSION, center.x, center.y, center.z, level, EXPLOSION.tint, System.nanoTime()));
	}

	/** A firework burst (PathGiFireworksMixin, ClientLevel.createFireworks): lit in the mean of its star colours. */
	public static void fireworks(double x, double y, double z, List<FireworkExplosion> explosions) {
		if (!on() || explosions == null || explosions.isEmpty()) return;
		float r = 0, g = 0, b = 0;
		int n = 0;
		for (FireworkExplosion e : explosions) {
			for (int i = 0; i < e.colors().size(); i++) {
				int c = e.colors().getInt(i);
				r += srgb(c >> 16);
				g += srgb(c >> 8);
				b += srgb(c);
				n++;
			}
		}
		float[] tint = FIREWORK.tint;
		float peak = Math.max(r, Math.max(g, b));
		if (n > 0 && peak > 0) {
			// as bright in its strongest channel as the warm white above, divided by the block-light colour
			float k = WARM_WHITE[0] / peak;
			tint = overBlockLight(r * k, g * k, b * k);
		}
		QUEUED.add(new Event(0, FIREWORK, x, y, z, FIREWORK.level, tint, System.nanoTime()));
	}

	/** An rgb colour as a tint: over the block-light colour (ShadeFrame.blockLight), which the shaders multiply it by again. */
	private static float[] overBlockLight(float r, float g, float b) {
		float[] torch = Shade.frame().blockLight;
		return new float[] {r / torch[0], g / torch[1], b / torch[2]};
	}

	private static float srgb(int channel) {
		return (float) Math.pow((channel & 255) / 255.0, 2.2);
	}

	/** One entity's body and fire lights from the table (DynLights.gather, instead of its own chain; hands are done there). */
	static void entity(Entity e, Vec3 p, float partial) {
		if (e instanceof ItemEntity item) {
			DynLightTable.Def d = DynLightTable.of(item.getItem());
			if (d.level() > 0) DynLights.giSource(e, DynLights.KIND_BODY, p.x, p.y + 0.3, p.z, DROPPED_ITEM, d.level(), d.r(), d.g(), d.b(), d.fire(), 1f);
		} else if (e instanceof ItemFrame frame) {
			DynLightTable.Def d = DynLightTable.of(frame.getItem());
			if (d.level() > 0) DynLights.giSource(e, DynLights.KIND_BODY, p.x, p.y, p.z, FRAMED_ITEM, d.level() * .85f, d.r(), d.g(), d.b(), d.fire(), 1f);
		} else if (e instanceof LivingEntity) {
			DynLights.giTiming(e, DynLights.KIND_MAIN, HELD_ITEM.timing());
			DynLights.giTiming(e, DynLights.KIND_OFF, HELD_ITEM.timing());
			if (e instanceof Blaze) {
				body(e, p.x, p.y + e.getBbHeight() * 0.55, p.z, BLAZE, BLAZE.level, 1f);
			} else if (e instanceof MagmaCube cube) {
				body(e, p.x, p.y + e.getBbHeight() * 0.5, p.z, MAGMA_CUBE, Math.min(MAGMA_CUBE.level + 2 * cube.getSize(), 13), 1f);
			} else if (e instanceof GlowSquid squid && squid.getDarkTicksRemaining() <= 0) {
				body(e, p.x, p.y + e.getBbHeight() * 0.5, p.z, GLOW_SQUID, GLOW_SQUID.level, 1f);
			}
		} else if (e instanceof SpectralArrow) {
			body(e, p.x, p.y, p.z, SPECTRAL_ARROW, SPECTRAL_ARROW.level, 1f);
		} else if (e instanceof DragonFireball) {
			body(e, p.x, p.y, p.z, DRAGON_FIREBALL, DRAGON_FIREBALL.level, 1f);
		} else if (e instanceof LargeFireball) {
			body(e, p.x, p.y, p.z, LARGE_FIREBALL, LARGE_FIREBALL.level, 1f);
		} else if (e instanceof SmallFireball) {
			body(e, p.x, p.y, p.z, SMALL_FIREBALL, SMALL_FIREBALL.level, 1f);
		} else if (e instanceof PrimedTnt tnt) {
			// vanilla flashes the block white every 10 ticks, faster near the end: the light pulses with it
			float fuse = tnt.getFuse() - partial + 1f;
			body(e, p.x, p.y + 0.5, p.z, PRIMED_TNT, PRIMED_TNT.level, fuse / 5f % 2f < 1f ? 1f : 0.35f);
		} else if (e instanceof FireworkRocketEntity) {
			body(e, p.x, p.y, p.z, ROCKET, ROCKET.level, 1f);
		} else if (e instanceof LightningBolt) {
			body(e, p.x, p.y + 4, p.z, LIGHTNING, LIGHTNING.level, 1f);
		} else if (e instanceof EndCrystal) {
			body(e, p.x, p.y + 1, p.z, END_CRYSTAL, END_CRYSTAL.level, 1f);
		} else if (e instanceof AbstractMinecart cart) {
			int emission = cart.getDisplayBlockState().getLightEmission();
			if (emission > 0) body(e, p.x, p.y + 0.5, p.z, MINECART, emission, 1f);
		}
		// anything burning (mobs, players, arrows on fire, minecarts in lava...): fire light at its centre
		if (e.displayFireAnimation() && !(e instanceof Blaze)) burning(e, partial);
	}

	/** The local player's own fire in first person (DynLights.gather). */
	static void burning(Entity e, float partial) {
		Vec3 p = e.getPosition(partial);
		Source s = Math.max(e.getBbWidth(), e.getBbHeight()) < 0.6f ? BURNING_SMALL : BURNING;
		DynLights.giSource(e, DynLights.KIND_FIRE, p.x, p.y + e.getBbHeight() * 0.5, p.z, s, s.level, s.tint[0], s.tint[1], s.tint[2], s.fire, 1f);
	}

	private static void body(Entity e, double x, double y, double z, Source s, float level, float scale) {
		DynLights.giSource(e, DynLights.KIND_BODY, x, y, z, s, level, s.tint[0], s.tint[1], s.tint[2], s.fire, scale);
	}

	/** This frame's explosions and firework bursts (DynLights.gather, after the entities). */
	static void events(double camX, double camY, double camZ, double range) {
		long now = System.nanoTime();
		for (Event e; (e = QUEUED.poll()) != null;) {
			LIVE.add(new Event(Long.MIN_VALUE + (nextKey++ & 0xFFFFFFFFL), e.source, e.x, e.y, e.z, e.level, e.tint, e.start));
			if (LIVE.size() > EVENTS) LIVE.remove(0);
		}
		for (int i = LIVE.size() - 1; i >= 0; i--) {
			Event e = LIVE.get(i);
			float age = (now - e.start) / 1e9f;
			if (age >= e.source.seconds) {
				LIVE.remove(i);
				continue;
			}
			double dx = e.x - camX, dz = e.z - camZ;
			if (dx * dx + dz * dz > range * range || Math.abs(e.y - camY) > 40) continue;
			float strength = (float) Math.pow(1f - age / e.source.seconds, e.source.fall);
			DynLights.giEvent(e.key, e.x, e.y, e.z, e.source, e.level, e.tint, strength);
		}
	}
}
