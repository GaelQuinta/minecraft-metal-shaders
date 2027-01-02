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

import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * M3 (bible E17): the game's entity, item, moving-block and particle pipelines lit by the shade lighting model in the HDR
 * world target. Their HDR variants (MetalPipeline.variant through ShadeMsl's format adapter) get the game's own SPIRV-Cross
 * stages patched (shade_entity.metal has the shading):
 * <ul>
 * <li>vertex: four more outputs (locn 12-15): camera-relative world position (the expression the game projects), world
 * normal (0 without a Normal attribute), the raw vertex colour (no cardinal light, no lightmap) and the lightmap
 * coordinates / 240;</li>
 * <li>fragment: the same four inputs, the shade globals (buffers 16-19, shadow map and sky LUT at textures 16/17) and
 * {@code [[position]]} / {@code [[front_facing]]} appended to the entry, and before its return the colour replaced by
 * shadeEntityShade (the game's alpha, cutout discard and dissolve are kept).</li>
 * </ul>
 * Only pipelines named in {@link #PIPELINES} whose stages have the expected shape are patched; a fragment is patched only
 * if the same variant's vertex stage was (MetalPipeline.variant adapts the vertex first, on the same thread), so the stage
 * interfaces always match. Everything else keeps the M2 path (ShadeMsl.hdrFragment: vanilla lighting converted to scene-linear). Glint,
 * emissive (eyes, energy swirl), text, lines and the vanilla blob shadow are left alone. mcopt.shade.entities=false turns it
 * off.
 */
public final class ShadeEntity {
	/** mcopt.shade.entities (default true; needs the HDR target). */
	public static final boolean ON = ShadeConfig.HDR && ShadeConfig.flag("mcopt.shade.entities", true);

	/**
	 * mcopt.shade.handLight (default true): the first-person hand and held items lit the same way (ShadePost redirects the
	 * "Item in hand" pass through variants tagged {@link #HAND_FORMAT}: RGBA8 like the main target, shaded in HDR and
	 * tone-mapped in the fragment, no fog).
	 */
	public static final boolean HAND = ON && ShadeConfig.flag("mcopt.shade.handLight", true);
	/** mcopt.shade.entityPbr (default false, read at startup): labPBR _n / _s and _e maps on mobs, items and the hand. */
	public static final boolean PBR = ON && ShadeConfig.flag("mcopt.shade.entityPbr", false);
	/** Scene-linear gain of the eye and energy layers (mcopt.shade.entityPbr.eyes, 1 = as the game draws them). */
	static final float EYES = PBR ? Live.f("mcopt.shade.entityPbr.eyes", 2.5f, 1f, 8f) : 1f;

	/** Whether this pipeline's Sampler0 needs its companion maps bound (MetalRenderPass). */
	static boolean wantsMaps(String name) {
		if (!PBR) return false;
		Integer kind = PIPELINES.get(name);
		return kind != null && kind != 2;
	}

	/** Companion maps only on the same redirected targets that can receive an entity fragment. */
	public static boolean wantsMaps(String name, int @Nullable [] formats) {
		return formats != null && wantsMaps(name)
			&& (ShadeMsl.handTarget(formats) || ShadeMsl.handSceneTarget(formats) || ShadeMsl.hdrTarget(formats));
	}

	/** The unlit glowing layers (spider, enderman eyes, charged creeper...): brighter, so that they glow and bloom. */
	static String glow(String name, String hdr) {
		if (!PBR || !(name.contains("eyes") || name.contains("emissive") || name.contains("energy_swirl"))) return hdr;
		return hdr.replaceFirst("(out\\.(\\w+) = shadeLdrToHdr\\(out\\.\\w+, mcoptShadeLook\\);)", "$1 out.$2.rgb *= " + EYES + ";");
	}

	/** The hand's redirect format: RGBA8Unorm with variant tag 1 (MetalHooks.TAG_SHIFT). */
	private static final int HAND_TAG = 1 << mcopt.metal.MetalHooks.TAG_SHIFT;
	public static final int HAND_FORMAT = ShadeRender.RGBA8 | HAND_TAG;
	/**
	 * mcopt.shade.handInScene (live; unset, see handAuto): the "Item in hand" pass draws into the HDR image after TAA
	 * and before bloom and the tone map (ShadePost.handRedirect), through variants tagged {@link #HAND_SCENE_FORMAT}: the same
	 * hand lighting, its radiance left pre-exposed like the world's (shade_entity.metal MCOPT_HAND_SCENE).
	 */
	public static final String SCENE_KEY = "mcopt.shade.handInScene";
	/** Startup prewarm hint. The resolved scene may change format after motion blur, DoF, gameplay effects or a filter. */
	public static final int HAND_SCENE_FORMAT = handSceneFormat(ShadeConfig.HDR_FORMAT);

	static int handSceneFormat(int format) {
		return format == ShadeRender.RGBA16F || format == ShadeRender.RG11B10F ? format | HAND_TAG : 0;
	}

	/** Whether the hand goes into the HDR scene this frame: the key as set, read live, else {@link #handAuto}. */
	public static boolean inScene() {
		return HAND && Live.b(SCENE_KEY, handAuto());
	}

	/**
	 * The default of mcopt.shade.handInScene and mcopt.shade.handGlow (ShadeHandGlow.on) while the player has set neither, and
	 * of their rows: on while path tracing is on at its Balanced preset or higher, off otherwise. A "true" or "false" from the
	 * config or the row always wins. New looks start off; these follow path tracing instead, itself an opt-in, so a default
	 * install is unchanged. For plain off, return false here.
	 * The level is the preset chosen on path tracing's page (ShadeGiQuality.level; "Same as shaders" resolves by the shader
	 * preset, fixed for the run), not what the frame budget lowers in play, so the hand does not switch with the budget.
	 * "None" (every setting by hand) counts as below Balanced.
	 */
	static boolean handAuto() {
		if (!ShadeExperimental.PTGI) return false;
		try {
			return ShadePathGi.enabled() && ShadeGiQuality.level() >= GiBudget.BALANCED;
		} catch (Throwable t) { // (a tool that loads the options without the game)
			return false;
		}
	}

	/** Patched pipelines: kind 0 entity (vertex normals), 1 moving block (flat normal), 2 particle. */
	static final Map<String, Integer> PIPELINES = withPbrPipelines(Map.ofEntries(
		// (26.4 names: "entity_" / "block_" / "item_" / "particles_" + the variant; the offset-forward and z-offset entity pipelines and
		// armor_translucent are gone, the wolf armour's cracks are a variant of their own)
		Map.entry("minecraft:pipeline/entity_solid", 0),
		Map.entry("minecraft:pipeline/entity_cutout", 0), Map.entry("minecraft:pipeline/entity_cutout_cull", 0),
		Map.entry("minecraft:pipeline/entity_cutout_dissolve", 0), Map.entry("minecraft:pipeline/entity_wolf_armor_cracks", 0),
		Map.entry("minecraft:pipeline/entity_translucent", 0), Map.entry("minecraft:pipeline/entity_translucent_cull", 0),
		Map.entry("minecraft:pipeline/entity_armor_cutout_no_cull", 0), Map.entry("minecraft:pipeline/entity_armor_decal_cutout_no_cull", 0),
		Map.entry("minecraft:pipeline/entity_banner_pattern", 0),
		Map.entry("minecraft:pipeline/item_cutout", 0), Map.entry("minecraft:pipeline/item_translucent", 0),
		Map.entry("minecraft:pipeline/block_solid", 1), Map.entry("minecraft:pipeline/block_cutout", 1), Map.entry("minecraft:pipeline/block_translucent", 1),
		Map.entry("minecraft:pipeline/particles_opaque", 2), Map.entry("minecraft:pipeline/particles_translucent", 2)));

	private static Map<String, Integer> withPbrPipelines(Map<String, Integer> base) {
		if (!PBR) return base;
		var pipelines = new java.util.HashMap<>(base);
		// Combined armour and item glint (26.4 name). Shoulder Surfing also fades armour near the camera.
		pipelines.put("minecraft:pipeline/entity_armor_cutout_no_cull_glint", 0);
		pipelines.put("minecraft:pipeline/entity_solid_glint", 0);
		pipelines.put("minecraft:pipeline/item_translucent_glint", 0);
		pipelines.put("shouldersurfing:pipeline/armor_translucent_no_cull", 0);
		pipelines.put("shouldersurfing:pipeline/armor_translucent_no_cull_glint", 0);
		return Map.copyOf(pipelines);
	}

	/**
	 * Whether the variant being built on this thread had its vertex stage patched (MetalPipeline.variant adapts the vertex,
	 * then the fragment, on one thread): the fragment is patched only then. Per variant, not per pipeline name: MC 26.3 has
	 * three pipelines named item_cutout (plain, glint, glint special), and a resource pack can change one stage.
	 */
	private static final ThreadLocal<boolean[]> VERTEX_LIT = ThreadLocal.withInitial(() -> new boolean[1]);
	private static final Set<String> LOGGED = ConcurrentHashMap.newKeySet();
	private static volatile @Nullable String library, receiverLibrary;
	private static final String GI_SOURCE = ShadeMsl.GI_DEFINE + "#define MCOPT_GI_ENTITY\n";
	/** A blended layer's guides: GI_SOURCE plus this marker (see {@link #blendedReceiver}). */
	private static final String GI_BLEND_SOURCE = GI_SOURCE + "// mcopt: blended GI guides\n";
	/** A particle stage in the traced world pass (mcopt.shade.ptgi.test.translucents): no guides, the light volume at texture 38. */
	private static final String PARTICLE_GI_SOURCE = ShadeMsl.GI_DEFINE + "#define MCOPT_GI_PARTICLE\n";

	/** True only for adapted fragment sources with actual GI outputs. Fallback and glint variants can share a pipeline name. */
	public static boolean writesGiGuides(String source) { return source.startsWith(GI_SOURCE); }

	/** A source from {@link #blendedReceiver}: it writes the guides through a blended, depth-read-only pipeline. */
	public static boolean blendsGiGuides(String source) { return source.startsWith(GI_BLEND_SOURCE); }

	private static boolean opaqueReceiver(String name) {
		return switch (name) {
			case "minecraft:pipeline/entity_solid", "minecraft:pipeline/entity_solid_offset_forward",
				"minecraft:pipeline/entity_cutout", "minecraft:pipeline/entity_cutout_cull", "minecraft:pipeline/entity_cutout_z_offset",
				"minecraft:pipeline/entity_cutout_dissolve", "minecraft:pipeline/armor_cutout_no_cull",
				"minecraft:pipeline/armor_cutout_no_cull_glint", "minecraft:pipeline/entity_solid_glint",
				"minecraft:pipeline/item_cutout", "minecraft:pipeline/solid_block", "minecraft:pipeline/cutout_block",
				// (the same pipelines under the game's later names; none of these exists in 26.3)
				"minecraft:pipeline/entity_armor_cutout_no_cull", "minecraft:pipeline/block_solid", "minecraft:pipeline/block_cutout" -> true;
			default -> false;
		};
	}

	/**
	 * Translucent layers drawn on an opaque receiver at its own depth (no depth write): a banner's or shield's dyed base and
	 * patterns over the flag, which the flag pass draws in near-white. The colour the player sees is theirs, but the guides
	 * kept the flag's albedo and replaced light, so the compose took the near-white flag's sky and block light away from the
	 * dyed colour (dark, oversaturated, the cloth detail gone). These blend their own guides over the flag's in the fragment
	 * (programmable blending), as their colour blends.
	 */
	private static boolean blendedReceiver(String name) {
		return name.equals("minecraft:pipeline/banner_pattern") || name.equals("minecraft:pipeline/entity_banner_pattern");
	}

	private static String receiverLibrary() {
		String l = receiverLibrary;
		if (l == null) receiverLibrary = l = ShadeMsl.prelude() + ShadeMsl.resource("ptgi_guides.metal") + "\n" + ShadeSelfLit.defines() + ShadeMsl.resource("shade_selflit.metal") + "\n"
			+ ShadeMsl.resource("shade_entity.metal") + "\n";
		return l;
	}

	private ShadeEntity() {
	}

	/** The shading library prepended to patched fragments: the shade prelude + shade_entity.metal. */
	static String library() {
		String l = library;
		if (l == null) library = l = ShadeMsl.prelude()
			+ (mcopt.metal.shade.light.DynLightMsl.COLOR ? "#define SHADE_COLOR_LIGHT\n" + ShadeMsl.resource("colorlight.metal") + "\n" : "")
			+ ShadeSelfLit.defines() + ShadeMsl.resource("shade_selflit.metal") + "\n" + entitySource() + "\n";
		return l;
	}

	/** Both raster and traced hands can read the previous frame. Captured world surfaces use receiverLibrary instead. */
	private static String entitySource() {
		return (PBR && ShadePbr.SSR ? ShadeMsl.resource("pbr_ssr.metal") + "\n" : "") + ShadeMsl.resource("shade_entity.metal");
	}

	private static final Pattern PROJECT = Pattern.compile("out\\.gl_Position = \\(_\\w+\\.ProjMat \\* _\\w+\\.ModelViewMat\\) \\* float4\\(([\\w.]+(?: \\+ _\\w+\\.ModelOffset)?), 1\\.0\\);");
	private static final String FLIP = "out.gl_Position.y = -(out.gl_Position.y);";
	private static final String VERTEX_ENTRY = "vertex main0_out main0(";
	private static final String FRAGMENT_ENTRY = "fragment main0_out main0(";
	private static final String OUT_MEMBERS = "    float3 mcoptPos [[user(locn12)]];\n    float3 mcoptNrm [[user(locn13)]];\n    float4 mcoptColor [[user(locn14)]];\n"
		+ "    float2 mcoptLight [[user(locn15)]];\n";

	/** The locations OUT_MEMBERS takes. */
	private static final Pattern TAKEN = Pattern.compile("user\\(locn1[2-5]\\)");

	private static @Nullable String struct(String msl, String name) {
		int a = msl.indexOf("struct " + name + "\n{");
		if (a < 0) return null;
		int b = msl.indexOf("};", a);
		return b < 0 ? null : msl.substring(a, b);
	}

	private static void log(String name, String why) {
		if (LOGGED.add(name + why)) System.out.println("[mcopt] shade: entity lighting skips " + name + " (" + why + ")");
	}

	/** The game's own glint lookup in a combined "item and glint" fragment, and its strength uniform. */
	private static final Pattern GLINT_SAMPLE = Pattern.compile("GlintSampler\\.sample\\(GlintSamplerSmplr, [\\w.]+\\)");
	private static final Pattern GLINT_ALPHA = Pattern.compile("\\b\\w+\\.GlintAlpha\\b");

	/** The HDR variant's vertex stage for pipelineName, patched, or null to keep msl as it is. */
	static @Nullable String vertex(String pipelineName, String msl) {
		if (!ON) return null;
		String v = vertexPatch(pipelineName, msl);
		VERTEX_LIT.get()[0] = v != null;
		return v;
	}

	/** A new variant starts (ShadeMsl.FORMAT_ADAPTER.vertex): no vertex stage patched yet. */
	static void beginVariant() {
		VERTEX_LIT.get()[0] = false;
	}

	static @Nullable String vertexPatch(String pipelineName, String msl) {
		if (!PIPELINES.containsKey(pipelineName)) return null;
		String in = struct(msl, "main0_in"), out = struct(msl, "main0_out");
		Matcher m = PROJECT.matcher(msl);
		if (in == null || out == null || !m.find() || !msl.contains(FLIP) || !msl.contains(VERTEX_ENTRY) || !out.contains("float4 gl_Position [[position]];")) {
			log(pipelineName, "vertex shape");
			return null;
		}
		// A resource pack's own stage (Wynncraft's server pack: outputs up to location 12 and 17) can use the locations of the four outputs added
		// here, and two members at one location do not compile. Such a stage also does its own colouring, which shadeEntityShade
		// would replace with texture x vertex colour: it keeps the pack's colour, converted to the HDR target (M2).
		if (TAKEN.matcher(out).find()) {
			log(pipelineName, "a resource pack's shader uses its outputs");
			return null;
		}
		if (!in.contains(" Color [[attribute(") || !in.contains(" UV2 [[attribute(")) {
			log(pipelineName, "no Color / UV2 attribute");
			return null;
		}
		String pos = m.group(1); // in.Position, pos or in.Position + _N.ModelOffset
		String nrm = in.contains(" Normal [[attribute(") ? "in.Normal" : "float3(0.0)";
		String patched = msl.replaceFirst(Pattern.quote("    float4 gl_Position [[position]];"), Matcher.quoteReplacement(OUT_MEMBERS + "    float4 gl_Position [[position]];"));
		// The self-lit mobs' marks (ShadeSelfLit: a tag in the sky coordinate's low nibble, the world's block light in the
		// block coordinate's) are for shadeEntityShade only: the game's own lightmap lookup and the dynamic lights' (which read
		// in.UV2 after this) get the coordinates without them, the renderer's levels, as if there were no mark.
		boolean strip = in.contains(" int2 UV2 [[attribute(");
		String raw = strip ? "mcoptUv2" : "in.UV2";
		if (strip) {
			int open = patched.indexOf('{', patched.indexOf(VERTEX_ENTRY));
			if (open < 0) {
				log(pipelineName, "vertex entry");
				return null;
			}
			patched = patched.substring(0, open + 1) + "\n    int2 mcoptUv2 = in.UV2;\n    if ((mcoptUv2.y & 15) != 0) in.UV2 = mcoptUv2 & int2(~15);"
				+ patched.substring(open + 1);
		}
		patched = patched.replace(FLIP, "out.mcoptPos = " + pos + ";\n    out.mcoptNrm = " + nrm + ";\n    out.mcoptColor = in.Color;\n"
			+ "    out.mcoptLight = float2(" + raw + ") * (1.0 / 240.0);\n    " + FLIP);
		return patched;
	}

	private static final Pattern DT_PARAM = Pattern.compile("constant DynamicTransforms& (\\w+) \\[\\[buffer\\(\\d+\\)\\]\\]");
	private static final Pattern FOG_PARAM = Pattern.compile("constant Fog& (\\w+) \\[\\[buffer\\(\\d+\\)\\]\\]");
	private static final Pattern FRONT = Pattern.compile("bool (\\w+) \\[\\[front_facing\\]\\]");
	private static final Pattern FRAG_COLOR = Pattern.compile("float4 (\\w+) \\[\\[color\\(0\\)\\]\\]");

	/** The HDR variant's fragment stage, patched, or null to take the M2 path (ShadeMsl.hdrFragment). */
	static @Nullable String fragment(String pipelineName, String msl, boolean hand, boolean capture) {
		boolean[] lit = VERTEX_LIT.get();
		if (!ON || !lit[0]) return null;
		lit[0] = false;
		if (capture && blendedReceiver(pipelineName)) return fragmentPatch(pipelineName, msl, hand, true, true);
		// Particles in the traced world pass: the variant that can read the translucent preview's light volume (shade_entity.metal
		// MCOPT_GI_PARTICLE), lit as before unless the frame has one.
		if (capture && !hand && PIPELINES.get(pipelineName) == 2) return fragmentPatch(pipelineName, msl, false, false, false, true);
		return fragmentPatch(pipelineName, msl, hand, capture && opaqueReceiver(pipelineName));
	}

	/** The hand's variant for the HDR scene (mcopt.shade.handInScene), patched, or null to take the M2 path. */
	static @Nullable String sceneHandFragment(String pipelineName, String msl) {
		boolean[] lit = VERTEX_LIT.get();
		if (!ON || !lit[0]) return null;
		lit[0] = false;
		return fragmentPatch(pipelineName, msl, true, false, false, false, true);
	}

	private static volatile @Nullable String handGiLibrary;

	/** The hand's library in the scene with path tracing: library() plus ptgi_guides.metal (the light volume's reader). */
	private static String handGiLibrary() {
		String l = handGiLibrary;
		if (l == null) handGiLibrary = l = ShadeMsl.prelude()
			+ (mcopt.metal.shade.light.DynLightMsl.COLOR ? "#define SHADE_COLOR_LIGHT\n" + ShadeMsl.resource("colorlight.metal") + "\n" : "")
			+ ShadeMsl.resource("ptgi_guides.metal") + "\n" + ShadeSelfLit.defines() + ShadeMsl.resource("shade_selflit.metal") + "\n"
			+ entitySource() + "\n";
		return l;
	}

	static @Nullable String fragmentPatch(String pipelineName, String msl) {
		return fragmentPatch(pipelineName, msl, false);
	}

	/** hand: the first-person hand's variant (display-referred output into RGBA8, no fog). */
	static @Nullable String fragmentPatch(String pipelineName, String msl, boolean hand) {
		return fragmentPatch(pipelineName, msl, hand, false);
	}

	static @Nullable String fragmentPatch(String pipelineName, String msl, boolean hand, boolean capture) {
		return fragmentPatch(pipelineName, msl, hand, capture, false);
	}

	/** blend: capture through programmable blending, for {@link #blendedReceiver} layers (needs capture). */
	static @Nullable String fragmentPatch(String pipelineName, String msl, boolean hand, boolean capture, boolean blend) {
		return fragmentPatch(pipelineName, msl, hand, capture, blend, false);
	}

	/** particleGi: a particle stage in the traced world pass, which also takes the light volume at texture 38. */
	static @Nullable String fragmentPatch(String pipelineName, String msl, boolean hand, boolean capture, boolean blend, boolean particleGi) {
		return fragmentPatch(pipelineName, msl, hand, capture, blend, particleGi, false);
	}

	/**
	 * handScene: the hand's variant in the HDR scene. With path tracing available (mcopt.shade.handInScene): it also takes the light
	 * volume at texture 38 (shade_entity.metal MCOPT_HAND_GI), read only while ShadeLook.handGlow.x carries bit 512.
	 */
	static @Nullable String fragmentPatch(String pipelineName, String msl, boolean hand, boolean capture, boolean blend, boolean particleGi,
		boolean handScene) {
		if (!PIPELINES.containsKey(pipelineName)) return null;
		hand |= handScene;
		boolean handGi = handScene && ShadeExperimental.PTGI;
		boolean volume = particleGi || handGi;
		boolean pbr = wantsMaps(pipelineName);
		blend &= capture;
		String in = struct(msl, "main0_in"), outS = struct(msl, "main0_out");
		Matcher dt = DT_PARAM.matcher(msl), fog = FOG_PARAM.matcher(msl), color = FRAG_COLOR.matcher(outS == null ? "" : outS);
		int sig = msl.indexOf(FRAGMENT_ENTRY);
		if (in == null || sig < 0 || !color.find() || !msl.contains("texture2d<float> Sampler0 [[texture(") || !in.contains(" texCoord0 [[user(")
			|| (!pbr && msl.contains("GlintSampler")) || msl.contains("[[position]]")) {
			log(pipelineName, "fragment shape");
			return null;
		}
		boolean hasDt = dt.find(sig), hasFog = fog.find(sig);
		// Combined glint: our lighting replaces the game's colour, so the glint has to be added back. A shader whose glint
		// lookup is not recognised is left alone, as before.
		String glintSample = null;
		if (pbr && msl.contains("GlintSampler")) {
			Matcher glint = GLINT_SAMPLE.matcher(msl);
			if (glint.find(sig)) glintSample = glint.group();
			else {
				// A helper may own the lookup. Only rebuild it when the entry has all its inputs.
				int brace = msl.indexOf('{', sig);
				String entry = brace < 0 ? "" : msl.substring(sig, brace);
				if (entry.contains("GlintSampler [[texture(") && entry.contains("GlintSamplerSmplr [[sampler(")
					&& in.contains(" texCoordGlint [[user(") && GLINT_ALPHA.matcher(msl).find(sig))
					glintSample = "GlintSampler.sample(GlintSamplerSmplr, in.texCoordGlint)";
				else {
					log(pipelineName, "glint shape");
					return null;
				}
			}
		}
		int open = sig + FRAGMENT_ENTRY.length() - 1, depth = 0, close = -1;
		for (int i = open; i < msl.length(); i++) {
			char c = msl.charAt(i);
			if (c == '(') depth++;
			else if (c == ')' && --depth == 0) {
				close = i;
				break;
			}
		}
		int ret = msl.lastIndexOf("return out;");
		if (close < 0 || ret < close) {
			log(pipelineName, "fragment entry");
			return null;
		}
		String member = color.group(1);
		Matcher fr = FRONT.matcher(msl.substring(sig, close));
		String front = fr.find() ? fr.group(1) : "mcoptFront";
		StringBuilder params = new StringBuilder();
		params.append(", constant ShadeFrame& mcoptSF [[buffer(16)]], constant ShadeLook& mcoptSL [[buffer(17)]], constant ShadeGpu& mcoptSG [[buffer(18)]]")
			.append(", constant ShadeResources& mcoptSR [[buffer(19)]], depth2d_array<float> mcoptShadow [[texture(16)]], sampler mcoptShadowCmp [[sampler(12)]]")
			.append(", texture2d<half> mcoptLut [[texture(17)]], sampler mcoptLutSmplr [[sampler(13)]], float4 mcoptFrag [[position]]");
		if (front.equals("mcoptFront")) params.append(", bool mcoptFront [[front_facing]]");
		if (blend) params.append(", half4 mcoptGiMaterialIn [[color(1)]], float mcoptGiDepthIn [[color(2)]], half4 mcoptGiReplacedIn [[color(3)]]");
		// M3 dynamic lights (shade_entity.metal SHADE_ENT_DL_PARAMS): the module's light list and irradiance volume
		if (mcopt.metal.shade.light.DynLightMsl.ON) params.append("\n#ifdef SHADE_DYNLIGHT\n, constant ShadeDynLights& mcoptDL [[buffer(24)]], "
			+ "texture3d<half> mcoptDLIrr [[texture(24)]], texture3d<half> mcoptDLDir [[texture(25)]]\n#endif\n");
		if (!hand && mcopt.metal.shade.light.DynLightMsl.COLOR)
			params.append(", constant ShadeColorLights& mcoptCL [[buffer(15)]], texture3d<float> mcoptCLFine [[texture(33)]], texture3d<float> mcoptCLOre [[texture(39)]]");
		int kind = hand ? 3 : PIPELINES.get(pipelineName);
		if (pbr) params.append(", texture2d<float> mcoptPbrN [[texture(40)]], texture2d<float> mcoptPbrS [[texture(41)]]")
			.append(", texture2d<float> mcoptPbrE [[texture(42)]], texture2d<float> mcoptPbrCfg [[texture(43)]]");
		if (volume) params.append(", texture3d<half> mcoptGiVolume [[texture(38)]]");
		String overlay = in.contains(" overlayColor [[user(") ? "in.overlayColor" : "float4(0.0, 0.0, 0.0, 1.0)";
		String modulator = hasDt ? dt.group(1) + ".ColorModulator" : "float4(1.0)";
		String fogV = hasFog ? "float4(" + fog.group(1) + ".FogEnvironmentalStart, " + fog.group(1) + ".FogEnvironmentalEnd, " + fog.group(1)
			+ ".FogRenderDistanceStart, " + fog.group(1) + ".FogRenderDistanceEnd)" : "float4(1e6, 1e6, 1e6, 1e6)";
		String shade = (capture ? "ShadeEntityGi gi = {};\n    " : "") + "out." + member + " = shadeEntityShade(out." + member + ", Sampler0.sample(Sampler0Smplr, in.texCoord0) * in.mcoptColor * " + modulator + ", "
			+ "float4(in.texCoord0, float(Sampler0.get_width()), float(Sampler0.get_height())), " // (shade_selflit.metal: the glow squid's look is per texel)
			+ overlay + ", in.mcoptPos, in.mcoptNrm, in.mcoptLight, " + front + ", mcoptFrag, " + kind + ", " + fogV
			+ ", mcoptLut, mcoptLutSmplr, mcoptShadow, mcoptShadowCmp, mcoptSF, mcoptSL, mcoptSG, mcoptSR SHADE_ENT_DL_ARGS SHADE_ENT_CL_ARGS SHADE_ENT_PBR_ARGS"
			+ (hand && pbr ? ", " + (hasDt ? dt.group(1) + ".ModelViewMat" : "float4x4(1.0)") : "") // (shade_entity.metal SHADE_ENT_HAND_PARAMS)
			+ (volume ? ", mcoptGiVolume" : "") + (capture ? ", gi" : "") + ");\n    ";
		if (glintSample != null) {
			Matcher ga = GLINT_ALPHA.matcher(msl);
			String g = "mcoptGlint";
			shade += "if (!shadeEntityVanilla(mcoptSF)) { float3 " + g + " = " + glintSample + ".rgb" + (ga.find(sig) ? " * " + ga.group() : "") + ";\n    " + g + " *= " + g + ";\n    "
				+ "out." + member + ".rgb += " + (hand && !handScene ? g : "shadeLdrToHdr(float4(" + g + ", 1.0), mcoptSL).rgb") + "; }\n    ";
		}
		if (blend) {
			// the layer's albedo and replaced light over the receiver's below, with its colour's blend (translucent: source alpha);
			// the receiver's normal, coverage and depth are kept. Only on the receiver this layer lies on (same depth, guided).
			shade += "out.mcoptGiMaterial = mcoptGiMaterialIn; out.mcoptGiDepth = mcoptGiDepthIn; out.mcoptGiReplaced = mcoptGiReplacedIn;\n    "
				+ "if (gi.replaced.a > 0.0h && mcoptGiReplacedIn.a > 0.0h && abs(mcoptGiDepthIn - gi.depth) < 1e-7) {\n    "
				+ "    half mcoptA = half(saturate(out." + member + ".a));\n    "
				+ "    out.mcoptGiMaterial.rgb = mix(mcoptGiMaterialIn.rgb, gi.material.rgb, mcoptA);\n    "
				+ "    out.mcoptGiReplaced.rgb = mix(mcoptGiReplacedIn.rgb, gi.replaced.rgb, mcoptA);\n    }\n    ";
		} else if (capture) shade += "out.mcoptGiMaterial = gi.material; out.mcoptGiDepth = gi.depth; out.mcoptGiReplaced = gi.replaced;\n    ";
		String patched = msl.substring(0, close) + params + msl.substring(close, ret) + shade + msl.substring(ret);
		// the four extra inputs, at the end of main0_in
		int inAt = patched.indexOf("struct main0_in\n{");
		int inEnd = patched.indexOf("};", inAt);
		patched = patched.substring(0, inEnd) + OUT_MEMBERS + patched.substring(inEnd);
		if (capture) {
			int end = patched.indexOf("};", patched.indexOf("struct main0_out\n{"));
			patched = patched.substring(0, end) + "    half4 mcoptGiMaterial [[color(1)]];\n    float mcoptGiDepth [[color(2)]];\n    half4 mcoptGiReplaced [[color(3)]];\n" + patched.substring(end);
		}
		// Keep the GI prefix first: MetalPipeline uses it to choose the guide write masks.
		String giDefines = handGi ? ShadeMsl.GI_DEFINE + "#define MCOPT_HAND_GI\n" : particleGi ? PARTICLE_GI_SOURCE
			: blend ? GI_BLEND_SOURCE : capture ? GI_SOURCE : "";
		String handDefines = handScene ? "#define MCOPT_HAND\n#define MCOPT_HAND_SCENE\n" : hand ? "#define MCOPT_HAND\n" : "";
		String pbrDefines = !pbr ? "" : "#define SHADE_ENT_PBR\n"
			+ (ShadePbr.SSR && !capture && (!hand || ShadePbr.SSR_HAND) ? "#define SHADE_PBR\n" + ShadePbr.ssrDefines(ShadeQuality.current().tier()) : "");
		String source = handGi ? handGiLibrary() : capture || particleGi ? receiverLibrary() : library();
		return giDefines + "#define MCOPT_HDR\n" + handDefines + pbrDefines + source + patched;
	}

}
