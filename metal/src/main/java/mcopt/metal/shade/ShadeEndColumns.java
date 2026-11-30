// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import java.util.BitSet;
import java.util.HashMap;
import java.util.Map;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.levelgen.Heightmap;

/** The End has no skylight map. An escaping ray can see the void above an
 * island's highest block or below its lowest, including through empty columns. */
final class ShadeEndColumns {
	private final Map<ShadeGiSections.Key, Column> chunks = new HashMap<>();
	private boolean dirty;

	static final class Column {
		final LevelChunk chunk;
		final short[] top = new short[256], bottom = new short[256];
		final BitSet known = new BitSet(256), dirty = new BitSet(256);
		Column(LevelChunk chunk) { this.chunk = chunk; }

		boolean read(int index) {
			int x = index & 15, z = index >> 4;
			int hi = chunk.getHeight(Heightmap.Types.WORLD_SURFACE, x, z);
			int lo = Integer.MAX_VALUE;
			if (hi >= chunk.getMinY()) {
				LevelChunkSection[] parts = chunk.getSections();
				for (int section = 0; section < parts.length && lo == Integer.MAX_VALUE; section++) {
					int base = chunk.getMinY() + section*16;
					if (base > hi) break;
					if (parts[section].hasOnlyAir()) continue;
					for (int y = 0; y < 16; y++) {
						if (!parts[section].getBlockState(x,y,z).isAir()) {
							lo = base+y;
							break;
						}
					}
				}
			}
			short first = (short)Math.min(Short.MAX_VALUE,lo);
			short last = lo == Integer.MAX_VALUE ? Short.MIN_VALUE : (short)hi;
			boolean changed = known.get(index) && (top[index] != last || bottom[index] != first);
			top[index] = last;
			bottom[index] = first;
			known.set(index);
			return changed;
		}
		float visibility(int x, int y, int z) {
			int i = x+16*z;
			if (!known.get(i)) read(i);
			// Negative values distinguish geometric upper/lower visibility from the
			// Overworld's nonnegative vanilla skylight samples and aperture detection.
			return -(1 + (y > top[i] ? 1 : 0) + (y < bottom[i] ? 2 : 0));
		}
	}
	Column get(LevelChunk chunk, int x, int z) {
		var key = new ShadeGiSections.Key(x,0,z);
		Column col = chunks.get(key);
		if (col == null || col.chunk != chunk) {
			col = new Column(chunk);
			chunks.put(key,col);
		}
		return col;
	}
	void blockChanged(int x,int y,int z) {
		Column col = chunks.get(new ShadeGiSections.Key(x>>4,0,z>>4));
		int i=(x&15)+16*(z&15);
		if (col != null && col.known.get(i) && (y<=col.bottom[i] || y>=col.top[i])) {
			col.dirty.set(i);
			dirty = true;
		}
	}
	void sectionChanged(int x,int y,int z) {
		Column col=chunks.get(new ShadeGiSections.Key(x,0,z));
		if (col==null) return;
		int low=y*16,high=low+15;
		for(int i=col.known.nextSetBit(0);i>=0;i=col.known.nextSetBit(i+1))
			if (low<=col.bottom[i] || high>=col.top[i]) col.dirty.set(i);
		dirty |= !col.dirty.isEmpty();
	}
	void trim(ShadeGiSections scene) {
		chunks.keySet().removeIf(k -> k.x()*16 < scene.x || k.x()*16 >= scene.x+scene.side ||
		                              k.z()*16 < scene.z || k.z()*16 >= scene.z+scene.side);
	}
	void refresh(ShadeGiSections scene) {
		if (!dirty) return;
		long deadline = System.nanoTime()+150_000;
		for (var entry : chunks.entrySet()) {
			Column col=entry.getValue();
			boolean changed=false;
			for(int i=col.dirty.nextSetBit(0); i>=0; i=col.dirty.nextSetBit(i+1)) {
				changed |= col.read(i);
				col.dirty.clear(i);
				if ((i&15)==15 && System.nanoTime()>=deadline) break;
			}
			if (changed) for(int sy=scene.y/16;sy<(scene.y+scene.side)/16;sy++)
				scene.refresh(entry.getKey().x(),sy,entry.getKey().z(),true);
			if (System.nanoTime()>=deadline) return;
		}
		dirty=false;
	}
	void clear() { chunks.clear(); dirty=false; }
}
