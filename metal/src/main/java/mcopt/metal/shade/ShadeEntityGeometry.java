// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import static java.lang.foreign.ValueLayout.JAVA_FLOAT;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.invoke.MethodHandle;
import mcopt.metal.MetalBridge;
import mcopt.metal.MetalDrawTap;
import mcopt.metal.shade.shadow.EntityCasters;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.item.ItemEntity;

/** Snapshots this frame's actual posed model draws before opaque GI is resolved. */
public final class ShadeEntityGeometry {
	static final String KEY = "mcopt.shade.ptgi.entityGeometry";
	private static final boolean STATS = Boolean.getBoolean(KEY + ".stats");
	private static long recording, nextLog;
	private static boolean enabled, nativeOn;
	private static double radius;
	private static int dropped;

	private static final class Native {
		private static MethodHandle function(String name, FunctionDescriptor desc) {
			return Linker.nativeLinker().downcallHandle(MetalBridge.library().find(name).orElseThrow(), desc);
		}
		static final MethodHandle BEGIN = function("mc_gipixel_actor_begin", FunctionDescriptor.of(JAVA_INT, JAVA_LONG, JAVA_INT));
		static final MethodHandle RECORD = function("mc_gipixel_actor_record", FunctionDescriptor.of(JAVA_INT,
			JAVA_LONG, JAVA_LONG, JAVA_LONG, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_INT, JAVA_LONG, JAVA_FLOAT));
		static final MethodHandle COST = function("mc_gipixel_actor_cost", FunctionDescriptor.of(JAVA_LONG, JAVA_LONG));
		static final MethodHandle STATS = function("mc_gipixel_actor_stats", FunctionDescriptor.of(JAVA_LONG, JAVA_LONG));
	}

	private static final MetalDrawTap.EntityListener TAP = (pipeline, vertices, offset, quads, stride, uv, color, texture) -> {
		float cutoff = EntityCasters.tracedCutoff(pipeline);
		if (recording == 0 || cutoff < 0) return;
		try {
			if ((int)Native.RECORD.invokeExact(recording, vertices, offset, quads, stride, uv, color, texture, cutoff) == 0)
				dropped++;
		} catch (Throwable e) {
			throw new IllegalStateException("Could not retain entity triangles for GI", e);
		}
	};

	private ShadeEntityGeometry() {}

	static void begin(long pixels) throws Throwable {
		// The native actor frame also carries the player's own model under mcopt.shade.ptgi.test.playerInLight
		// (ShadePlayerGeometry); the draw tap, and the off-screen redirect, stay with "Trace entity models".
		boolean models = Live.b(KEY, false), next = models || Live.b(ShadePlayerGeometry.IN_LIGHT, false);
		recording = 0;
		MetalDrawTap.entityListener = null;
		if (!next && !nativeOn) return;
		nativeOn = next;
		enabled = models;
		dropped = 0;
		if ((int)Native.BEGIN.invokeExact(pixels, next ? (STATS ? 3 : 1) : 0) != 0) {
			recording = pixels;
			radius = Math.min(32, ShadeChunkGi.size() * .5 - 1);
			if (models) MetalDrawTap.entityListener = TAP;
		}
	}

	static void end() {
		if (recording != 0 && STATS && System.nanoTime() > nextLog) {
			try {
				long counts = (long)Native.STATS.invokeExact(recording);
				long cost = (long)Native.COST.invokeExact(recording);
				System.out.println("[mcopt] GI posed entity geometry: " + (counts >>> 32) + " draws, "
					+ (counts & 0xffffffffL) + " quads, " + dropped + " over budget or incompatible, " + (cost >>> 32)
					+ " allocated bytes including build scratch, " + (cost & 0xffffffffL) + " CPU microseconds");
				nextLog = System.nanoTime() + 1_000_000_000L;
			} catch (Throwable e) {
				throw new IllegalStateException("Could not read entity GI counts", e);
			}
		}
		recording = 0;
		MetalDrawTap.entityListener = null;
	}

	static void close() {
		recording = 0;
		enabled = nativeOn = false;
		radius = 0;
		MetalDrawTap.entityListener = null;
	}

	/** Only bypass the view frustum. The engine still chooses visibility, draw distance and the actual model. */
	public static boolean includeOffscreen(Entity entity, double x, double y, double z) {
		if (!enabled || (!(entity instanceof LivingEntity) && !(entity instanceof ItemEntity))) return false;
		return entity.distanceToSqr(x, y, z) <= radius * radius;
	}
}
