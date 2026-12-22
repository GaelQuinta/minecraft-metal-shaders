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
import java.nio.ByteOrder;
import java.util.HashMap;
import java.util.HashSet;

/**
 * Counts a meteor shower as the game would draw it (run.sh): ShadeMeteors.build, the mod's own class, stepped at 60
 * frames a second through minutes of a shower's midnight peak, for each model and for three cameras. What it prints per
 * model: the births a minute across the sky by size class, the meteors in flight, and per camera the meteors on screen
 * (mean, most at once, by class), the share of 5 s and 10 s windows in which a medium or large one came into view, the
 * longest stretch with nothing on screen, how often the buffer was full, and the CPU time of one build.
 * "On screen": the middle of the streak inside a 16:9 view 70 degrees tall and above the horizon (clouds and terrain are
 * not counted).
 */
public final class MeteorStats {
	static final double TILT = Math.toRadians(30), FOV = Math.toRadians(70), ASPECT = 16.0 / 9.0;

	public static void main(String[] args) {
		if (args.length > 0 && args[0].equals("check")) {
			check();
			return;
		}
		// (the tables in docs/dev/SKYDIMS.md are a plain shower night's unless they say otherwise: no storm, whatever the default)
		if (System.getProperty("mcopt.shade.meteorShower.storm") == null) System.setProperty("mcopt.shade.meteorShower.storm", "off");
		int minutes = args.length > 0 ? Integer.parseInt(args[0]) : 30;
		String models = args.length > 1 ? args[1] : "abcd";
		// midnight: the sun straight under (ShadeSky.celestial at pi), the pole of its path
		float sunX = 0f, sunY = (float) -Math.cos(TILT), sunZ = (float) -Math.sin(TILT);
		float poleX = 0f, poleY = (float) -Math.sin(TILT), poleZ = (float) Math.cos(TILT);
		double turn = Math.toRadians(Float.parseFloat(System.getProperty("mcopt.shade.meteorShower.radiant", String.valueOf(ShadeMeteors.RADIANT))));
		double rx = Math.sin(turn) * poleX - Math.cos(turn) * sunX, ry = Math.sin(turn) * poleY - Math.cos(turn) * sunY, rz = Math.sin(turn) * poleZ - Math.cos(turn) * sunZ;
		double azimuth = Math.atan2(rz, rx);
		System.out.printf("radiant %.0f deg up; %d min at the peak, 60 fps, view %d deg tall 16:9%n", Math.toDegrees(Math.asin(ry)), minutes, Math.round(Math.toDegrees(FOV)));
		String[] names = {"20 deg up, toward the radiant", "20 deg up, away from it", "60 deg up, away from it"};
		double[][] cams = {{azimuth, Math.toRadians(20)}, {azimuth + Math.PI, Math.toRadians(20)}, {azimuth + Math.PI, Math.toRadians(60)}};
		ByteBuffer buf = ByteBuffer.allocate(ShadeMeteors.SIZE).order(ByteOrder.LITTLE_ENDIAN);
		float half = (float) (Math.atan(Math.tan(FOV / 2) * Math.hypot(ASPECT, 1.0)) + 0.02);
		for (char model : models.toCharArray()) {
			System.setProperty("mcopt.shade.meteorShower.model", String.valueOf(model));
			int frames = minutes * 60 * 60;
			HashMap<Integer, Integer> born = new HashMap<>();
			long flightSum = 0, refusedFrames = 0, refusedMost = 0, nanos = 0, ballFrames = 0;
			int flightMost = 0, written = 0, ballStarts = 0, ballsBefore = 0, piecesMost = 0;
			Camera[] views = new Camera[cams.length];
			for (int c = 0; c < cams.length; c++) views[c] = new Camera(cams[c][0], cams[c][1]);
			for (int warm = 0; warm < 20000; warm++) ShadeMeteors.build(buf, 0, warm / 60f, 7L, 0f, 1f, sunX, sunY, sunZ, poleX, poleY, poleZ, 0f, 1f, 0f, 4f);
			for (int frame = 0; frame < frames; frame++) {
				float time = (float) ((frame / 60.0) % 3600.0);
				// the whole sky: births and flights
				int n = ShadeMeteors.build(buf, 0, time, 7L, 0f, 1f, sunX, sunY, sunZ, poleX, poleY, poleZ, 0f, 1f, 0f, 4f);
				for (int i = 0; i < n; i++) born.putIfAbsent(ShadeMeteors.viewId[i], ShadeMeteors.viewSize[i]);
				flightSum += ShadeMeteors.inFlight;
				flightMost = Math.max(flightMost, ShadeMeteors.inFlight);
				// (a fireball above the horizon and bright enough to be written: balls counts those)
				if (ShadeMeteors.balls > 0) ballFrames++;
				if (ShadeMeteors.balls > ballsBefore) ballStarts += ShadeMeteors.balls - ballsBefore;
				ballsBefore = ShadeMeteors.balls;
				piecesMost = Math.max(piecesMost, ShadeMeteors.pieces);
				if (ShadeMeteors.refused > 0) refusedFrames++;
				refusedMost = Math.max(refusedMost, ShadeMeteors.refused);
				for (Camera v : views) {
					long t0 = System.nanoTime();
					n = ShadeMeteors.build(buf, 0, time, 7L, 0f, 1f, sunX, sunY, sunZ, poleX, poleY, poleZ, (float) v.fx, (float) v.fy, (float) v.fz, half);
					if (v == views[0]) {
						nanos += System.nanoTime() - t0;
						written += n;
					}
					v.frame(buf, n, frame);
				}
			}
			int[] by = new int[3];
			for (int size : born.values()) by[size]++;
			System.out.printf("%nmodel %c: births/min across the sky %.0f (small %.0f, medium %.0f, large %.0f); in flight mean %.2f, most %d; buffer full on %d frames (most refused %d)%n",
				model, born.size() / (double) minutes, by[0] / (double) minutes, by[1] / (double) minutes, by[2] / (double) minutes, flightSum / (double) frames, flightMost,
				refusedFrames, refusedMost);
			System.out.printf("  CPU per build (first camera): %.2f us; written by the cone test, mean %.2f%n", nanos / 1000.0 / frames, written / (double) frames);
			if (ballStarts > 0) System.out.printf("  fireballs: %.2f a minute across the sky, one in flight %.1f %% of the time, most pieces at once %d%n",
				ballStarts / (double) minutes, 100.0 * ballFrames / frames, piecesMost);
			for (int c = 0; c < views.length; c++) views[c].print(names[c], frames);
		}
	}

	/**
	 * No meteor may switch on or off in flight: over 20 minutes of each model at 60 and at 37 frames a second, across the
	 * clock's hourly wrap, with the night's strength drifting twice as fast as a night's and the sun (so the radiant)
	 * swinging 20 degrees to either side of midnight at up to twice its speed, a meteor must appear at the
	 * start of its path and leave at its end (within a frame's step of them) unless its weight is then under 5 %, it must
	 * be there on every frame in between, on the same path (no jump to another), and its streak must lie inside its cone.
	 * One whose streak goes wholly under the
	 * horizon in flight has set, through the sky's fade there: counted apart. A round leaves room for 3 slice meteors: the
	 * count must stay under it, with the same rules. The last rounds are storm nights with colours and fireballs, whose
	 * pieces come under the same rules. Prints OK or FAIL lines; exits 1 on a failure.
	 */
	static void check() {
		float poleX = 0f, poleY = (float) -Math.sin(TILT), poleZ = (float) Math.cos(TILT);
		ByteBuffer buf = ByteBuffer.allocate(ShadeMeteors.SIZE).order(ByteOrder.LITTLE_ENDIAN);
		boolean failed = false;
		System.setProperty("mcopt.shade.shootingStars", "4");
		// "3": model c with room for 3 slice meteors only, so that the births' rule has to refuse most of them; "s": a storm
		// night with colours and the menu's most fireballs (four a minute, twelve on a storm night)
		for (String round : new String[] {"a", "b", "c", "d", "c3", "ds", "c3s"}) {
			char model = round.charAt(0);
			boolean storm = round.endsWith("s");
			for (int fps : new int[] {60, 37}) {
				System.setProperty("mcopt.shade.meteorShower.model", String.valueOf(model));
				System.setProperty("mcopt.shade.meteorShower.storm", storm ? "always" : "off");
				System.setProperty("mcopt.shade.meteorShower.fireballs", storm ? "4" : "0");
				System.setProperty("mcopt.shade.meteorShower.colour", storm ? "100" : "0");
				int room = round.contains("3") ? 3 : ShadeMeteors.CAPACITY - 2 - ShadeMeteors.BALL_ROOM, ballRoom = storm ? ShadeMeteors.BALL_ROOM : 0;
				ShadeMeteors.sliceCapacity = room;
				int refusedFrames = 0;
				// id -> {first progress, last progress, the step between its last two frames, last frame seen, first weight, last weight,
				// the normal of its path's plane}
				HashMap<Integer, float[]> live = new HashMap<>();
				int pops = 0, holes = 0, outside = 0, meteors = 0, most = 0, set = 0, jumps = 0, ballFrames = 0, pieceFrames = 0;
				// the meteors wholly under the horizon on the frame before (the sky draws nothing of them there)
				HashSet<Integer> sunkBefore = new HashSet<>(), sunkNow = new HashSet<>();
				int frames = 20 * 60 * fps;
				for (int frame = 0; frame < frames; frame++) {
					double seconds = 3000.0 + frame / (double) fps; // wraps at 3600
					float time = (float) (seconds % 3600.0);
					float shower = (float) (0.55 + 0.4 * Math.sin(seconds / 40.0));
					// the sun around the pole of its path (the third axis, pole x sun at midnight, is +X)
					double swing = Math.toRadians(20) * Math.sin(seconds / 30.0);
					float sunX = (float) Math.sin(swing), sunY = (float) (-Math.cos(TILT) * Math.cos(swing)), sunZ = (float) (-Math.sin(TILT) * Math.cos(swing));
					int n = ShadeMeteors.build(buf, 0, time, 7L, 4f, shower, sunX, sunY, sunZ, poleX, poleY, poleZ, 0f, 1f, 0f, 4f);
					most = Math.max(most, n);
					if (ShadeMeteors.refused > 0) refusedFrames++;
					if (ShadeMeteors.balls > 0) ballFrames++;
					if (ShadeMeteors.pieces > 0) pieceFrames++;
					sunkNow.clear();
					for (int i = 0; i < ShadeMeteors.sunk; i++) sunkNow.add(ShadeMeteors.sunkId[i]);
					for (int i = 0; i < n; i++) {
						int o = ShadeMeteors.ENTRIES + i * ShadeMeteors.STRIDE, c = ShadeMeteors.CONES + 4 * i, axis = ShadeMeteors.CONE_AXIS;
						float t = ShadeMeteors.viewProgress[i], w = ShadeMeteors.viewWeight[i];
						float[] m = live.get(ShadeMeteors.viewId[i]);
						float nx = buf.getFloat(o), ny = buf.getFloat(o + 4), nz = buf.getFloat(o + 8);
						if (m == null) {
							// (one that comes up over the horizon in flight is no switch, nor one in flight when the round starts: marked
							// by a first weight of 0)
							live.put(ShadeMeteors.viewId[i], new float[] {t, t, 0f, frame, frame == 0 || sunkBefore.contains(ShadeMeteors.viewId[i]) ? 0f : w, w, nx, ny, nz});
							meteors++;
						} else {
							// (a meteor may fade out and come back: only with next to no light)
							if (m[3] != frame - 1 && (m[5] > 0.05f || w > 0.05f)) holes++;
							if (m[6] * nx + m[7] * ny + m[8] * nz < 0.99f * Math.sqrt((m[6] * m[6] + m[7] * m[7] + m[8] * m[8]) * (nx * nx + ny * ny + nz * nz))
								&& (m[5] > 0.05f || w > 0.05f)) jumps++;
							m[2] = t - m[1];
							m[1] = t;
							m[3] = frame;
							m[5] = w;
							m[6] = nx; m[7] = ny; m[8] = nz;
						}
						// the head and the tail's end inside the cone
						double bx = buf.getFloat(o + 16), by = buf.getFloat(o + 20), bz = buf.getFloat(o + 24), tail = buf.getFloat(o + 28);
						double sxn = buf.getFloat(o), syn = buf.getFloat(o + 4), szn = buf.getFloat(o + 8);
						double ax = buf.getFloat(c), ay = buf.getFloat(c + axis), az = buf.getFloat(c + 2 * axis), cos = buf.getFloat(c + 3 * axis);
						// the head: the unit vector across both the plane's normal and the back vector
						double hx = by * szn - bz * syn, hy = bz * sxn - bx * szn, hz = bx * syn - by * sxn;
						if (hx * ax + hy * ay + hz * az < 0) {
							hx = -hx; hy = -hy; hz = -hz;
						}
						// the tail's end (the shader measures it back from the head as a sine)
						double far = Math.min(tail, 1.0), near = Math.sqrt(1.0 - far * far);
						double ex = near * hx + far * bx, ey = near * hy + far * by, ez = near * hz + far * bz;
						if (hx * ax + hy * ay + hz * az < cos || ex * ax + ey * ay + ez * az < cos) outside++;
					}
					// the ones that ended last frame
					final int now = frame;
					var it = live.entrySet().iterator();
					while (it.hasNext()) {
						var entry = it.next();
						float[] m = entry.getValue();
						if (m[3] >= now) continue;
						if (sunkNow.contains(entry.getKey())) { // it set: its streak went under the horizon, through the sky's fade
							set++;
							it.remove();
							continue;
						}
						if (m[2] <= 0f) {
							it.remove();
							continue; // seen on one frame only: no step to judge it by
						}
						if ((m[0] > m[2] * 1.02f + 1e-4f && m[4] > 0.05f) || (m[1] < 1f - m[2] * 1.02f - 1e-4f && m[5] > 0.05f)) pops++;
						it.remove();
					}
					HashSet<Integer> swap = sunkBefore;
					sunkBefore = sunkNow;
					sunkNow = swap;
				}
				// (the slots' two and the fireballs' share on top of the slices' room)
				boolean ok = pops == 0 && holes == 0 && jumps == 0 && outside == 0 && meteors > 0 && most <= room + 2 + ballRoom && (room > 3 || refusedFrames > 0)
					&& (!storm || (ballFrames > 0 && pieceFrames > 0));
				failed |= !ok;
				System.out.printf("%s model %c%s at %d fps, room for %d: %d meteors, most at once %d, %d switched on or off in flight, %d jumped to another path, %d set under the horizon, %d missed a frame, %d outside their cone, births refused on %d frames%s%n",
					ok ? "OK  " : "FAIL", model, storm ? ", a storm with fireballs" : "", fps, room + 2 + ballRoom, meteors, most, pops, jumps, set, holes, outside, refusedFrames,
					storm ? ", a fireball on " + ballFrames + " frames, pieces on " + pieceFrames : "");
			}
		}
		if (failed) System.exit(1);
	}

	/** One camera's tally. */
	static final class Camera {
		final double fx, fy, fz, rightX, rightZ, upX, upY, upZ;
		long sum;
		final long[] sumBy = new long[3];
		int most, gap, longestGap;
		final int[] mostBy = new int[3];
		final HashSet<Integer> seen = new HashSet<>();
		final HashSet<Integer> windows5 = new HashSet<>(), windows10 = new HashSet<>();
		long burstSum, burstFrames;

		Camera(double yaw, double pitch) {
			this.fx = Math.cos(pitch) * Math.cos(yaw);
			this.fy = Math.sin(pitch);
			this.fz = Math.cos(pitch) * Math.sin(yaw);
			this.rightX = -Math.sin(yaw);
			this.rightZ = Math.cos(yaw);
			this.upX = -Math.sin(pitch) * Math.cos(yaw);
			this.upY = Math.cos(pitch);
			this.upZ = -Math.sin(pitch) * Math.sin(yaw);
		}

		void frame(ByteBuffer buf, int n, int frame) {
			int on = 0;
			int[] by = new int[3];
			double tanV = Math.tan(FOV / 2), tanH = tanV * ASPECT;
			for (int i = 0; i < n; i++) {
				int c = ShadeMeteors.CONES + 4 * i, axis = ShadeMeteors.CONE_AXIS;
				double ax = buf.getFloat(c), ay = buf.getFloat(c + axis), az = buf.getFloat(c + 2 * axis);
				double depth = ax * this.fx + ay * this.fy + az * this.fz;
				if (depth <= 0 || ay <= 0) continue;
				if (Math.abs(ax * this.rightX + az * this.rightZ) > tanH * depth || Math.abs(ax * this.upX + ay * this.upY + az * this.upZ) > tanV * depth) continue;
				on++;
				int size = ShadeMeteors.viewSize[i];
				by[size]++;
				if (size != ShadeMeteors.SMALL && this.seen.add(ShadeMeteors.viewId[i])) {
					this.windows5.add(frame / 300);
					this.windows10.add(frame / 600);
				}
			}
			this.sum += on;
			this.most = Math.max(this.most, on);
			for (int s = 0; s < 3; s++) {
				this.sumBy[s] += by[s];
				this.mostBy[s] = Math.max(this.mostBy[s], by[s]);
			}
			this.gap = on > 0 ? 0 : this.gap + 1;
			this.longestGap = Math.max(this.longestGap, this.gap);
			// the frames of the busiest moments: the mean over those with at least 3 on screen says what a burst looks like
			if (on >= 3) {
				this.burstSum += on;
				this.burstFrames++;
			}
		}

		void print(String name, int frames) {
			System.out.printf("  %-30s on screen mean %.2f (S %.2f M %.2f L %.2f), most %d (S %d M %d L %d); 3 or more on %.1f %% of the time (mean %.1f then)%n", name,
				this.sum / (double) frames, this.sumBy[0] / (double) frames, this.sumBy[1] / (double) frames, this.sumBy[2] / (double) frames, this.most, this.mostBy[0],
				this.mostBy[1], this.mostBy[2], 100.0 * this.burstFrames / frames, this.burstFrames > 0 ? this.burstSum / (double) this.burstFrames : 0.0);
			System.out.printf("  %-30s a medium or large one came into view in %.0f %% of the 5 s windows, %.0f %% of the 10 s ones; longest with nothing on screen %.1f s%n", "",
				100.0 * this.windows5.size() / (frames / 300), 100.0 * this.windows10.size() / (frames / 600), this.longestGap / 60.0);
		}
	}
}
