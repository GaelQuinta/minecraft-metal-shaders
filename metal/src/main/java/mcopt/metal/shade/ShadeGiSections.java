// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.Map;
import net.minecraft.world.level.chunk.LevelChunk;

/** Tracks the bounded world-space window. Newly exposed sections take priority over speculative mesh refreshes. */
final class ShadeGiSections {
	record Key(int x, int y, int z) {}

	static final class Section {
		final Key key;
		boolean queued, initialized;
		boolean lit; // its last read found a block that gives light
		long version;
		LevelChunk chunk;
		Section(Key key) { this.key = key; }
	}
	private final Map<Key, Section> sections = new LinkedHashMap<>();
	private final ArrayDeque<Section> missing = new ArrayDeque<>(), refresh = new ArrayDeque<>();
	int x, y, z, side;
	private int initialized;

	static int origin(double camera, int size, int previous, boolean anchored) {
		// Four blocks of hysteresis keep the scene stable when the camera moves around a section boundary.
		if (anchored && Math.abs(camera - (previous + size/2)) <= 12) return previous;
		return Math.floorDiv((int)Math.floor(camera + 8), 16)*16 - size/2;
	}

	boolean move(double cx, double cy, double cz, int size) {
		boolean anchored = side == size;
		int nx = origin(cx, size, x, anchored), ny = origin(cy, size, y, anchored), nz = origin(cz, size, z, anchored);
		if (anchored && x == nx && y == ny && z == nz) return false;
		x = nx; y = ny; z = nz; side = size;
		sections.values().removeIf(s -> !inside(s.key));
		refresh.removeIf(s -> !inside(s.key));
		for (int iz=z/16; iz<(z+size)/16; iz++) for (int iy=y/16; iy<(y+size)/16; iy++) for (int ix=x/16; ix<(x+size)/16; ix++) {
			sections.computeIfAbsent(new Key(ix, iy, iz), Section::new);
		}
		// Prioritize complete inner regions so lighting can expand before the outermost sections arrive.
		var nearby = new ArrayList<Section>();
		initialized = 0;
		for (Section s : sections.values()) {
			if (s.initialized) initialized++;
			else nearby.add(s);
		}
		nearby.sort(Comparator.comparingInt((Section s) -> inCenter(s.key, 32) ? 0 : inCenter(s.key, 64) ? 1 : 2).thenComparingDouble(s -> {
			double dx = s.key.x*16 + 8 - cx, dy = s.key.y*16 + 8 - cy, dz = s.key.z*16 + 8 - cz;
			return dx*dx + dy*dy + dz*dz;
		}));
		missing.clear();
		for (Section s : nearby) { s.queued = true; missing.addLast(s); }
		return true;
	}

	private boolean inside(Key k) {
		return k.x*16 >= x && k.x*16 < x+side && k.y*16 >= y && k.y*16 < y+side && k.z*16 >= z && k.z*16 < z+side;
	}
	private boolean inCenter(Key k, int width) {
		int inset = (side - width)/2;
		return k.x*16 >= x+inset && k.x*16 < x+side-inset && k.y*16 >= y+inset && k.y*16 < y+side-inset
			&& k.z*16 >= z+inset && k.z*16 < z+side-inset;
	}
	Collection<Section> entries() { return sections.values(); }
	boolean contains(Section s) { return sections.get(s.key) == s; }
	void clear() { sections.clear(); missing.clear(); refresh.clear(); side = initialized = 0; }
	void enqueue(Section s) {
		if (!contains(s) || s.queued) return;
		s.queued = true;
		(s.initialized ? refresh : missing).addLast(s);
	}
	void refresh(int sx, int sy, int sz, boolean changed) {
		Section s = sections.get(new Key(sx, sy, sz));
		if (s == null) return;
		if (changed) s.version++;
		enqueue(s);
	}
	void invalidate() { for (Section s : sections.values()) { s.version++; enqueue(s); } }
	void loaded(Section s, LevelChunk chunk) {
		if (s.chunk != chunk) { s.chunk = chunk; s.version++; enqueue(s); }
	}
	Section take() {
		Section s = missing.isEmpty() ? refresh.pollFirst() : missing.pollFirst();
		if (s != null) s.queued = false;
		return s;
	}
	void completed(Section s) {
		if (!s.initialized) {
			s.initialized = true;
			initialized++;
			// move() may have requeued a partly read section before this scan completed.
			if (s.queued && missing.remove(s)) s.queued = false;
		}
	}
	boolean ready() { return initialized != 0 && initialized == sections.size(); }
	/** A read section inside the box (x, y, z, side) and outside the box (ox, oy, oz, oside) holds a block that gives light. */
	boolean litBeyond(int x, int y, int z, int side, int ox, int oy, int oz, int oside) {
		for (Section s : sections.values()) {
			if (!s.lit) continue;
			int sx = s.key.x*16, sy = s.key.y*16, sz = s.key.z*16;
			boolean inNew = sx >= x && sx < x+side && sy >= y && sy < y+side && sz >= z && sz < z+side;
			boolean inOld = sx >= ox && sx < ox+oside && sy >= oy && sy < oy+oside && sz >= oz && sz < oz+oside;
			if (inNew && !inOld) return true;
		}
		return false;
	}
	boolean centerReady(int width) {
		int sectionsAcross = width/16;
		if (initialized < sectionsAcross*sectionsAcross*sectionsAcross) return false;
		for (Section s : sections.values()) if (inCenter(s.key, width) && !s.initialized) return false;
		return true;
	}
	int initialized() { return initialized; }
	/** Sections waiting to be read: missing ones and rebuilds. */
	int backlog() { return missing.size() + refresh.size(); }
}
