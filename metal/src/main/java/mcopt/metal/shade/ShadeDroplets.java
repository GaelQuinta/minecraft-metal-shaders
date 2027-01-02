/*
 * Copyright 2026 mcopt-shade contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */
package mcopt.metal.shade;

import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.SplittableRandom;

/**
 * The drops on the lens, simulated on the CPU so they can run, collect each other and merge. Positions are in screen
 * heights: x in 0..aspect, y in 0..1, y down. No game classes: fx.metal draws what {@link #pack} writes.
 */
final class ShadeDroplets {
	static final int MAX_DROPS = 96, MAX_STREAKS = 16, MAX_BULGES = 32, GRID_X = 12, GRID_Y = 8;
	/** Bytes {@link #pack} writes: the streaks, their bulges, the drops, then one 96-bit drop mask (in a uint4) per grid cell. */
	static final int BYTES = 16 * (MAX_STREAKS + MAX_BULGES + MAX_DROPS + GRID_X * GRID_Y);
	/** A bulge turns into its own drop once the trail dries around it, fading over {@code BEADING} seconds. */
	private static final float BEADING = 0.35f;
	/** How far outside a drop fx.metal still blends it with its neighbours; keep in step with FX_REACH. */
	private static final float REACH = 0.045f;
	private static final float MAX_RADIUS = 0.06f, HEAVY = 0.034f, TRAIL_SPACING = 0.05f, BULGE_LENGTH = 0.022f;

	private static final class Drop {
		float x, baseX, y, r, seed, age, life, release, speed, shed, stretch = 1f;
		float nextBulge, outline = 1f;
		boolean runs, sagging;
		Streak streak;
	}

	private static final class Streak {
		float x, top, head, r, age;
		boolean fed = true;
	}

	private static final class Bulge {
		float y, r, size, age, beadedFor;
		boolean beaded;
		Streak streak;
	}

	private final ArrayList<Bulge> bulges = new ArrayList<>();
	private final ArrayList<Drop> drops = new ArrayList<>();
	private final ArrayList<Streak> streaks = new ArrayList<>();
	private final SplittableRandom random = new SplittableRandom(0x6d636f7074L);
	private float rainDebt;

	boolean isEmpty() {
		return drops.isEmpty() && streaks.isEmpty() && bulges.isEmpty();
	}

	int count() {
		return drops.size();
	}

	void clear() {
		drops.clear();
		streaks.clear();
		bulges.clear();
		rainDebt = 0f;
	}

	private float rand(float from, float to) {
		return from + (to - from) * random.nextFloat();
	}

	private static float smooth(float a, float b, float v) {
		float t = Math.clamp((v - a) / (b - a), 0f, 1f);
		return t * t * (3f - 2f * t);
	}

	/** The path's sideways wander at height y; fx.metal's fxMeander is the same, so streaks follow their drop. */
	private static float meander(float y, float baseX) {
		float phase = baseX * 97f;
		return 0.004f * (float) Math.sin(y * 23f + phase) + 0.003f * (float) Math.sin(y * 51f + phase * 1.7f);
	}

	/** Few drops in the middle of the view: never hide what the player aims at. */
	private boolean keptAt(float x, float y, float aspect) {
		float cx = (x / aspect - 0.5f) * 2f, cy = (y - 0.5f) * 2f;
		return random.nextFloat() < 0.25f + 0.75f * smooth(0.35f, 1.3f, (float) Math.sqrt(cx * cx + cy * cy));
	}

	private Drop add(float x, float y, float r, float life) {
		if (drops.size() >= MAX_DROPS) return null;
		Drop d = new Drop();
		d.x = d.baseX = x;
		d.y = y;
		d.r = r;
		d.life = life;
		d.seed = random.nextFloat();
		drops.add(d);
		return d;
	}

	private void letRun(Drop d, float delay) {
		d.runs = true;
		d.release = d.age + delay;
		d.nextBulge = rand(0.04f, 0.2f);
		d.life = Math.max(d.life, d.release + 3f);
		d.baseX = d.x - meander(d.y, d.x);
	}

	/** What is left on the lens after surfacing: many small still drops and a few big ones, some of which run. */
	void splash(float amount, float aspect) {
		int big = Math.round(7f * aspect * amount * 0.6f), small = Math.round(26f * aspect * amount);
		for (int i = 0; i < big; i++) {
			float size = random.nextFloat();
			float x = rand(0f, aspect), y = rand(0.02f, 0.52f);
			if (!keptAt(x, y, aspect) && random.nextBoolean()) continue;
			Drop d = add(x, y, 0.021f + 0.025f * size, rand(2.7f, 3.5f));
			if (d != null && random.nextFloat() < 0.05f + 0.92f * smooth(0.15f, 0.8f, size)) {
				letRun(d, 0.95f + 0.8f * random.nextFloat() * (1f - 0.6f * size));
			}
		}
		for (int i = 0; i < small; i++) {
			float x = rand(0f, aspect), y = random.nextFloat();
			if (keptAt(x, y, aspect)) add(x, y, rand(0.011f, 0.028f), rand(1.2f, 3.5f));
		}
	}

	/** Drops landing in the rain. rain and thunder are the game's 0..1 levels, amount the player's setting. */
	private void rain(float dt, float rain, float thunder, float amount, float aspect) {
		if (rain <= 0f || amount <= 0f) {
			rainDebt = 0f;
			return;
		}
		rainDebt += dt * rain * amount * (9f + 15f * thunder) * aspect / 1.78f;
		while (rainDebt >= 1f) {
			rainDebt -= 1f;
			float x = rand(0f, aspect), y = random.nextFloat();
			if (!keptAt(x, y, aspect)) continue;
			boolean heavy = random.nextFloat() < 0.08f + 0.17f * thunder;
			float r = heavy ? rand(0.027f, 0.04f + 0.006f * thunder) : rand(0.01f, 0.026f);
			Drop d = add(x, y, r, rand(2.2f, 5f));
			// rain runs far more readily than what is left after a dive: smaller drops too, and sooner
			if (d != null && r > 0.016f && random.nextFloat() < 0.25f + 0.75f * smooth(0.016f, 0.04f, r) + 0.15f * thunder) {
				letRun(d, rand(0.25f, 1.1f) * (1f - 0.4f * thunder));
			}
		}
	}

	void update(float dt, float rain, float thunder, float amount, float aspect, boolean sag) {
		if (dt <= 0f) return;
		rain(dt, rain, thunder, amount, aspect);
		for (Drop d : drops) {
			d.outline = Math.min(1f, d.outline + dt / BEADING);
			move(d, dt, sag);
		}
		for (Drop d : drops) shed(d);
		dry(dt);
		merge(dt);
		drops.removeIf(d -> d.age >= d.life || d.r < 0.005f || d.y - d.r > 1.05f);
		for (Streak s : streaks) {
			if (!s.fed) s.age += dt;
			s.fed = false;
		}
		for (Drop d : drops) {
			if (d.streak != null) {
				d.streak.fed = true;
				d.streak.head = d.y;
				d.streak.r = d.r;
				d.streak.age = 0f;
			}
		}
		streaks.removeIf(s -> s.age >= 0.8f);
	}

	private void move(Drop d, float dt, boolean sag) {
		d.age += dt;
		// drying: the last third of a drop's life shrinks it away
		if (d.age > d.life * 0.65f && d.speed == 0f) d.r *= (float) Math.exp(-dt * 1.6f / Math.max(0.3f, d.life - d.age));
		d.sagging = false;
		if (!d.runs) {
			d.stretch += (1f - d.stretch) * Math.min(1f, dt * 8f);
			return;
		}
		if (d.age < d.release) {
			if (sag) { // about to go: it sinks, draws out and trembles
				float strain = smooth(d.release - 0.55f, d.release, d.age);
				d.sagging = strain > 0f;
				d.stretch = 1f + strain * (0.35f + 0.08f * (float) Math.sin(d.age * 26f + d.seed * 6f));
				d.y += dt * strain * d.r;
			}
			return;
		}
		if (d.streak == null && streaks.size() < MAX_STREAKS) {
			d.streak = new Streak();
			d.streak.x = d.baseX;
			d.streak.top = d.y;
			streaks.add(d.streak);
		}
		float size = Math.clamp((d.r - 0.021f) / 0.025f, 0f, 1f);
		d.speed = Math.min(0.9f, d.speed + 2f * (0.12f + 0.3f * size) * dt);
		float step = d.speed * dt;
		d.y += step;
		d.shed += step;
		d.x = d.baseX + meander(d.y, d.baseX);
		d.stretch = 1f + Math.min(d.speed, 0.6f);
	}

	/** A running drop leaves water in its trail, and gets lighter for it (fx.metal draws the trail's bulges). */
	private void shed(Drop d) {
		if (d.shed < TRAIL_SPACING) return;
		d.shed = 0f;
		float r = d.r * rand(0.25f, 0.45f);
		d.r = (float) Math.sqrt(Math.max(0f, d.r * d.r - 0.6f * r * r));
	}

	/** Now and then a running drop leaves a thicker spot; as the trail dries there, the spot beads up into a drop. */
	private void dry(float dt) {
		for (Drop d : drops) {
			if (d.streak == null) continue;
			d.nextBulge -= d.speed * dt;
			float y = d.y - d.r * 3f;
			if (d.nextBulge > 0f || y <= d.streak.top + BULGE_LENGTH || bulges.size() >= MAX_BULGES) continue;
			d.nextBulge = rand(0.12f, 0.3f);
			Bulge b = new Bulge();
			b.y = y;
			b.r = d.r;
			b.size = rand(0.5f, 1f);
			b.streak = d.streak;
			bulges.add(b);
		}
		for (Bulge b : bulges) {
			b.age += dt;
			if (b.beaded) {
				b.beadedFor += dt;
			} else if (b.age > 0.6f || b.streak.head - b.y > 0.2f || !b.streak.fed) {
				b.beaded = true;
				Drop d = add(b.streak.x + meander(b.y, b.streak.x), b.y, Math.max(0.006f, b.r * (0.22f + 0.1f * b.size)), rand(0.8f, 1.7f));
				if (d != null) { // long like the bulge at first, then it rounds off and gets its own edge
					d.stretch = 1.4f;
					d.outline = 0f;
				}
			}
		}
		bulges.removeIf(b -> b.beadedFor >= BEADING);
	}

	/**
	 * Drops that touch run together: the smaller one is drawn into the bigger one over a few frames, handing over its
	 * water, so the outline flows from two shapes into one without a jump.
	 */
	private void merge(float dt) {
		float flow = 1f - (float) Math.exp(-dt * 11f);
		for (int i = 0; i < drops.size(); i++) {
			for (int j = i + 1; j < drops.size(); j++) {
				Drop a = drops.get(i), b = drops.get(j);
				if (a.r <= 0f || b.r <= 0f) continue;
				float dx = b.x - a.x, dy = (b.y - a.y) / Math.max(1f, Math.max(a.stretch, b.stretch));
				float touch = a.r + b.r;
				if (dx * dx + dy * dy >= touch * touch) continue;
				// the runner wins, else the bigger one
				boolean aWins = (a.speed > 0f) != (b.speed > 0f) ? a.speed > 0f : a.r >= b.r;
				Drop big = aWins ? a : b, small = aWins ? b : a;
				float moved = small.r * small.r * (small.r < 0.008f ? 1f : flow);
				float share = moved / (big.r * big.r + moved);
				small.x += (big.x - small.x) * flow;
				small.y += (big.y - small.y) * flow;
				if (big.speed == 0f) { // a still drop shifts towards what it takes in; a runner keeps to its path
					big.x += (small.x - big.x) * share;
					big.y += (small.y - big.y) * share;
					big.baseX = big.x - (big.runs ? meander(big.y, big.baseX) : 0f);
				}
				float before = big.r;
				big.r = Math.min(MAX_RADIUS, (float) Math.sqrt(big.r * big.r + moved));
				small.r = (float) Math.sqrt(Math.max(0f, small.r * small.r - moved));
				big.life = Math.max(big.life, big.age + 1.5f);
				// grown heavy by merging: it lets go
				if (!big.runs && before < HEAVY && big.r >= HEAVY) letRun(big, rand(0.15f, 0.5f));
				if (small.r < 0.005f) small.r = 0f;
			}
		}
	}

	/** Writes {@link #BYTES} bytes at the buffer's position. */
	void pack(ByteBuffer out, float aspect) {
		int at = out.position();
		for (int i = 0; i < BYTES; i += 4) out.putInt(at + i, 0);
		for (int i = 0; i < streaks.size(); i++) {
			Streak s = streaks.get(i);
			int o = at + i * 16;
			out.putFloat(o, s.x).putFloat(o + 4, s.top).putFloat(o + 8, s.head).putFloat(o + 12, s.r * (1f - s.age / 0.8f));
		}
		for (int i = 0; i < bulges.size(); i++) {
			Bulge b = bulges.get(i);
			int o = at + 16 * (MAX_STREAKS + i);
			float strength = b.size * Math.min(1f, b.age / 0.12f) * (1f - b.beadedFor / BEADING);
			// y, strength, the streak it belongs to, half length
			out.putFloat(o, b.y).putFloat(o + 4, strength).putFloat(o + 8, b.streak.x).putFloat(o + 12, BULGE_LENGTH);
		}
		int masks = at + 16 * (MAX_STREAKS + MAX_BULGES + MAX_DROPS);
		for (int i = 0; i < drops.size(); i++) {
			Drop d = drops.get(i);
			int o = at + 16 * (MAX_STREAKS + MAX_BULGES + i);
			// w: the shape's seed and (times 64) its outline strength in the whole part, the stretch (a quarter of it) in the fraction
			out.putFloat(o, d.x).putFloat(o + 4, d.y).putFloat(o + 8, d.r)
				.putFloat(o + 12, (int) (d.seed * 64f) + 64 * (int) (d.outline * 15f) + Math.min(d.stretch, 3f) * 0.25f);
			float spread = d.r * 1.6f * Math.max(1f, d.stretch) + REACH;
			int x0 = cell((d.x - spread) / aspect, GRID_X), x1 = cell((d.x + spread) / aspect, GRID_X);
			int y0 = cell(d.y - spread, GRID_Y), y1 = cell(d.y + spread, GRID_Y);
			for (int y = y0; y <= y1; y++) {
				for (int x = x0; x <= x1; x++) {
					int word = masks + 16 * (y * GRID_X + x) + 4 * (i >>> 5);
					out.putInt(word, out.getInt(word) | 1 << (i & 31));
				}
			}
		}
		out.position(at + BYTES);
	}

	private static int cell(float t, int cells) {
		return Math.clamp((int) Math.floor(t * cells), 0, cells - 1);
	}
}
