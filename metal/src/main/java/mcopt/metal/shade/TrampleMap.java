package mcopt.metal.shade;

import java.nio.ByteBuffer;

import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.phys.Vec3;

/**
 * Where things walked, on a top-down grid around the camera: 96 x 96 cells of half a block, world anchored and wrapping. The
 * foliage shaders look up the four cells around a plant, so a long trail or a big herd costs them nothing extra. A cell keeps
 * the closest pass over it: which way it pushed, how hard, how high and when. Players outrank mobs and last longer.
 *
 * <p>In ShadeSway (each shader's copy of the struct): float4 trample at 720 (x style 0 off / 1 springy / 2 trampled, y recover
 * seconds, zw the camera in cells, wrapped), then 9216 x uint2 at 736 (age as float; x, z push and height as int8, amp as uint8).
 */
final class TrampleMap {
	static final int SIZE = 96, HEADER = 720, BYTES = 736 + SIZE * SIZE * 8;
	private static final double CELL = 0.5, PLAYER_LASTS = 1.4;

	private static final int[] CX = new int[SIZE * SIZE], CZ = new int[SIZE * SIZE], DIR = new int[SIZE * SIZE];
	private static final float[] AMP = new float[SIZE * SIZE], Y = new float[SIZE * SIZE];
	private static final double[] TIME = new double[SIZE * SIZE];
	private static final boolean[] PLAYER = new boolean[SIZE * SIZE];
	private static ClientLevel world;
	private static double clock;

	private TrampleMap() {}

	static float recoverSeconds() {
		return Live.f("mcopt.shade.foliage.recover", 10f, 2f, 60f);
	}

	/** Once a frame: every living thing on the ground near the camera presses the cells under it. */
	static void stamp(ClientLevel level, double camX, double camY, double camZ, float partial, double dt) {
		if (world != level) {
			java.util.Arrays.fill(AMP, 0f);
			world = level;
		}
		clock += dt;
		for (Entity e : level.entitiesForRendering()) {
			if (!(e instanceof LivingEntity) || e.isSpectator() || e.isRemoved() || !e.onGround()) continue;
			Vec3 p = e.getPosition(partial);
			if (Math.abs(p.x - camX) > 24 || Math.abs(p.z - camZ) > 24 || Math.abs(p.y - camY) > 24) continue;
			boolean player = e instanceof Player;
			double reach = (e.getBbWidth() * 0.5 + 0.7) * (player ? 1.15 : 1.0);
			int x0 = (int) Math.floor((p.x - reach) / CELL), x1 = (int) Math.floor((p.x + reach) / CELL);
			int z0 = (int) Math.floor((p.z - reach) / CELL), z1 = (int) Math.floor((p.z + reach) / CELL);
			for (int x = x0; x <= x1; x++) {
				for (int z = z0; z <= z1; z++) {
					double dx = (x + 0.5) * CELL - p.x, dz = (z + 0.5) * CELL - p.z, d = Math.sqrt(dx * dx + dz * dz);
					float f = (float) (1 - smooth((d - 0.15) / (reach - 0.15)));
					if (f <= 0.01f) continue;
					int i = Math.floorMod(z, SIZE) * SIZE + Math.floorMod(x, SIZE);
					boolean same = AMP[i] > 0 && CX[i] == x && CZ[i] == z && Math.abs(Y[i] - p.y) < 0.75;
					float held = same && clock - TIME[i] < recoverSeconds() * (PLAYER[i] ? PLAYER_LASTS : 1) ? AMP[i] : 0f;
					// a mob does not take over a player's footprint that is still clearly there
					if (held > 0.25f && PLAYER[i] && !player && clock - TIME[i] < recoverSeconds()) continue;
					if (f >= held * 0.98f || player && !PLAYER[i] && f > 0.25f) {
						double lean = smooth(d / 0.45) / Math.max(d, 1e-3) * 127;
						CX[i] = x;
						CZ[i] = z;
						AMP[i] = f;
						Y[i] = (float) p.y;
						PLAYER[i] = player;
						DIR[i] = ((int) Math.round(dx * lean) & 255) | (((int) Math.round(dz * lean) & 255) << 8);
						TIME[i] = clock;
					} else if (f > held * 0.5f) {
						TIME[i] = clock; // still close by: recovery starts once it has really left
					}
				}
			}
		}
	}

	/** The style's header and, if it remembers anything, the whole grid into one kind's ShadeSway. */
	static void write(String styleKey, ByteBuffer b, double camX, double camY, double camZ) {
		String style = Live.s(styleKey, "normal");
		int mode = "springy".equals(style) ? 1 : "trampled".equals(style) ? 2 : 0;
		float recover = recoverSeconds();
		double gx = camX / CELL, gz = camZ / CELL;
		b.putFloat(HEADER, mode).putFloat(HEADER + 4, recover)
			.putFloat(HEADER + 8, (float) (gx - Math.floor(gx / SIZE) * SIZE))
			.putFloat(HEADER + 12, (float) (gz - Math.floor(gz / SIZE) * SIZE));
		if (mode == 0) return;
		double life = mode == 1 ? 1.4 : recover;
		int camCellX = (int) Math.floor(gx), camCellZ = (int) Math.floor(gz);
		for (int i = 0; i < SIZE * SIZE; i++) {
			int at = 736 + i * 8;
			double age = clock - TIME[i];
			if (PLAYER[i] && mode == 2) age /= PLAYER_LASTS;
			if (AMP[i] <= 0 || age >= life || Math.abs(CX[i] - camCellX) >= SIZE / 2 || Math.abs(CZ[i] - camCellZ) >= SIZE / 2) {
				b.putInt(at, 0).putInt(at + 4, 0);
				continue;
			}
			int y = (int) Math.max(-127, Math.min(127, Math.round((Y[i] - camY) * 4)));
			b.putFloat(at, (float) age).putInt(at + 4, DIR[i] | ((y & 255) << 16) | (Math.round(AMP[i] * 255) << 24));
		}
	}

	private static double smooth(double x) {
		double c = Math.max(0, Math.min(1, x));
		return c * c * (3 - 2 * c);
	}
}
