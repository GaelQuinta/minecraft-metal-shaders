// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Stained glass panes tint traced light as a block of the same glass does (mcopt.shade.ptgi.test.look.glassTint,
// GI_LOOK_GLASS_TINT_ONLY; GiGlassTint.java). The switch lives in Java: ShadeGiMaterials.writeGlass multiplies a pane's optical
// depth by the bar's inverse thickness, and nothing else changes, so with it off the cells, and so the frames, are today's
// by construction (LookGlass.java checks the Java rule against the shader's bar). This fixture checks what the switch does to
// the light: the cells are written here with today's pane density and with it scaled as GiGlassTint scales it, the scale
// taken from the pane geometry of transmission.h's own reference (7/16 to 9/16), not from the Java.
//
// A closed white room, the camera facing its white wall (+Z face at z = 7, the guides' plane). The only light is the sun,
// entering through a window of stained panes in the room's +X wall (cells x = 15, y 7-10, z 8-13, arms north and south) and
// landing on the white floor in front of the wall in view, which the sun never reaches itself. One bounce: what the wall
// receives is the floor patch's light alone, so per channel it is the clear window's times the transmission of the bar the
// sun crossed, exp2(-density x chord) with the chord 2/16 x |d| / d.x. The window's rows split at y = 9, which the sun maps
// onto the floor's cell edge x = 10 (the screen's centre), so a two-colour window puts its two colours on the two halves of
// the wall's bounce.
static void lookGlassTintTest(GiPixel *s, GiState *g, Enc *enc, id<MTLTexture> scene, id<MTLTexture> depth,
                              GiPixelParams p, GiCell *cells, GiParams *gp) {
	int n = gp->info[0];
	const float bar = 9.f/16 - 7.f/16, scale = 1 / bar; // the pane's bar across (transmission.h's paneChords) and its inverse
	// the sun: (5.5, 4, 0) normalised, so the ray from the floor (top y = 5) at x = 10 meets the bar's centre (x = 15.5) at y = 9
	simd_float3 sun = simd_normalize((simd_float3){5.5f, 4, 0});
	double chord = bar / sun.x;
	// transmission T of a block of each glass straight through (the author's shadow_tint_fs rule gives about these for the
	// vanilla red and blue dyes; black stained glass is neutral at about .27): the cell density is -log2(T) per block
	const simd_float3 red = {1, .04f, .04f}, blue = {.03f, .08f, 1}, neutral = {.27f, .27f, .27f};
	enum { CLEAR, RED, BLUE, TWO, NEUTRAL, CASES };
	const char *names[CASES] = {"clear", "red", "blue", "two", "neutral"};
	// writes the room, its window as the case and k says (k: the pane density's scale, 1 today, `scale` with the switch)
	void (^room)(int, float) = ^(int kind, float k) {
		memset(cells, 0, n*n*n*sizeof(*cells));
		for (int z = 0; z < n; z++) for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) {
			GiCell *c = cells + giIndex(x, y, z, n);
			c->sky[0] = 1;
			bool inside = x >= 5 && x <= 15 && y >= 4 && y <= 12 && z >= 6 && z <= 22;
			bool shell = inside && (x == 5 || x == 15 || y == 4 || y == 12 || z == 6 || z == 22);
			if (shell) { c->albedo[0] = c->albedo[1] = c->albedo[2] = .8f; c->albedo[3] = 1; }
			if (x == 15 && y >= 7 && y <= 10 && z >= 8 && z <= 13) {
				c->albedo[3] = 0; c->albedo[0] = c->albedo[1] = c->albedo[2] = 0;
				simd_float3 t = kind == RED || (kind == TWO && y >= 9) ? red : kind == BLUE || kind == TWO ? blue : neutral;
				if (kind == CLEAR) continue; // clear panes have no density: writeGlass leaves their cells empty
				for (int ch = 0; ch < 3; ch++) c->albedo[ch] = -log2f(t[ch]) * k;
				c->sky[2] = 3;  // a pane
				c->sky[3] = 12; // arms north and south
			}
		}
		publish(g, cells, gp);
	};
	p.sky = (simd_float4){0}; p.sun = (simd_float4){3,3,3,0}; p.lightDir = (simd_float4){sun.x,sun.y,sun.z,0};
	p.settings = (simd_float4){1,1,0,0}; p.environment = (simd_float4){0};
	const int w = (int)s->raw.width, h = (int)s->raw.height;
	enum { frames = 8 };
	// the wall's mean light per channel over its left quarter [0], right quarter [1] and the whole view [2], on fixed seeds
	typedef struct { double c[3][3]; } Wall;
	Wall (^run)(int, float, uint32_t) = ^Wall(int kind, float k, uint32_t bounces) {
		room(kind, k);
		Wall out = {{{0}}};
		GiPixelParams q = p;
		q.control = (simd_uint4){8, bounces, 9300, 1};
		double count[3] = {0};
		for (int f = 0; f < frames; f++) {
			q.control.z++;
			check(mc_gipixel_resolve(s,g,enc,scene,depth,&q) == 1, "glass tint paths");
			float *raw = pixels(enc, s->raw);
			for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
				int part = x < w/4 ? 0 : x >= 3*w/4 ? 1 : -1;
				for (int ch = 0; ch < 3; ch++) {
					double v = raw[4*(x + y*w) + ch];
					if (part >= 0) out.c[part][ch] += v;
					out.c[2][ch] += v;
				}
				if (part >= 0) count[part]++;
				count[2]++;
			}
			free(raw);
		}
		for (int i = 0; i < 3; i++) for (int ch = 0; ch < 3; ch++) out.c[i][ch] /= count[i];
		return out;
	};
	Wall clear = run(CLEAR, 1, 1);
	printf("LOOK_GLASS_TINT clear window: wall rgb %.5f %.5f %.5f\n", clear.c[2][0], clear.c[2][1], clear.c[2][2]);
	check(clear.c[2][0] > 1e-3, "the sun through the clear window lights the wall by the floor's bounce");
	Wall got[CASES][2];
	for (int kind = RED; kind < CASES; kind++) for (int on = 0; on < 2; on++) {
		got[kind][on] = run(kind, on ? scale : 1, 1);
		Wall *v = &got[kind][on];
		printf("LOOK_GLASS_TINT %s %s: wall rgb %.5f %.5f %.5f (of the clear window's %.4f %.4f %.4f), left quarter g/r %.3f b/r %.3f, right quarter g/r %.3f b/r %.3f\n",
			names[kind], on ? "glassTint" : "off", v->c[2][0], v->c[2][1], v->c[2][2],
			v->c[2][0]/clear.c[2][0], v->c[2][1]/clear.c[2][1], v->c[2][2]/clear.c[2][2],
			v->c[0][1]/v->c[0][0], v->c[0][2]/v->c[0][0], v->c[1][1]/v->c[1][0], v->c[1][2]/v->c[1][0]);
		for (int ch = 0; ch < 3; ch++) {
			// energy: glass only removes light, and the switch only removes more
			check(v->c[2][ch] <= clear.c[2][ch] * (1 + 1e-4) + 1e-7, "light through stained panes never exceeds the clear window's");
			if (on) check(v->c[2][ch] <= got[kind][0].c[2][ch] * (1 + 1e-4) + 1e-7, "the switch only removes light");
		}
		if (kind == TWO) continue;
		// one colour: the wall takes exactly the bar's transmission per channel (straight through, T to the scaled chord)
		simd_float3 t = kind == RED ? red : kind == BLUE ? blue : neutral;
		for (int ch = 0; ch < 3; ch++) {
			double expected = exp2(log2(t[ch]) * chord * (on ? scale : 1)), ratio = v->c[2][ch] / clear.c[2][ch];
			printf("LOOK_GLASS_TINT %s %s channel=%d wall/clear=%.5f expected=%.5f\n", names[kind], on ? "glassTint" : "off", ch, ratio, expected);
			check(fabs(ratio - expected) < .002 + .01 * expected, "the floor's bounce carries the pane's transmission, channel by channel");
		}
	}
	// the switch's point: straight through, a pane tints as a block of its glass does (T to |d| / d.x, the same chord a block gives)
	for (int kind = RED; kind <= BLUE; kind++) {
		simd_float3 t = kind == RED ? red : blue;
		Wall *v = &got[kind][1];
		double gr = (v->c[2][1]/clear.c[2][1]) / (v->c[2][0]/clear.c[2][0]), br = (v->c[2][2]/clear.c[2][2]) / (v->c[2][0]/clear.c[2][0]);
		double egr = pow(t[1]/t[0], 1/sun.x), ebr = pow(t[2]/t[0], 1/sun.x);
		printf("LOOK_GLASS_TINT %s hue on the wall (channel ratios over the clear window's): g/r %.4f b/r %.4f, a block of the glass along the sun %.4f %.4f\n",
			names[kind], gr, br, egr, ebr);
		check(fabs(gr - egr) < .002 + .02 * egr && fabs(br - ebr) < .002 + .02 * ebr, "with the switch a pane gives the hue a block of its glass gives");
	}
	// neutral glass stays neutral: every channel scaled alike, with and without the switch
	for (int on = 0; on < 2; on++) {
		Wall *v = &got[NEUTRAL][on];
		double r = v->c[2][0]/clear.c[2][0], gg = v->c[2][1]/clear.c[2][1], b = v->c[2][2]/clear.c[2][2];
		check(fabs(gg/r - 1) < 1e-3 && fabs(b/r - 1) < 1e-3, "neutral stained panes keep the bounce's hue");
	}
	// two colours: the wall's half beside the red patch is red, the half beside the blue patch blue
	{
		Wall *v = &got[TWO][1];
		double leftRed = v->c[0][0] / (v->c[0][1] + v->c[0][2] + 1e-12), rightBlue = v->c[1][2] / (v->c[1][0] + v->c[1][1] + 1e-12);
		double leftRedOff = got[TWO][0].c[0][0] / (got[TWO][0].c[0][1] + got[TWO][0].c[0][2] + 1e-12);
		double rightBlueOff = got[TWO][0].c[1][2] / (got[TWO][0].c[1][0] + got[TWO][0].c[1][1] + 1e-12);
		printf("LOOK_GLASS_TINT two colours: left quarter red/(g+b) %.3f (off %.3f), right quarter blue/(r+g) %.3f (off %.3f)\n",
			leftRed, leftRedOff, rightBlue, rightBlueOff);
		check(v->c[0][0] > v->c[0][2] && v->c[1][2] > v->c[1][0], "each half of the wall takes the colour of the patch beside it");
		check(leftRed > leftRedOff && rightBlue > rightBlueOff, "the switch deepens both colours");
	}
	// two bounces (the ceiling and walls relay the patch): still never more light than the clear window
	{
		Wall c2 = run(CLEAR, 1, 2), off2 = run(TWO, 1, 2), on2 = run(TWO, scale, 2);
		printf("LOOK_GLASS_TINT two colours, two bounces: wall rgb clear %.5f %.5f %.5f, off %.5f %.5f %.5f, glassTint %.5f %.5f %.5f\n",
			c2.c[2][0], c2.c[2][1], c2.c[2][2], off2.c[2][0], off2.c[2][1], off2.c[2][2], on2.c[2][0], on2.c[2][1], on2.c[2][2]);
		for (int ch = 0; ch < 3; ch++)
			check(on2.c[2][ch] <= off2.c[2][ch] * (1 + 1e-4) + 1e-7 && off2.c[2][ch] <= c2.c[2][ch] * (1 + 1e-4) + 1e-7,
				"over two bounces the switch only removes light");
	}
}
