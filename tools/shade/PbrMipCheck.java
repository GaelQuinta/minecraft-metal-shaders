// Copyright 2026 mcopt-shade contributors. Apache-2.0. https://www.apache.org/licenses/LICENSE-2.0
// Local regression checks against the actual compiled ShadePbr implementation.
package mcopt.metal.shade;

import java.util.Arrays;

public final class PbrMipCheck {
	private static int checks;

	static void check(boolean ok, String msg) {
		if (!ok) throw new AssertionError(msg);
		checks++;
	}

	public static void main(String[] args) {
		int flat = 0xffff8080;
		check(ShadePbr.mip(new int[] {flat,flat,flat,flat},2,2,true)[0]==flat,"neutral normal changed");
		check(ShadePbr.mip(new int[] {0,0,0,0},2,2,false)[0]==0,"unlit texels gained emission/F0");
		int e = ShadePbr.mip(new int[] {0xfe000000,0,0,0},2,2,false)[0]>>>24;
		check(e==64,"emission must average in linear space, without the 255 sentinel");
		int metal = ShadePbr.mip(new int[] {0x0000e600,0,0,0},2,2,false)[0];
		check(((metal>>>8)&255)==230,"conductor ID averaged into dielectric F0");
		int p = ShadePbr.mip(new int[] {0xffff80ff,flat,flat,flat},2,2,true)[0];
		double x=(p&255)/127.5-1,y=((p>>>8)&255)/127.5-1;
		check(x*x+y*y<=1.001,"normal mip left unit hemisphere");
		check(ShadePbr.mip(new int[] {flat},1,1,true)[0]==flat,"1x1 mip changed");

		String key = "mcopt.shade.pbr.toksvig";
		String saved = System.clearProperty(key);
		try {
			int[] spec = {0xfe11e6ff, 0x002211ff, 0x003322ff, 0x004433ff};
			int box = ShadePbr.mip(spec, 2, 2, false)[0];
			check(firstMip(spec, new int[] {flat,flat,flat,flat}) == box, "flat normals changed smoothness");
			// X = +/-0.6 with constant Y gives L = 0.8 and sigma² = 0.25.
			int[] normals = {0xffff8033, 0xffff80cc, 0xffff8033, 0xffff80cc};
			int filtered = firstMip(spec, normals);
			check((filtered & 255) == 75, "diverging normals should reduce smoothness from 255 to 75");
			check((filtered & ~255) == (box & ~255), "Toksvig changed G/B/A");
			check(firstMip(spec, null) == box, "unpaired specular mip changed");

			int[] ramp = new int[256];
			float[] mean = new float[3 * ramp.length];
			for (int i = 0; i < ramp.length; i++) {
				ramp[i] = i;
				mean[3*i+2] = 0.99f;
			}
			ShadePbr.toksvig(ramp, mean);
			boolean raised = false;
			for (int i = 0; i < ramp.length; i++) raised |= (ramp[i] & 255) > i;
			check(!raised, "Toksvig raised smoothness");

			// All four 2x2 blocks have the same mean. Mip 2 must keep its length and apply
			// the variance just once to the unadjusted box average R = 128.
			int[] stripes = new int[16], varied = new int[16];
			for (int i = 0; i < 16; i++) {
				stripes[i] = normals[i % 4];
				varied[i] = (i % 2) * 255;
			}
			ShadePbr.MipChain chain = new ShadePbr.MipChain(varied.clone(), false, stripes);
			check(Arrays.equals(chain.next(4, 4, true), varied), "level 0 changed");
			chain.next(2, 2, true);
			check(chain.next(1, 1, false)[0] == 64, "mip 2 lost or double-counted normal variance");

			System.setProperty(key, "false");
			check(firstMip(spec, normals) == box, "disabled Toksvig changed the box mip");
		} finally {
			if (saved == null) System.clearProperty(key);
			else System.setProperty(key, saved);
		}
		System.out.println("PBR mip invariants: " + checks + " checks passed");
		builtin();
	}

	private static int firstMip(int[] spec, int[] normals) {
		ShadePbr.MipChain chain = new ShadePbr.MipChain(spec, false, normals);
		chain.next(2, 2, true);
		return chain.next(1, 1, false)[0];
	}

	// the built-in materials' specular maps (BuiltinSpecular): game-free, as ShadePbr bakes them
	static void builtin() {
		int before = checks;
		var S = ShadeGiSurfaces.Surface.class.getEnumConstants();
		java.util.Map<String, ShadeGiSurfaces.Surface> by = new java.util.HashMap<>();
		for (var x : S) by.put(x.name(), x);
		check(BuiltinSpecular.green(by.get("IRON")) == 230 && BuiltinSpecular.green(by.get("GOLD")) == 231
			&& BuiltinSpecular.green(by.get("COPPER")) == 234, "iron, gold and copper must carry labPBR's hard-coded metal ids");
		check(BuiltinSpecular.green(by.get("NETHERITE")) == 255, "a metal without an id must be an albedo conductor (255)");
		check(BuiltinSpecular.green(by.get("QUARTZ")) == 11 && BuiltinSpecular.green(by.get("DIAMOND")) == 43,
			"dielectric F0 must be linear x 255 (quartz .045, diamond .17)");
		for (String none : new String[] {"NONE", "WATER", "ICE", "GLASS", "TERRACOTTA", "CONCRETE", "MUD"})
			check(BuiltinSpecular.green(by.get(none)) == 0 && BuiltinSpecular.bake(new int[] {0xff808080}, by.get(none)) == null,
				none + " must get no built-in map (translucent, or matte in the mod)");
		// a flat sprite: every texel at the class' smoothness, its F0 and its porosity, no emission
		int grey = 0xff808080;
		var q = by.get("QUARTZ");
		int[] flat = BuiltinSpecular.bake(new int[] {grey, grey, grey, grey}, q);
		int r0 = Math.round((1f - q.roughness) * 255f);
		for (int v : flat) check((v & 255) == r0 && ((v >>> 8) & 255) == 11 && ((v >>> 16) & 255) == BuiltinSpecular.POLISHED_POROSITY
			&& (v >>> 24) == 0, "a flat quartz sprite must be uniform: R " + r0 + ", G 11, B porosity, A 0 (got " + Integer.toHexString(v) + ")");
		// texture detail: a dark crack rougher by at most ROUGHER, a bright texel smoother by at most SMOOTHER; transparent: empty
		int[] mixed = BuiltinSpecular.bake(new int[] {0xff000000 | 0x101010, 0xffffffff, grey, 0x00ffffff}, q);
		int crack = mixed[0] & 255, shine = mixed[1] & 255;
		check(crack < r0 && crack >= Math.round((1f - q.roughness - BuiltinSpecular.ROUGHER) * 255f) - 1, "a dark crack must be rougher, by at most ROUGHER");
		check(shine > r0 && shine <= Math.round((1f - q.roughness + BuiltinSpecular.SMOOTHER) * 255f) + 1, "a bright texel must be smoother, by at most SMOOTHER");
		check(mixed[3] == BuiltinSpecular.EMPTY, "a transparent texel must hold the empty material");
		check(BuiltinSpecular.bake(new int[] {0x00ffffff}, q) == null, "a sprite with no opaque texel gets no map");
		// metals never soak (B 0), and their id survives the sprite-local mips
		int[] iron = BuiltinSpecular.bake(new int[] {grey, grey, grey, grey}, by.get("IRON"));
		check(((iron[0] >>> 16) & 255) == 0, "a metal's porosity must be 0");
		check(((ShadePbr.mip(iron, 2, 2, false)[0] >>> 8) & 255) == 230, "the iron id must survive the mips");
		System.out.println("Built-in materials: " + (checks - before) + " checks passed");
	}
}
