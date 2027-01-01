package mcopt.metal.shade;

import java.util.ArrayList;
import java.util.List;

/**
 * Meshes and textures of the 3D short and tall grass (ShadePlants, plants.metal): a port of the generator in Grass Lab.
 * Plain Java with no Minecraft imports, so it can be compiled and checked on its own.
 */
final class ShadePlantMesh {
	static final int TALL = 0, SHORT = 7, BLADES_SHORT = 14, BLADES_TALL = 15;
	static final int SPECIES = 16, VARIANTS = 3, LODS = 4;
	/** pos3 u | piv3 v | own3 flex | rgba8 tint | layer|lod<<8 */
	static final int VERTEX_INTS = 14;
	private static final int LEAF = 0, SEED = 1, FEATHER = 2, PLUME = 3, CAT = 4, LAYERS = 5, STEM = 5;

	static final class Mesh {
		int[] verts = new int[1 << 18];
		int count;
		final int[] start = new int[SPECIES * VARIANTS * LODS], len = new int[SPECIES * VARIANTS * LODS];
	}

	private static final float[] KEEP = {1f, .45f, .16f};
	private static final int[] STEP = {1, 2, 4};
	/** Far cards: height and leaf colour per species. */
	private static final float[][] CARD = {
		{1.3f, .36f, .58f, .2f}, {1.2f, .68f, .68f, .45f}, {1.9f, .75f, .72f, .55f}, {1.3f, .55f, .66f, .28f},
		{1.5f, .5f, .56f, .32f}, {1.4f, .66f, .66f, .36f}, {1.6f, .36f, .52f, .26f},
		{.5f, .34f, .56f, .24f}, {.55f, .5f, .6f, .38f}, {.3f, .45f, .64f, .22f}, {.5f, .56f, .66f, .4f},
		{.6f, .3f, .5f, .21f}, {.6f, .36f, .56f, .23f}, {.55f, .44f, .55f, .28f},
		{.6f, .42f, .62f, .24f}, {1.4f, .42f, .62f, .24f}};

	private record V(double x, double y, double z) {
		V add(double ax, double ay, double az) { return new V(x + ax, y + ay, z + az); }
		V add(V o) { return add(o.x, o.y, o.z); }
		V sub(V o) { return add(-o.x, -o.y, -o.z); }
		V mul(double s) { return new V(x * s, y * s, z * s); }
		V cross(V o) { return new V(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x); }
		V norm() {
			double l = Math.sqrt(x * x + y * y + z * z);
			return l < 1e-9 ? this : mul(1 / l);
		}
	}

	private interface Width { double at(double t); }

	/** Extra height per species (tall 0..6, short 7..13, then the two plain-blade clumps). */
	private static final double[] STRETCH = {1.1, 1, 1, 1.12, 1, 1.1, 1, 1.25, 1.2, 1.15, 1.25, 1.1, 1.25, 1.2, 1.2, 1};
	private double stretch = 1;
	private final Mesh mesh = new Mesh();
	private final double density, droopScale;
	private int lod, state;
	private final int[] ribbons = new int[6];
	private V pivot;

	private record Seg(V a, V b, double fa, double fb) {}
	private final List<Seg> stems = new ArrayList<>();

	private ShadePlantMesh(double density, double droop) {
		this.density = density;
		this.droopScale = droop;
	}

	/** Texels per block for the chunky pixel styles (16 or 32), 0 for the smooth and fine-pixel textures. */
	private int blockTexels;
	/** This ribbon's size in those texels, packed above the layer and detail level of its vertices. */
	private int texelSize;

	static Mesh build(int seed, double density, double droop) {
		return build(seed, density, droop, 0);
	}

	static Mesh build(int seed, double density, double droop, int blockTexels) {
		ShadePlantMesh b = new ShadePlantMesh(density, droop);
		b.blockTexels = blockTexels;
		for (int sp = 0; sp < SPECIES; sp++) {
			for (int v = 0; v < VARIANTS; v++) {
				for (int l = 0; l < LODS; l++) {
					int at = sp * VARIANTS * LODS + v * LODS + l;
					b.mesh.start[at] = b.mesh.count;
					b.stretch = STRETCH[sp];
					b.state = seed * 31 + sp * 977 + v * 7919;
					b.lod = Math.min(l, 2);
					java.util.Arrays.fill(b.ribbons, 0);
					b.pivot = null;
					b.stems.clear();
					if (l == 3) b.card(sp);
					else b.plant(sp);
					b.mesh.len[at] = b.mesh.count - b.mesh.start[at];
				}
			}
		}
		return b.mesh;
	}

	private double r() {
		state += 0x6D2B79F5;
		int t = (state ^ state >>> 15) * (1 | state);
		t ^= t + (t ^ t >>> 7) * (61 | t);
		return ((t ^ t >>> 14) & 0xffffffffL) / 4294967296.0;
	}

	private double rand(double a, double b) { return a + r() * (b - a); }

	private V base() {
		double x = rand(-.2, .2);
		return new V(x, 0, rand(-.2, .2));
	}

	private int n(int count) { return (int) Math.round(count * density); }

	private static double[] rgb(double r, double g, double b) { return new double[] {r, g, b}; }

	private List<V> arc(V from, double ang, double lean, double len, double droop, int n) {
		List<V> pts = new ArrayList<>(n + 1);
		pts.add(from);
		V p = from, d = new V(Math.cos(ang) * lean, 1, Math.sin(ang) * lean).norm();
		for (int i = 0; i < n; i++) {
			p = p.add(d.mul(len / n));
			pts.add(p);
			d = d.add(0, -droop * droopScale / n * (.4 + (double) i / n * 1.6), 0).norm();
		}
		return pts;
	}

	private void ribbon(int bucket, List<V> all, Width width, double[] col, double f0, double f1, double twist) {
		boolean fixed = bucket == STEM || bucket == CAT;
		double keep = fixed ? 1 : KEEP[lod];
		int count = ++ribbons[bucket];
		if (Math.floor(count * keep + .999) == Math.floor((count - 1) * keep + .999)) return;
		List<V> pts = new ArrayList<>();
		for (int i = 0; i < all.size(); i++) if ((bucket == STEM && all.size() == 9) || i % STEP[lod] == 0 || i == all.size() - 1) pts.add(all.get(i));
		// A part that grows from a stem starts on the built stem and bends exactly as much there, or wind tears them apart
		if (pivot != null && !stems.isEmpty()) {
			V start = pts.get(0), best = null;
			double bestDist = .1 * .1, joinFlex = 0;
			for (Seg s : stems) {
				V d = s.b.sub(s.a), r = start.sub(s.a);
				double len = d.x * d.x + d.y * d.y + d.z * d.z;
				double u = len < 1e-12 ? 0 : Math.max(0, Math.min(1, (r.x * d.x + r.y * d.y + r.z * d.z) / len));
				V q = s.a.add(d.mul(u)), e = q.sub(start);
				double dist = e.x * e.x + e.y * e.y + e.z * e.z;
				if (dist <= bestDist) {
					bestDist = dist;
					best = q;
					joinFlex = s.fa + (s.fb - s.fa) * u;
				}
			}
			if (best != null) {
				V move = best.sub(start);
				pts.replaceAll(p -> p.add(move));
				f1 = joinFlex + (f1 - f0);
				f0 = joinFlex;
			}
		}
		double wide = Math.pow(1.0 / KEEP[lod], .6);
		int n = pts.size() - 1;
		int layer = bucket == STEM ? LEAF : bucket;
		// Block-sized pixels: no piece is thinner than one texel (or it vanishes between them), and each knows its size
		double thinnest = blockTexels > 0 ? 1.0 / blockTexels : 0;
		texelSize = 0;
		if (blockTexels > 0) {
			double length = 0, widest = thinnest;
			for (int i = 0; i <= n; i++) {
				if (i > 0) {
					V s = pts.get(i).sub(pts.get(i - 1));
					length += Math.sqrt(s.x * s.x + s.y * stretch * s.y * stretch + s.z * s.z);
				}
				widest = Math.max(widest, width.at((double) i / Math.max(1, n)) * wide);
			}
			int across = (int) Math.clamp(Math.round(widest * blockTexels), 1L, 255L);
			int along = (int) Math.clamp(Math.round(length * blockTexels), 1L, 255L);
			texelSize = across << 16 | along << 24;
		}
		V own = pts.get(0), piv = pivot != null ? pivot : own;
		V pa = null, pb = null;
		double pt = 0, pf = 0;
		for (int i = 0; i <= n; i++) {
			double t = (double) i / n;
			V p = pts.get(i);
			V d = pts.get(Math.min(i + 1, n)).sub(pts.get(Math.max(i - 1, 0))).norm();
			V side = d.cross(new V(Math.cos(twist), 0, Math.sin(twist))).norm().mul(Math.max(width.at(t) * wide, thinnest) / 2);
			V a = p.sub(side), b = p.add(side);
			double flex = f0 + (f1 - f0) * t * t;
			if (pa != null) {
				if (bucket == STEM) stems.add(new Seg(pts.get(i - 1), p, pf, flex));
				vertex(pa, 0, pt, piv, own, pf, col, layer);
				vertex(pb, 1, pt, piv, own, pf, col, layer);
				vertex(b, 1, t, piv, own, flex, col, layer);
				vertex(pa, 0, pt, piv, own, pf, col, layer);
				vertex(b, 1, t, piv, own, flex, col, layer);
				vertex(a, 0, t, piv, own, flex, col, layer);
			}
			pa = a;
			pb = b;
			pt = t;
			pf = flex;
		}
	}

	private void vertex(V p, double u, double t, V piv, V own, double flex, double[] col, int layer) {
		int o = mesh.count * VERTEX_INTS;
		if (o + VERTEX_INTS > mesh.verts.length) mesh.verts = java.util.Arrays.copyOf(mesh.verts, mesh.verts.length * 2);
		int[] v = mesh.verts;
		double shade = .55 + .45 * t;
		v[o] = bits(p.x); v[o + 1] = bits(p.y * stretch); v[o + 2] = bits(p.z); v[o + 3] = bits(u);
		v[o + 4] = bits(piv.x); v[o + 5] = bits(piv.y * stretch); v[o + 6] = bits(piv.z); v[o + 7] = bits(t);
		v[o + 8] = bits(own.x); v[o + 9] = bits(own.y * stretch); v[o + 10] = bits(own.z); v[o + 11] = bits(flex);
		// tints reach a little over 1, so they are stored divided by 1.25
		v[o + 12] = byte8(col[0] * shade / 1.25) | byte8(col[1] * shade / 1.25) << 8 | byte8(col[2] * shade / 1.25) << 16;
		v[o + 13] = layer | lod << 8 | texelSize;
		mesh.count++;
	}

	private static int bits(double d) { return Float.floatToRawIntBits((float) d); }

	private static int byte8(double d) { return (int) Math.max(0, Math.min(255, Math.round(d * 255))); }

	private void leaves(int count, double len, double w, double lean, double droop, double[] col) {
		for (int i = 0, m = n(count); i < m; i++) {
			pivot = null;
			double a = rand(0, 6.28), j = rand(.82, 1.15);
			V from = base();
			double l = rand(.05, lean), length = len * rand(.6, 1.15), dr = rand(droop * .5, droop);
			ribbon(LEAF, arc(from, a, l, length, dr, 7), t -> w * (1 - t * t * .6), rgb(col[0] * j, col[1] * j, col[2] * j), 0, len * .7,
				a + rand(-.5, .5));
		}
	}

	private record Stem(List<V> p, double a, V tip, double flex) {}

	private Stem stem(double h, double lean, double droop, double[] col) {
		double a = rand(0, 6.28);
		V from = base();
		List<V> p = arc(from, a, rand(0, lean), h, droop, 8);
		pivot = p.get(0);
		stems.clear(); // the new main stem joins nothing
		ribbon(STEM, p, t -> .022, col, 0, h * .55, a);
		return new Stem(p, a, p.get(p.size() - 1), h * .55);
	}

	private void card(int sp) {
		float[] c = CARD[sp];
		for (int i = 0; i < 5; i++) {
			double a = i * 1.2566 + r();
			V from = new V(Math.cos(a) * .18, 0, Math.sin(a) * .18);
			List<V> p = List.of(from, from.add(Math.cos(a) * .12, c[0] * rand(.75, 1.05), Math.sin(a) * .12));
			pivot = from;
			double w = sp < SHORT || sp == BLADES_TALL ? .2 : .16;
			double[] col = rgb(c[1], c[2], c[3]);
			// one quad per blade: the leaf texture already narrows to a point
			lod = 0; // (full path: no step or keep thinning)
			ribbons[LEAF] = 0;
			ribbon(LEAF, p, t -> w, col, 0, c[0] * .5, a);
			lod = 2;
		}
		// cards sample the smallest textures
		for (int i = mesh.count - 30; i < mesh.count; i++) mesh.verts[i * VERTEX_INTS + 13] = LEAF | 2 << 8;
	}

	private void plant(int sp) {
		switch (sp) {
			case 0 -> { // meadow
				leaves(46, .95, .06, .55, 1.1, rgb(.36, .58, .2));
				for (int i = 0, m = n(11); i < m; i++) {
					Stem s = stem(rand(1.1, 1.75), .25, .3, rgb(.55, .62, .28));
					List<V> head = arc(s.tip.add(0, -.05, 0), s.a, .2, rand(.25, .38), .5, 4);
					for (double tw : new double[] {0, 1.57}) ribbon(SEED, head, t -> .14, rgb(1, .95, .75), s.flex, s.flex + .15, tw);
				}
			}
			case 1 -> { // feather
				leaves(80, .9, .028, .6, 1, rgb(.52, .62, .34));
				for (int i = 0, m = n(30); i < m; i++) {
					Stem s = stem(rand(.75, 1.35), .45, .35, rgb(.68, .66, .4));
					List<V> p = new ArrayList<>();
					p.add(s.tip);
					V q = s.tip;
					double dy = rand(.5, 1);
					V d = new V(.55, dy, rand(-.25, .25)).norm();
					double len = rand(.45, .7);
					for (int k = 0; k < 6; k++) {
						q = q.add(d.mul(len / 6));
						p.add(q);
						d = d.add(.1, -.27 * droopScale, 0).norm();
					}
					ribbon(FEATHER, p, t -> .13 * (1 - t * .3), rgb(1, .97, .86), s.flex, s.flex + .7, rand(0, 3.14));
				}
			}
			case 2 -> { // pampas
				leaves(120, 1.45, .05, .7, 1.7, rgb(.42, .55, .3));
				for (int i = 0, m = Math.max(1, n(7)); i < m; i++) {
					Stem s = stem(rand(1.55, 2), .2, .12, rgb(.72, .66, .46));
					List<V> spine = arc(s.tip, s.a, .12, .55, .45, 8);
					ribbon(STEM, spine, t -> .016 * (1 - t * .6), rgb(.72, .66, .46), s.flex, s.flex + .3, s.a); // holds the plume
					double warm = rand(.92, 1.05);
					for (int k = 0; k < 14; k++) {
						V at = spine.get(k * 7 / 14);
						double a = k * 2.4;
						double lean = rand(.15, .5), len = rand(.22, .4) * (1 - k / 30.0), dr = rand(.5, 1.3);
						ribbon(PLUME, arc(at, a, lean, len, dr, 4), t -> .14 * (1 - t * .4), rgb(warm, .95 * warm, .86), s.flex, s.flex + .3, a + 1.57);
					}
				}
			}
			case 3 -> { // foxtail
				leaves(40, .8, .055, .55, 1.2, rgb(.4, .6, .22));
				for (int i = 0, m = n(12); i < m; i++) {
					Stem s = stem(rand(1, 1.55), .3, .35, rgb(.56, .6, .3));
					List<V> head = arc(s.tip, s.a, .45, rand(.24, .36), 1.5, 8);
					for (double tw : new double[] {0, 1.05, 2.1})
						ribbon(PLUME, head, t -> .11 * (.45 + Math.sin(3.14 * t) * .65), rgb(.82, .8, .45), s.flex, s.flex + .25, tw);
				}
			}
			case 4 -> { // switchgrass
				leaves(55, 1.1, .045, .45, .9, rgb(.38, .56, .3));
				for (int i = 0, m = n(9); i < m; i++) {
					Stem s = stem(rand(1.3, 1.85), .25, .2, rgb(.6, .55, .34));
					for (int k = 0; k < 9; k++) {
						double lean = rand(.7, 1.3), len = rand(.18, .36);
						List<V> br = arc(s.p.get(5 + k % 4), k * 2.4, lean, len, .7, 4);
						ribbon(STEM, br, t -> .008, rgb(.62, .5, .34), s.flex, s.flex + .2, k);
						ribbon(SEED, arc(br.get(4), k, .2, .11, .4, 4), t -> .07, rgb(.95, .68, .5), s.flex + .1, s.flex + .25, k);
					}
				}
			}
			case 5 -> { // wild oats
				leaves(36, .85, .045, .5, 1.2, rgb(.46, .62, .3));
				for (int i = 0, m = n(13); i < m; i++) {
					Stem s = stem(rand(1.15, 1.7), .25, .35, rgb(.72, .68, .38));
					for (int k = 0; k < 7; k++) {
						V at = s.p.get(5 + k % 4);
						V end = at.add(Math.cos(k * 2.4) * .11, rand(-.02, .08), Math.sin(k * 2.4) * .11);
						ribbon(STEM, List.of(at, end), t -> .007, rgb(.72, .66, .4), s.flex, s.flex + .25, k);
						for (double tw : new double[] {0, 1.57})
							ribbon(SEED, List.of(end, end.add(0, -.15, 0)), t -> .075, rgb(1, .88, .52), s.flex + .25, s.flex + .35, tw);
					}
				}
			}
			case 6 -> { // cattail
				leaves(34, 1.5, .055, .3, .45, rgb(.34, .55, .26));
				for (int i = 0, m = Math.max(1, n(7)); i < m; i++) {
					Stem s = stem(rand(1.35, 1.95), .12, .06, rgb(.5, .6, .28));
					V d = s.tip.sub(s.p.get(7)).norm();
					ribbon(STEM, List.of(s.tip, s.tip.add(d.mul(.17))), t -> .014, rgb(.66, .56, .32), s.flex, s.flex, 0);
					for (double tw : new double[] {0, 1.05, 2.1})
						ribbon(CAT, List.of(s.tip.add(d.mul(-.27)), s.tip.add(d.mul(-.13)), s.tip), t -> .1, rgb(1, 1, 1), s.flex, s.flex, tw);
				}
			}
			case 7 -> { // bluegrass
				leaves(60, .42, .04, .5, .8, rgb(.32, .56, .22));
				for (int i = 0, m = n(6); i < m; i++) {
					Stem s = stem(rand(.42, .6), .25, .2, rgb(.5, .62, .3));
					for (int k = 0; k < 5; k++) {
						double lean = rand(.7, 1.2), len = rand(.06, .12);
						List<V> br = arc(s.p.get(5 + k % 4), k * 2.4, lean, len, .6, 4);
						ribbon(STEM, br, t -> .006, rgb(.56, .62, .32), s.flex, s.flex + .1, k);
						ribbon(SEED, arc(br.get(4), k, .3, .06, .5, 4), t -> .035, rgb(.85, .88, .55), s.flex + .05, s.flex + .1, k);
					}
				}
			}
			case 8 -> { // sheep fescue
				leaves(150, .45, .018, .85, .9, rgb(.42, .56, .34));
				for (int i = 0, m = n(9); i < m; i++) {
					Stem s = stem(rand(.45, .65), .4, .25, rgb(.68, .66, .46));
					for (double tw : new double[] {0, 1.57})
						ribbon(SEED, arc(s.tip, s.a, .3, .13, .4, 4), t -> .05, rgb(.95, .85, .58), s.flex, s.flex + .1, tw);
				}
			}
			case 9 -> { // crabgrass
				for (int i = 0, m = n(46); i < m; i++) {
					double a = rand(0, 6.28);
					V from = base();
					double lean = rand(1, 3.2), len = rand(.23, .51), dr = rand(.5, 1.4);
					ribbon(LEAF, arc(from, a, lean, len, dr, 6), t -> .085 * (1 - t * t * .85), rgb(.45, .64, .22), 0, .15, a);
				}
			}
			case 10 -> { // bunny tail
				leaves(34, .35, .035, .6, .9, rgb(.5, .64, .38));
				for (int i = 0, m = n(11); i < m; i++) {
					Stem s = stem(rand(.38, .65), .35, .2, rgb(.62, .66, .42));
					for (double tw : new double[] {0, 1.05, 2.1})
						ribbon(PLUME, arc(s.tip, s.a, .2, .13, .3, 4), t -> .1 * (.35 + Math.sin(3.14 * t) * .75), rgb(1, .95, .82), s.flex, s.flex + .1, tw);
				}
			}
			case 11 -> { // sedge
				leaves(55, .7, .032, .5, 1.5, rgb(.28, .48, .2));
				for (int i = 0, m = n(7); i < m; i++) {
					Stem s = stem(rand(.45, .65), .3, .15, rgb(.44, .56, .24));
					for (int k = 0; k < 3; k++)
						ribbon(CAT, arc(s.p.get(6 + k), k * 2.1, .6, .09, .2, 4), t -> .035 * (.5 + Math.sin(3.14 * t) * .6), rgb(.95, .9, .7),
							s.flex, s.flex + .05, k);
				}
			}
			case 12 -> { // ryegrass
				leaves(55, .45, .034, .55, 1, rgb(.3, .54, .2));
				for (int i = 0, m = n(10); i < m; i++) {
					Stem s = stem(rand(.45, .72), .3, .25, rgb(.5, .6, .28));
					for (int k = 0; k < 7; k++) {
						V at = s.p.get(2 + k);
						double a = s.a + (k % 2 != 0 ? 1.57 : -1.57);
						ribbon(SEED, List.of(at, at.add(Math.cos(a) * .025, .085, Math.sin(a) * .025)), t -> .035, rgb(.8, .85, .48),
							s.flex * k / 7, s.flex * k / 7 + .03, a);
					}
				}
			}
			case 13 -> { // quaking grass
				leaves(34, .3, .028, .6, .9, rgb(.36, .55, .25));
				for (int i = 0, m = n(8); i < m; i++) {
					Stem s = stem(rand(.45, .68), .3, .2, rgb(.56, .54, .34));
					for (int k = 0; k < 6; k++) {
						double lean = rand(.8, 1.5), len = rand(.08, .15);
						List<V> br = arc(s.p.get(5 + k % 4), k * 2.4, lean, len, 1.4, 4);
						V e = br.get(4);
						ribbon(STEM, br, t -> .005, rgb(.55, .44, .32), s.flex, s.flex + .15, k);
						for (double tw : new double[] {0, 1.57})
							ribbon(PLUME, List.of(e, e.add(0, -.035, 0), e.add(0, -.07, 0)), t -> .012 + Math.sin(3.14 * t) * .045,
								rgb(.88, .74, .56), s.flex + .2, s.flex + .2, tw);
					}
				}
			}
			// the simple style: one clump of tapered blades, short or tall
			case BLADES_SHORT -> leaves(48, .6, .07, .6, .9, rgb(.42, .62, .24));
			default -> leaves(56, 1.45, .085, .45, .9, rgb(.42, .62, .24));
		}
	}

	// ---- textures: premultiplied RGBA8, two styles (0 smooth, 1 pixel art) x three detail levels x five layers ----

	private static final int[][] PIXEL = {{16, 48}, {8, 24}, {4, 12}}, SMOOTH = {{96, 288}, {32, 96}, {12, 36}};

	/** Header of 6 x (offset in texels, width, height), then the layers of each set one after another. */
	static int[] textures() {
		int total = 18;
		for (int[][] set : new int[][][] {SMOOTH, PIXEL}) for (int[] s : set) total += s[0] * s[1] * LAYERS;
		int[] out = new int[total];
		int at = 18;
		for (int mode = 0; mode < 2; mode++) {
			for (int l = 0; l < 3; l++) {
				int[] s = (mode == 1 ? PIXEL : SMOOTH)[l];
				int h = (mode * 3 + l) * 3;
				out[h] = at;
				out[h + 1] = s[0];
				out[h + 2] = s[1];
				for (int layer = 0; layer < LAYERS; layer++) {
					new Canvas(s[0], s[1]).paint(layer).store(out, at);
					at += s[0] * s[1];
				}
			}
		}
		return out;
	}

	private interface Inside { boolean at(double x, double y); }

	/** A small software canvas in the lab's 96 x 288 drawing space, 3 x 3 samples per texel. */
	private static final class Canvas {
		final int w, h;
		final float[] px; // premultiplied r g b a
		boolean atop;
		private int seed;

		Canvas(int w, int h) {
			this.w = w;
			this.h = h;
			this.px = new float[w * h * 4];
		}

		private double r() {
			seed += 0x6D2B79F5;
			int t = (seed ^ seed >>> 15) * (1 | seed);
			t ^= t + (t ^ t >>> 7) * (61 | t);
			return ((t ^ t >>> 14) & 0xffffffffL) / 4294967296.0;
		}

		void fill(double x0, double y0, double x1, double y1, float[] col, Inside in) {
			double sx = 96.0 / w, sy = 288.0 / h;
			int ax = Math.max(0, (int) Math.floor(x0 / sx)), bx = Math.min(w - 1, (int) Math.floor(x1 / sx));
			int ay = Math.max(0, (int) Math.floor(y0 / sy)), by = Math.min(h - 1, (int) Math.floor(y1 / sy));
			for (int y = ay; y <= by; y++) {
				for (int x = ax; x <= bx; x++) {
					int hit = 0;
					for (int j = 0; j < 3; j++)
						for (int i = 0; i < 3; i++) if (in.at((x + (i + .5) / 3) * sx, (y + (j + .5) / 3) * sy)) hit++;
					if (hit == 0) continue;
					float cov = hit / 9f;
					int o = (y * w + x) * 4;
					float da = px[o + 3];
					float src = atop ? cov * da : cov;
					for (int c = 0; c < 3; c++) px[o + c] = col[c] * src + px[o + c] * (1 - cov);
					if (!atop) px[o + 3] = cov + da * (1 - cov);
				}
			}
		}

		void line(double x0, double y0, double cx, double cy, double x1, double y1, float[] col, double lw) {
			double half = Math.max(lw, w < 96 ? 96.0 / w : 1) / 2;
			int n = 16;
			double[] xs = new double[n + 1], ys = new double[n + 1];
			for (int i = 0; i <= n; i++) {
				double t = (double) i / n, u = 1 - t;
				xs[i] = u * u * x0 + 2 * u * t * cx + t * t * x1;
				ys[i] = u * u * y0 + 2 * u * t * cy + t * t * y1;
			}
			for (int i = 0; i < n; i++) {
				double ax = xs[i], ay = ys[i], dx = xs[i + 1] - ax, dy = ys[i + 1] - ay, len = Math.max(1e-9, dx * dx + dy * dy);
				fill(Math.min(ax, ax + dx) - half, Math.min(ay, ay + dy) - half, Math.max(ax, ax + dx) + half, Math.max(ay, ay + dy) + half, col,
					(x, y) -> {
						double t = Math.max(0, Math.min(1, ((x - ax) * dx + (y - ay) * dy) / len));
						double ex = x - ax - t * dx, ey = y - ay - t * dy;
						return ex * ex + ey * ey <= half * half;
					});
			}
		}

		static float[] hsl(double h, double s, double l) {
			s /= 100;
			l /= 100;
			double a = s * Math.min(l, 1 - l);
			float[] out = new float[3];
			int[] n = {0, 8, 4};
			for (int i = 0; i < 3; i++) {
				double k = (n[i] + h / 30) % 12;
				out[i] = (float) (l - a * Math.max(-1, Math.min(1, Math.min(k - 3, 9 - k))));
			}
			return out;
		}

		Canvas paint(int layer) {
			float[] white = {1, 1, 1};
			seed = new int[] {4, 4, 7, 5, 3}[layer] * 97;
			switch (layer) {
				case LEAF -> {
					// between the curves (12,288)-(8,130)-(48,0) and its mirror
					fill(0, 0, 96, 288, white, (x, y) -> {
						double lo = 0, hi = 1;
						for (int i = 0; i < 20; i++) {
							double t = (lo + hi) / 2, u = 1 - t;
							if (u * u * 288 + 2 * u * t * 130 > y) lo = t;
							else hi = t;
						}
						double t = lo, u = 1 - t, left = u * u * 12 + 2 * u * t * 8 + t * t * 48;
						return x >= left && x <= 96 - left;
					});
					atop = true;
					for (int i = 0; i < 14; i++) line(8 + i * 6, 288, 8 + i * 6, 140, 48, 0, hsl(0, 0, 70 + r() * 30), 4);
					line(48, 288, 48, 140, 48, 0, white, 8);
				}
				case SEED -> {
					line(48, 288, 44, 150, 48, 20, hsl(48, 35, 48), 5);
					for (int i = 0; i < 44; i++) {
						double y = 16 + i * 4.6, s = (i % 2 != 0 ? 1 : -1) * (8 + r() * 26 * Math.sin(.2 + i / 44.0 * 2.6));
						double hue = 44 + r() * 10;
						line(48, y + 18, 48 + s * .6, y + 8, 48 + s, y - 6, hsl(hue, 45, 45 + r() * 22), 3);
						float[] c = hsl(42, 50, 50 + r() * 22);
						double cx = 48 + s, cy = y - 8, co = Math.cos(s / 60), si = Math.sin(s / 60);
						fill(cx - 12, cy - 12, cx + 12, cy + 12, c, (x, yy) -> {
							double dx = (x - cx) * co + (yy - cy) * si, dy = -(x - cx) * si + (yy - cy) * co;
							return dx * dx / 25 + dy * dy / 121 <= 1;
						});
					}
				}
				case FEATHER -> {
					line(48, 288, 50, 150, 46, 4, hsl(50, 30, 60), 4);
					for (int i = 0; i < 80; i++) {
						double y = 270 - i * 3.2, s = (i % 2 != 0 ? 1 : -1) * (10 + r() * 34);
						double ey = y - 44 - r() * 20;
						line(48, y, 48 + s * .7, y - 14, 48 + s, ey, hsl(46, 32, 70 + r() * 22), 1.6);
					}
				}
				case CAT -> {
					line(48, 270, 48, 150, 48, 30, hsl(24, 55, 30), 46);
					for (int i = 0; i < 120; i++) {
						double x = 30 + r() * 36, y = 34 + r() * 230, hue = 22 + r() * 10;
						fill(x, y, x + 5, y + 7, hsl(hue, 50, 22 + r() * 22), (a, b) -> a >= x && a <= x + 5 && b >= y && b <= y + 7);
					}
				}
				default -> {
					for (int i = 0; i < 150; i++) {
						double y = 30 + r() * 230, half = 44 * Math.sin(Math.PI * (y / 290)), s = (r() * 2 - 1) * half;
						double ey = y + r() * 30 - 10, hue = 36 + r() * 12, sat = 30 + r() * 18;
						line(48, y + 25, 48 + s * .5, y - 5, 48 + s, ey, hsl(hue, sat, 72 + r() * 22), 2.2);
					}
				}
			}
			return this;
		}

		void store(int[] out, int at) {
			for (int i = 0; i < w * h; i++) {
				int o = i * 4;
				out[at + i] = byte8(px[o]) | byte8(px[o + 1]) << 8 | byte8(px[o + 2]) << 16 | byte8(px[o + 3]) << 24;
			}
		}
	}
}
