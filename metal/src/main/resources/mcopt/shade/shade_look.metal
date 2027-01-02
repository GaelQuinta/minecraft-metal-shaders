// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// M2: the art layer and the GPU-written state every shaded pipeline (and every pipeline drawn into the HDR world target)
// can read, plus the display transform ("Shade Filmic") and its inverse. Self-contained (only metal_stdlib): it is
// prepended to shade_common.metal, and on its own to the game's pipelines when they draw into the HDR target (their
// display-referred colours are converted to scene-linear there, see shadeLdrToHdr).
//
//   buffer(17)  constant ShadeLook&   CPU-written per frame (mcopt.metal.shade.ShadeLook packs this exact layout, 1488 B = ShadeLook.SIZE in every variant)
//   buffer(18)  ShadeGpu              GPU-written (auto-exposure); read by the next frame
//
// HDR CONVENTION (mcopt.shade.hdr=true): the world renders into an RGBA16Float target holding PRE-EXPOSED linear Rec.709
// radiance (scene radiance x ShadeGpu.exposure.x). The final pass (shade_post.metal) applies bloom, Purkinje, vignette and
// shadeDisplay(), writing sRGB into the game's RGBA8 main target before the hand and the GUI.
#ifndef MCOPT_SHADE_LOOK
#define MCOPT_SHADE_LOOK
#include <metal_stdlib>
using namespace metal;

struct ShadeLook {
	float4x4 viewProjNoJitter;     //   0  this frame's view-projection without TAA jitter (camera-relative world -> clip)
	float4x4 prevViewProjNoJitter; //  64  last frame's, re-based on this frame's camera (camera-relative world now -> last clip)
	float4x4 celestial;            // 128  rows: world dir -> star space (sun-fixed frame of the tilted sky; stars, Milky Way)
	float4x4 cloudShadowVP;        // 192  M3 clouds: camera-relative world -> cloud shadow map uv (xy), along the light onto the layer (shade_clouds.metal)
	float4 sunGeom;    // 256  x sun path tilt (rad), or the kept sun, packed, while user4.y > 0 (PackSun; water.metal shadeWaterKeptSun), y sun disc angular radius (rad), z moon disc radius (rad), w sun elevation (rad)
	float4 rainbow;    // 272  x bit 0 colours (0 legacy), bits 1..9 secondary loss / 511, 10..16 foot fade %, 17..23 cloud shadow %
	                   //      y strength over land (0 sky only), z near edge (blocks), w (glow squid) its animation's clock (s; shade_selflit.metal)
	float4 ambientArt; // 288  rgb ambient tint applied to the sky light, w ground-bounce strength
	float4 bounce;     // 304  rgb ground albedo for bounce light, w AO previous live fractions (2 x UNORM12, 0 without history)
	float4 grade0;     // 320  x EV bias, y saturation, z vibrance, w (1.1) the water's clarity (its absorption divided by it; was the unused scene contrast)
	float4 grade1;     // 336  rgb white-balance gain, w Purkinje strength
	float4 grade2;     // 352  rgb lift (display), w black floor phi
	float4 grade3;     // 368  rgb gain (display), w inset s_in
	float4 tonemap;    // 384  Lottes curve f(x) = x^a / (x^(a d) b + beta): x a, y d, z b, w beta (b, beta solved on the CPU)
	float4 output;     // 400  x peak P (1 = SDR), y paper white, z dither amplitude (LSB), w largest display value the inverse maps (LDR->HDR)
	float4 bloom;      // 416  x mix m, y octave spectrum exponent, z fog-glow k, w (FT2.11) moving water's look for the water module (mcopt.shade.water.falls; was the unused lens dirt)
	float4 fogR;       // 432  rgb haze extinction sigma (1/block, at the base height), w scale height (blocks)
	float4 fogM;       // 448  x mist sigma (1/block), y mist scale height, z mist base y (absolute), w mist albedo
	float4 fogMisc;    // 464  x haze base y (absolute), y border fog start fraction, z border fog radius (blocks, 0 = off), w evening glow (strength x its bell around the sun's elevation, made by ShadeLook)
	float4 vl;         // 480  (1.1) the water colour the player chose (ShadeSettings): rgb linear, as a biome water colour, w its weight (0 = the biome's own); was reserved for the volumetric light module, read by no shader
	float4 wet;        // 496  (M3 weather) x wetness, y puddles, z snow cover, w rain intensity (smoothed), all 0..1
	float4 wind;       // 512  (M3 weather) xy wind direction (unit, world xz), z rain slant (blocks per block of fall), w snowfall at the camera 0..1
	float4 clouds0;    // 528  M3 clouds: x cumulus base y, y top y (relative to the camera), z cloud shadow strength (0 off), w 1 = volumetric clouds on (vanilla's off)
	float4 clouds1;    // 544  M3 clouds: x 1 = the reflection dome holds clouds, y cirrus altitude (relative), zw reserved
	float4 waterShadow; // 560  M3.4 x the water surface's soft shadow radius (blocks, mcopt.shade.waterShadowSoft; 0 = M3.3's), y FT2 DH composite (0 bridge, 1 direct, 2 direct with TAA depth), z (FT2.8) the soft shadow's contact
	                    //       growth (blocks of radius per block of caster height; 0 = M3.4's fixed disc), w (FT2.10) the torch light's
	                    //       caustics on the bottom of water (mcopt.shade.water.torchCaustics; 0 = FT2.9's water)
	float4 water;      // 576  (M3.3 wet ground, mcopt.shade.wetAll; was reserved for the water module, unused by it) x 1 = wet-all look, y soaked film roughness, z vegetation's extra roughness, w film reflections' gate (weather_surface.metal)
	float4 waterAbs;   // 592  (M3.3 wet ground, look development) x extra darkening exponent of the film, y vegetation's film share, z texel height proxy strength, w rim band width
	float4 tintRect;   // 608  (M3 weather) the coloured-shadow casters in the near cascade's light clip space: xy min, zw max (none: min > max); written after the shadow pass (ShadeBindings.setShadowTint)
	float4 eye;        // 624  x (FT2.10) the cave air's glow: share of the minimum cave light (ShadeFrame.ambientBlock.w) it scatters, neutral
	                   //      grey (mcopt.shade.caveFog; 0 = toward black), y (FT2.10) the share of its surroundings in the reflections of water the
	                   //      sky doesn't light (mcopt.shade.water.caveSky), z (FT2.10) how far the reflections of
	                   //      water the sky doesn't light follow its ripples (mcopt.shade.water.caveRipples), w smoothed sky light at the eye 0..1
	float4 skyGoldH;   // 640  rgb golden-hour gain of the sky toward the horizon (sky LUT pass: sky, reflections, fog behind), w 0
	float4 skyGoldZ;   // 656  rgb the same toward the zenith (rose at sunset), w M3 evening rose hue weight (sky LUT)
	float4 night;      // 672  x star brightness, y Milky Way, z aurora (ShadeDims), w moon phase angle (rad, 0 = full)
	float4 ssr;        // 688  x 1 = ShadeResources.prevScene holds a finished frame (0: just allocated, undefined), y 1 = ShadeResources.prevDepth is its depth (TAAU), z 1 = ShadeResources.weatherNoise is baked (M3 weather), w 1 = ShadeResources.shadowTint holds casters this frame (M3 weather, written after the shadow pass; M3.3: 2 = only their rectangle, top-left at texel 0)
	float4 clock2;     // 704  (FT2.8, audit idx 78) x the sky's slow clock (s): real time like the water's, wrapped every 65536 s (the
	                   //      water's 4096-s wrap made the aurora and the End sky jump once every 68 min: their speeds aren't whole
	                   //      noise tiles per 4096 s), y (FT2.9) the sky light the air around the camera gets (shadeAirSky), z (FT2.9) 1 =
	                   //      mcopt.shade.caveAir (y follows the eye, no hard steps in the haze near the camera), w (FT2.10) the sunlight the air
	                   //      around the camera gets (shadeAirSun; 1 with mcopt.shade.caveAir.sun=false)
	float4 renderScale;// 720  TAAU dynamic resolution: x render scale (live / output), y texture mip bias (log2), zw live render size (px)
	float4 exposureCfg;// 736  x EV below the reference, y EV above it (bounds), z adapt-up tau (s), w adapt-down tau (s)
	float4 dimTint;    // 752  dimension fog (Overworld xyz: SSGI gain, AO exponent and block light share)
	float4 flash;      // 768  (M3 weather) xyz unit direction toward a lightning flash (camera-relative), w its light (radiance on a white surface, before exposure)
	float4 dt;         // 784  x frame dt (s), y time (s, wraps hourly), z cave look strength at the eye, w +1 morning / -1 evening
	int4 tier;         // 800  x tier (0 P .. 3 U), y feature bits (SHADE_FEATURE_*), z look preset (0 epic, 1 storybook, 2 natural, 3 fantasy, 4 realistic), w debug view
	float4 gradeIn[3];    // 816  xyz rows of the scene grade + inset matrix, w glow lichen atlas u0, v0, u1
	float4 gradeOut[3];   // 864  xyz rows of the outset matrix, w lanes: 0 glow lichen atlas v1, 1 and 2 the glow squid's look, three bytes each
	                      //      (1: body glow / 2, light points / 4, opacity; 0 = no squid look. 2: iridescence, pulse, wave; shade_selflit.metal)
	float4 gradeInInv[3]; // 912  inverse of gradeIn (xyz), w lanes: 0 gem sparkle phase, 1 gem sparkle sensitivity, 2 three bytes: the glow squid's
	                      //      magenta patches, the self-lit mobs' light / 4, the glow of the squid's outline
	float4 gradeOutInv[3];// 960  inverse of gradeOut (xyz), w lanes: 0 gem strength, 1 ore glow strength, 2 gem range
	float4 exposureRef;   // 1008 x reference exposure E_ref (CPU, linear), y metering share lambda, z metering key, w 1 = jump (no adaptation)
	// (1.1) the player's settings (ShadeLook.USER0..3, the settings screen; 1 = as released unless noted)
	float4 user0;         // 1024 x soft shadows' sun radius (rad), y vignette strength (0.12), z leaves' / plants' light through them, w glowing blocks
	float4 user1;         // 1040 x Distant Horizons' far water reflection strength, y bit 0 its screen-space part on / off, bits 1-6 the DH flags and 17-22 the seam views (ShadeLook.dhFlags, shadeDh), 8-16 the star bits, z foam, w refraction
	float4 user2;         // 1056 x the sun's glint on water, y beacon radiance multiplier, z (cand. 6) Distant Horizons' sea swell, w its mirrored share
	float4 user3;         // 1072 x Natural lighting daylight strength 0..2 (0 = Current, 1 = original Natural), y signed normal strength (negative flips Y), z specular, w emission (0 without PBR)
	float4 user4;         // 1088 (1.2.9) x 1 = the haze and mist over the sky too, up to the border fog's radius (mcopt.shade.skyHaze; shade_post.metal shadeHazeSkyEnd), y > 0 = Minecraft's own sun texture instead of the sky's disc, at this HDR gain (issue #67, mcopt.shade.sun=false, mcopt.shade.sunTexGain; celestial.fs.metal), z the border fog's clouds behind terrain: 0 late ramp, 1 from the fog's start, 2 late only toward a low sun (mcopt.shade.clouds.fogBlend), w the mist's sunlit part's multiple-scattering gain (mcopt.shade.mistSun, 1 = before; shadeHazeInscatterFrom)
	// (1.2.9 look pass, Look2.java; 0 / 1 with mcopt.shade.look2=false)
	float4 look2a;        // 1104 x the foliage sheen against the sun (shade_m2.metal shadeLit2: x sun colour x shadow x sky gate on plants, half on leaves), y the side faces' extra darkening, z the sheen's share of the plant's hue, w (candidate 4) the distance (blocks) past which the sheen and the side darkening are gone, faded from half of it (0 = everywhere)
	float4 look2b;        // 1120 rgb the sky's gain (sky_lut.metal: the sky, its reflections and the fog into it), w (candidate 8) the soft shadows' smallest penumbra radius in blocks (mcopt.shade.shadowMinBlur; shade_m2.metal shadeShadow2)
	// (fantasy style, Fantasy.java; 0 = the other styles' exact numbers) x the soft terminator's softness 0..1 (shade_m2.metal
	// shadeSunShape: 0 = max(N.L, 0)), y the violet fill the shaded side keeps (shadeLit2), z the block light's extra reach (its
	// F(b) curve mixed toward a broad falloff). w the weak placed-emitter strength for Cave look.
	float4 fantasy;        // 1136
	// (fantasy style, post) the display-space effects. x the scene grade's strength 0..1 (shadeSceneSplit: teal shadows, magenta
	// midtones, gold highlights, on the exposed radiance before the tone curve), y the shadow toe's multiplier on grade2.w (the
	// black floor phi: the darkest display value, lifted so blacks sit at a paint-like grey instead of black), z the bloom-vignette
	// coupling 0..1 (the vignette is spared where bloom is bright, so a glowing border keeps its glow), w the pastel sky 0..1
	// (the sky LUT's chroma pulled out toward a bright pale tint: a storybook's high, soft skies instead of a deep blue)
	float4 fantasyPost;    // 1152
	// (pack moon) Minecraft's own sun and moon textures (a resource pack's) while the player keeps them (celestial.vs.metal,
	// celestial.fs.metal): x > 0 = the moon's texture instead of the sky's disc, at this brightness (mcopt.shade.moon=false,
	// mcopt.shade.moonTexGain; 0 = the sky's own moon), y the kept sun quad's size (user.sunSize), z the kept moon quad's
	// (user.moonSize), w (moon halo) the glow around the moon (user.moonHalo; 0 = none). While the moon is kept, sunGeom.z is
	// its texture's disc (PackMoon): the stars hide behind it
	float4 user5;          // 1168
	// (rainbow) x how much of the rainbow shows (0 = none: after rain, with the sun out and low, weather.Rainbow; times
	// user.rainbow), yz the sun it stands opposite of along the sun's path (x along the world's x, y up the path: the sun it
	// formed under, not the frame's), w the clouds' base over the eye in shower distances (the eye reaches no drop under clouds
	// nearer than the shower; 0 = no bow). The sky adds it over its clouds (sky.fs.metal, shadeRainbow in shade_m2.metal)
	float4 user6;          // 1184
	// (fantasy style, magic) the magical effects' strengths. x the iridescent rim (the cyan->violet Fresnel edge on terrain,
	// foliage and water: shadeLit2 / shadeWater), y the glowing mist (the low mist layer's own violet light: shadeFantasyMistGlow),
	// z the drifting motes (small blue points of light in the mist: the fog march's fogMoteGlow reads them through
	// FogParams.view.y, so this lane is packed into the fog's own parameters, not read by the final pass), w the bloom chain's
	// chromatic dispersion (the hue shift per octave and the outer mip's split: shade_post.metal's bloom passes). 0 = off (and
	// y/z are 0 unless the player or the profile turns them on), and the other styles keep their exact numbers.
	float4 fantasyMagic;   // 1200
	float4 lavaStill;      // 1216 block/lava_still atlas UV bounds (u0, v0, u1, v1)
	float4 lavaFlow;       // 1232 block/lava_flow atlas UV bounds (u0, v0, u1, v1)
	float4 lookEm;         // 1248 x the glowing blocks' look bits (ShadeLook.emissiveLook; shade_m2.metal shadeEmLook), y grade.hueKeep, zw End black hole radius and disk brightness
	float4 seaLantern;     // 1264 block/sea_lantern atlas sprite (u0, v0, u1, v1; 0 = not found)
	float4 fireflyBush;    // 1280 block/firefly_bush_emissive atlas sprite (u0, v0, u1, v1; 0 = not found, or mcopt.shade.fireflies off)
	float4 fireflyLook;    // 1296 x the fireflies' colour (sRGB, a byte each: r + 256 g + 65536 b), y a byte each: their brightness,
	                       //      the share of its cycle a bush's texel is lit in x 510 (0 = no blink in the shader), z the cycles'
	                       //      speed (1 = 2.5 to 5 s) (ShadeFireflies)
#ifdef MCOPT_GI
	float4 giScene;       // 1312 camera-relative scene origin, width in blocks (0 before publication)
	float4 giControl;     // 1328 x = entity receivers, z = pixel capture active, w = replacing baked block light
#else
	float4 _giPad[2];
#endif
#ifdef SHADE_PBR_SSR
	// (2.1 PBR SSR, pbr_ssr.metal; all 0 without the module compiled in) labPBR screen-space reflections: x strength (0 = off), y the
	// gate on F x gloss x specular below which the march is skipped (0.05), z the roughness cut-off (labPBR (1 - smoothness)^2)
	// beyond which the screen contributes nothing (0.55), w the blur scale: the reflection lobe's tangent per unit roughness (1)
	float4 pbrSsr;        // 1344 (only in the SSR-compiled terrain variants)
#else
	float4 _ssrPad;       // 1344 where pbrSsr sits in the SSR-compiled variants: keeps the realistic fields at 1360 either way
#endif
	// (realistic) the rest of the labPBR material model (terrain_own.metal; ShadePbr.extra): x the hard-coded metals 230-237 as
	// conductors (labPBR 1.3's n, k; 0 = every G >= 230 takes the albedo as F0), y the porosity's share of the wet darkening (B
	// 0-64), z the subsurface scattering (B 65-255), w single tap for labPBR maps (ShadePbr.builtinOnly by default).
	float4 pbr2;           // 1360
	// (realistic) x lava noise strength, y the soft block edges' strength
	// (shade_edges.metal; 0 = off), z their band width in blocks, w packed lava min/max/scale
	float4 pbr3;           // 1376
	// (realistic, soft edges) the dynamic lights' block occupancy window that buffer(22) holds: xyz its min block corner
	// (absolute), w 1 = valid (the module on with its occlusion and the edges wanted), 0 = the edges are off
	int4 occOrigin;        // 1392
	// (realistic) parallax occlusion mapping with the labPBR height (terrain_own.metal soPom; ShadePbr.pom): x the height map's
	// depth in blocks (0 = off), y the march's steps at a grazing view, z the distance it fades out by (blocks), w the height
	// map's self-shadowing (0 = none)
	float4 pom;            // 1408
	// (issue #218) the sky seen through the water (water.metal): x how far Snell's window is opened (1 - mcopt.shade.water.snell;
	// 0 = the real window); (issue #216) y 1 = another mod draws the sky (ForeignSky): the water shows the sky in the picture, not the
	// shader's, z the air's fog colour for it off screen (three sRGB bytes, r + 256 g + 65536 b)
	float4 waterSky;       // 1424
	float4 handGlow;       // 1440 xy held lamps, right and left. x also carries the traced-light flags. zw unused.
	float4 surfaceFx;      // 1456 x specular occlusion (ShadeAo.begin), y snow glow, z entity rim, w reserved
	float4 endFx;          // 1472 x galaxies, y layered fog at island height, z volumetric void, w reserved
};
static_assert(sizeof(ShadeLook) == 1488, "Keep ShadeLook.SIZE and the probe buffers in sync");

// ShadeLook.tier.y feature bits (bits 23-29 are no feature: mcopt.shade.user.starTwinkle, shade_m2.metal shadeStarTwinkle)
// DH 3.3.x. The two debug views show coverage and up-facing terrain for matched comparisons.
#define SHADE_DH_GRASS 1
#define SHADE_DH_ABSORPTION 2
#define SHADE_DH_SHORE 4
#define SHADE_DH_COVERAGE 8
#define SHADE_DH_FACES 16
#define SHADE_DH_GLOW 32
// (builds with SHADE_DH_DIAG: mcopt.shade.dh.debug 4 or more at start-up) one bit per seam view, above the star bits of
// user1.y, and the bit that leaves the LODs drawn under the chunks for same-ray comparisons
#define SHADE_DH_ALBEDO (1 << 16)
#define SHADE_DH_LIT (1 << 17)
#define SHADE_DH_FOG (1 << 18)
#define SHADE_DH_SKY (1 << 19)
#define SHADE_DH_RANGE (1 << 20)
#define SHADE_DH_UNDER (1 << 21)
static inline bool shadeDh(constant ShadeLook &L, int bit) { return ((int(L.user1.y) >> 1) & bit) != 0; }
#ifdef SHADE_DH_DIAG
// Grayscale sRGB codes: 15 per sky light level or 1 per block of radial distance.
static inline float3 shadeDhProbe(constant ShadeLook &L, half sky, float3 p) {
	return float3(min(shadeDh(L, SHADE_DH_SKY) ? float(sky) * 225.0 : length(p), 240.0) / 255.0);
}
#endif

// ShadeLook.tier.y feature bits
#define SHADE_FEATURE_HDR 1        // the world draws into the HDR target (shaders output pre-exposed linear radiance)
#define SHADE_FEATURE_BLOOM 2
#define SHADE_FEATURE_AUTO_EXPOSURE 4
#define SHADE_FEATURE_PCSS 8
#define SHADE_FEATURE_STARS 16     // procedural stars, Milky Way and moon (vanilla's stars and moon are dropped)
#define SHADE_FEATURE_HAZE 32      // height haze and mist, border fog
#define SHADE_FEATURE_LIGHT_V2 64  // lighting model v2
#define SHADE_FEATURE_FOG_HORIZON_CLAMP 2048 // the border fog fades into the horizon row, not the sky drawn below it (shadeFogAir2; old look)
#define SHADE_FEATURE_CLOUDS 4096  // M3 volumetric clouds (mcopt.shade.clouds): ShadeLook.clouds0.w says whether they draw this frame
// bits 23-29: mcopt.shade.user.starTwinkle (shade_m2.metal shadeStarTwinkle)
#define SHADE_FEATURE_NIGHT_DEPTH 0x40000000 // (night depth) mcopt.shade.nightDepth: the night sky a tenth darker toward the zenith
#define SHADE_FEATURE_NIGHT_DEPTH_2 256 // ... a fifth darker (mcopt.shade.nightDepth=20), with the bit above
#define SHADE_FEATURE_NIGHT_HORIZON 512 // (night horizon) mcopt.shade.nightHorizon: a clear night's horizon (sky_lut.metal shadeNightGlow,
                                        // shade_m2.metal shadeSkyRadiance2's stars, shadeNightLand)

struct ShadeGpu {
	float4 sh[9];          //   0  reserved (M2b: irradiance SH); (#170, shade_flare_vis) [0] / [1]: the lens flare's sun / moon colour, [2].x the sky's share around the sun
	float4 sunAtCamera;    // 144  (#170 lens flare, shade_flare_vis) the sun's x visibility, y exposed luminance, zw screen uv
	float4 moonAtCamera;   // 160  (#170) the same for the moon
	float4 exposure;       // 176  x exposure applied this frame (pre-exposure), y metered target, z last frame's, w log2 of x
	float4 scene;          // 192  x mean log2 scene luminance (metered), y canopy factor (reserved), z sun visibility (reserved), w frames
	uint histogram[64];    // 208  log-luminance histogram being accumulated this frame (cleared by the reduce)
	uint xdrHot;           // 464  M3.3 (dims, XDR skip): bloom's first downsample sets it when a pixel nears the XDR knee; the CPU reads and clears it
	uint _padDof[3];       // 468  padding to 16-byte alignment for dofFocus
	float4 dofFocus;       // 480  (#80 DoF): x smoothed focus diopter (1/m), y raw target diopter, z focus distance (m), w initialized (1)
};                         // 496 bytes (the buffer is 512)

// buffer(19): an argument buffer (tier 2: each entry is the texture's MTLResourceID) with the textures shade keeps for the
// whole session or the frame (mcshade.m, mc_shade_resource). Entries nobody filled hold a 1x1 dummy. Add new entries at the
// end (ShadeResources.java keeps the indices).
struct ShadeResources {
	texture2d<half> milkyWay;    // 0  RGBA16F equirectangular in galactic longitude/latitude (baked once)
	texture2d<half> prevScene;   // 1  last frame's HDR world (pre-exposed with ShadeGpu.exposure.z), before the tonemap: SSR source
	texture2d<half> scene;       // 2  this frame's HDR world target (read it only outside the world passes: it is their attachment)
	texture2d<half> bloom;       // 3  bloom accumulation from level 1 down (quarter size), after the post chain of the previous frame
	texture2d<half> weatherNoise;// 4  (M3 weather) RG16F 1024^2 tile of 256 blocks: r puddle field, g snow drift (baked once; weather_surface.metal)
	texture2d<half> prevDepth;   // 5  (TAAU) linear view depth of prevScene (R16F, blocks along last frame's view axis, ~65000 = sky); valid when ssr.y == 1
	texture2d<half> shadowTint;  // 6  (M3 weather) coloured shadows: near cascade tint map (RGBA16F, rgb transmittance, a reversed-Z light depth of the nearest translucent caster)
	texture2d<float> pbrNormal;
	texture2d<float> pbrSpecular;
	texture2d<half> waterOpen;   // 9  (2026-11-02, water round 1) RGBA8 128^2 toroidal open-water map, 2 blocks per texel (water.metal shadeWaterOpen; ShadeWater.openMap)
	texture2d<half> reflPano;    // 10 (1.2.7 candidate 8) RGBA16F 2048x512: what the view has shown, by direction from the eye (water.metal SHADE_WATER_PANO; ShadeWaterPano)
	texture2d<half> aurora;      // 11 (M3.3 dims) RGBA16F the aurora for this frame's view at a fraction of the output size (aurora.metal; read when ShadeLook bit SHADE_DIMS_AURORA_TEX)
	texture2d<half> cloudShadow; // 12 M3 clouds: R16F cumulus transmittance toward the light (ShadeLook.cloudShadowVP), 256^2
	texture2d<half> cloudDome;   // 13 M3 clouds: RGBA16F (scattered light before exposure, transmittance) by direction, upper hemisphere
	texture2d<half> cloudScreen; // 14 M3 clouds: RGBA16F the same for this frame's view (no TAA jitter), reconstructed history
	texture2d<half> waterSwell;  // 15 (2.0.1 opt) RGBA16F 256^2 mipmapped baked sea swell (xy unit slope, z height, w |slope|^2 for Toksvig variance)
	texture2d<float> oreMask;   // 16 gem ore lookup and grain masks
#ifdef SHADE_AO
	texture2d<half> aoPrev;      // 17 AO history, RG16F visibility and linear depth
#else
	texture2d<half> _slot17;
#endif
#if defined(SHADE_AO) && defined(SHADE_SSGI)
	texture2d<half> ssgiPrev;    // 18 RGBA16F incident diffuse RGB and cosine-weighted hit fraction
#else
	texture2d<half> _slot18;
#endif
#ifdef SHADE_AO
	texture2d<half> contactPrev; // 19 R8 contact shadow, 1 = lit (contact.metal)
#else
	texture2d<half> _slot19;
#endif
	texture2d<half> lensFlare;   // 20 (#170) RG11B10F the lens flare at half the output's size (shade_flare_pass), added by the final pass
	texture3d<half> vlFroxel;    // 21 RGBA16F integrated light and transmittance (vl.metal vl_froxel)
};

// (cloudlike fog) Before the blue motes moved into the fog's own march (fog.metal fogMoteGlow), the final pass needed a copy of
// the fog's parameters (ShadeFogHead, fragment buffer 25) and the clouds' weather map (ShadeResources slot 16) to place them.
// It no longer does: the march has the whole FogParams and the texture, so there is no second copy of the fog's numbers to
// keep in step, and the fragment buffer slot is unused now.

// (FT2.9, mcopt.shade.caveAir) the share of the sky's light that reaches the air around the camera: from the sky light at the eye
// smoothed over ~1.5 s (ShadeLook.clock2.y; Photon's eye_skylight). Inside a cave the air is not lit by the sky: the haze's sky
// glow (and the aerial blend toward the sky behind) lit the cave walls a few blocks away in a blue fog under the cave-adapted
// exposure, starting at hard steps 2 and ~5 blocks from the eye (Gael, 2026-10-10: "una esfera rodeando el cuerpo... como si el
// mundo se dividiera por capas"). 1 with the option off (FT2.8.1).
static inline float shadeAirSky(constant ShadeLook &L) { return L.clock2.z > 0.5 ? L.clock2.y : 1.0; }
static inline bool shadeAirSmooth(constant ShadeLook &L) { return L.clock2.z > 0.5; }
// (FT2.10, mcopt.shade.caveAir.sun) the same for the sun's light: none in a cave, where the haze and the mist (densest below their
// bases, i.e. in every cave) still glowed in the low sun's colour and its forward lobe (Gael 2026-10-10: red fog in a cave at sunset,
// a yellow "bloom" looking west underground). Photon fades its air fog out below sea level, Complementary (x (1 - cave factor)) and BSL
// (its exterior factor) by the eye's sky light: no sunlit air underground. 1 with the option off (FT2.9).
static inline float shadeAirSun(constant ShadeLook &L) { return L.clock2.w; }

// ---- display transform ("Shade Filmic") ---------------------------------------------------------------------------------
// Structure: desaturate (white balance + saturation + inset, one matrix) -> per-channel Lottes 2016 curve anchored at
// mid-grey and white -> resaturate (outset) -> display gain/lift. The inset/outset pair gives saturated highlights a path
// to white without hue skews, the curve gives contrast, and the same parameters invert exactly (shadeLdrToHdr), so
// display-referred content drawn into the HDR target survives the round trip.
static inline float3 shadeRows(const constant float4 *m, float3 c) {
	return float3(dot(m[0].xyz, c), dot(m[1].xyz, c), dot(m[2].xyz, c));
}

// (2.0.1 opt) share log2(x)*t.x across both powers: 3 log2 + 6 exp2 instead of 6 log2 + 6 exp2 (-17.8M log2/frame at Retina)
static inline float3 shadeLottes(float3 x, float4 t) {
	float3 lx = log2(max(x, 1e-7)) * t.x;
	float3 xa = exp2(lx);
	float3 xad = exp2(lx * t.y);
	return xa / (xad * t.z + t.w);
}

// Inverse of shadeLottes per channel: with u = x^a, y = u / (b u^d + beta), i.e. g(u) = u - y (b u^d + beta) = 0. g is
// convex and increasing past its root, so Newton from an upper bound converges monotonically; the bound comes from the
// tangent of u^d at 1 (u^d <= 1 + d (u - 1)) and needs y b d < 1, which the clamp (output.w, at most 0.95 / (b d)) keeps.
// (FT2.8, audit idx 114) 3 steps: converged to float precision for every contrast 0.8-1.8 over [0, output.w] (worst relative
// difference to 8 steps 1.3e-6, the same as 4 steps; 2 steps 1.2e-3, which would flip RG11B10 roundings): notes/ft28-2026-10-09
static inline float3 shadeLottesInverse(float3 y, float4 t) {
	float a = t.x, d = t.y, b = t.z, beta = t.w;
	y = clamp(y, 0.0, 0.95 / (b * d));
	float3 u = (y * b * (1.0 - d) + y * beta) / (1.0 - y * b * d);
	for (int i = 0; i < 3; i++) {
		float3 ud = pow(max(u, 1e-9), float3(d));
		float3 g = u - y * (b * ud + beta);
		float3 dg = 1.0 - y * b * d * ud / max(u, 1e-9);
		u = max(u - g / max(dg, 0.05), 0.0);
	}
	return pow(u, float3(1.0 / a));
}

// Scene-linear, pre-exposed Rec.709 -> linear display value (0..output.x), without the dither and the OETF.
static inline float3 shadeDisplayCore(float3 c0, constant ShadeLook &L) {
	float3 c = min(shadeLottes(c0, L.tonemap), L.output.x);
	float3 y = max(shadeRows(L.gradeOut, c), 0.0);
	return max(y * L.grade3.rgb + L.grade2.rgb, 0.0);
}

static inline float3 shadeDisplay(float3 x, constant ShadeLook &L) {
	return shadeDisplayCore(max(shadeRows(L.gradeIn, max(x, 0.0)), 0.0), L);
}

// ---- (grade.hueKeep) hue-keeping display transform ---------------------------------------------------------------------
// shadeDisplay's curve runs per channel, so a saturated bright colour drifts towards its strongest neighbour as the channels
// reach the shoulder one after another: lava and fire (red with rising green) turn yellow, then white. shadeHueKeep takes
// the per-channel result y and keeps its value (max), its saturation (max - min) and so its path to white, but puts the
// middle channel back where the graded scene colour c had it between min and max: the scene's hue. The luminance may only
// go DOWN to y's (when the kept hue is brighter, e.g. a blue sky's green rises), never up: raising it by a gain lifted
// the bottom channel with the top one clamped, and an orange (1, .45, .1) whose middle channel the keep had lowered came
// out salmon-pink (lv_ab1, look=iteration). An orange that is darker than the yellow it would have skewed to is the point.
// Blue on top: keeping an RGB hue there pushes a bright sky from blue towards violet, so the keep fades out as blue leads
// the other two (to a quarter of s when blue leads by the full range). It acts only in the highlights (top channel from
// 0.45 to 0.9 of display white): below that the curve is near-linear and the hue barely moves anyway. And it fades out
// as y nears white (its saturation (top - bottom) / top from 0.35 down to 0.12): a red-orange hue kept on an almost
// white pixel reads pink (a lava vein, the sun's glow at sunset), while the per-channel path there goes through pale
// yellow to white, as a hot body does. Last, only strongly saturated scene colours get it: sat, the scene colour's
// (max - min) / max BEFORE the grade matrix (so the gate does not move with the style's saturation and inset or the time
// of day), from 0.88 to 0.96. Lava ((1, .1-.25, .02-.04): S .96-.98) gets it fully; torch and fire flames (yellow-orange,
// S ~.85-.9) little; golden-hour haze, clouds and the sun's glow keep the old golden skew. At sunset the ungated keep
// (ab2, 0.6) turned the glow from gold (29°) to peach (24°), and a 0.75-0.9 gate still took the sun's glint core from
// 41° to 30° (ab3): its scene S sits in the 0.75-0.9 band. The final pass cannot tell an emitter from a lit surface:
// strongly saturated ALBEDO in bright sun (orange/red wool, pumpkin, poppy, gold, red sand) passes the same gate and comes
// out darker and deeper than per channel (rev8 sim, epic: orange wool Y -26%, gold -12%; iteration up to -40%).
// Where the gate is open the keep also holds the scene's saturation (h's bottom channel at yhi (1 - sat) if that is lower
// than y's): per channel, the shoulder lifted lava's weak channels and turned a deep orange body salmon-cream at +2..+4 EV
// in the darker styles (lv3, iteration: lava body S .53, magma veins .49). A hot body still goes to white: the whole keep
// fades out as the brightest graded channel goes from 6 to 24 (WHITE is 12), past where an emitter's body sits.
// Assumes grade2.rgb = 0 and grade3.rgb = 1 (no tinted lift or gain: the order of c's channels is taken as y's); a tinted
// lift would give near-greys a random hue, so weaken or skip the keep if one is ever added.
// It is lossy, so it is used only in the final pass and the hand; shadeDisplay stays exactly invertible (shadeLdrToHdr,
// the Distant Horizons bridge). s = 0: y unchanged (one compare).
static inline float3 shadeHueKeep(float3 c, float3 y, float s, float cap, float3 scene) {
	if (s <= 0.0) return y;
	float yhi = max(max(y.r, y.g), y.b);
	float loGate = 0.45 * cap;
	if (yhi <= loGate) return y;
	float3 sc = clamp(scene, 0.0, 1e4); // a half-float overflow (inf) must not reach the ratio
	float shi = max(max(sc.r, sc.g), sc.b), slo = min(min(sc.r, sc.g), sc.b);
	if (shi <= 1e-9 || slo >= 0.12 * shi) return y; // sat <= 0.88: sky, foliage, sand, sunset haze bail out division-free
	float sat = (shi - slo) / shi;
	c = min(c, 1e4); // far past where the keep acts (it is faded out above 24)
	float chi = max(max(c.r, c.g), c.b), clo = min(min(c.r, c.g), c.b);
	float ylo = min(min(y.r, y.g), y.b);
	float range = chi - clo;
	if (range < 1e-6 * chi + 1e-9) return y; // grey: no hue to keep
	s *= smoothstep(0.88, 0.96, sat); // strongly saturated colours only (emitters AND sunlit saturated albedo): haze keeps its skew
	s *= 1.0 - 0.75 * saturate((c.b - max(c.r, c.g)) / range);
	s *= smoothstep(0.12, 0.35, (yhi - ylo) / max(yhi, 1e-6)); // near white: the per-channel path (pale yellow), not pink
	s *= smoothstep(loGate, 0.9 * cap, yhi); // only where the shoulder bends hues (scales with full-HDR cap)
	s *= 1.0 - smoothstep(6.0, 24.0, chi); // far past white: the per-channel path to white
	if (!(s > 1e-4)) return y; // also catches a NaN strength
	float lo = yhi * (1.0 - max((yhi - ylo) / max(yhi, 1e-6), sat)); // the scene's saturation, not the shoulder's
	float3 h = lo + (yhi - lo) * ((c - clo) / range);
	const float3 w = float3(0.2126, 0.7152, 0.0722);
	h = min(h * min(dot(y, w) / max(dot(h, w), 1e-6), 1.0), max(yhi, cap));
	return mix(y, h, s);
}

// shadeDisplay with the hue keep (strength L.lookEm.y): the final pass and the hand. Shares gradeIn across display + hueKeep.
static inline float3 shadeDisplayFinal(float3 x, constant ShadeLook &L) {
	float3 c0 = max(shadeRows(L.gradeIn, max(x, 0.0)), 0.0);
	float3 y = shadeDisplayCore(c0, L);
	return shadeHueKeep(c0, y, L.lookEm.y, 1.0, x);
}

// ---- (fantasy style) the scene grade: teal shadows, magenta midtones, gold highlights -------------------------------
// The three-way split a painter works with: one colour for the darks, one for the mids, one for the lights. Teal in the
// shadows, magenta through the midtones, gold in the highlights: the classic fairy-tale palette, and the one that makes
// a sunlit field read as an illustration rather than a photograph.
//
// It is applied to the EXPOSED scene radiance, before the tone curve (shadeFinalScene, before shadeDisplay): the tone curve
// then shapes what it graded, so the gold of the highlights rolls off into the shoulder instead of clipping at white.
//
// It is a per-channel GAIN, so it shifts hue without changing the exposure, and it keeps the pixel's luminance: only the
// hue may move.
//
// The bands are on the exposed luminance, so they follow the display: a mid-grey stays in the midtone band whatever the
// hour's exposure is. The luma is inlined (not shadeLuma): shade_look.metal is prepended BEFORE shade_common.metal, so
// shadeLuma is not declared yet here.
//
// It is applied in the FINAL pass, on the exposed radiance, and NOT inside shadeDisplay: shadeDisplay must stay exactly
// invertible (shadeLdrToHdr is its inverse, and the Distant Horizons bridge round-trips every display-referred pixel
// through the pair at 1.5 LSB). A non-invertible grade there would make the bridge's decode disagree with its encode and
// bleed colour into DH's terrain. The final pass is the one place a look may be lossy.
// strength 0 = off (the other styles: 0, and the branch costs one compare).
static inline float3 shadeSceneSplit(float3 c, float strength) {
	if (strength <= 0.0) return c;
	float3 v = max(c, 0.0);
	float l = dot(v, float3(0.2126, 0.7152, 0.0722));
	// Three bands, smooth at their edges so no tone shows a seam. The bands are on the EXPOSED luminance, whose scale the
	// tone curve fixes (ShadeLook.MID_IN 0.18 = mid-grey in, WHITE 12 = the white point): so the darks end below the
	// mid-grey and the lights begin where the curve's shoulder is (a sunlit wall reads as a highlight, a shaded one as a
	// midtone). A fixed 0..1 scale would put everything in the midtone band.
	float sh = 1.0 - smoothstep(0.02, 0.09, l);  // 1 in the deepest shadows only, 0 by a dark grey
	float hi = smoothstep(2.50, 9.00, l);        // 0 well below the shoulder, 1 only in the brightest
	float mid = saturate(1.0 - sh - hi);
	// The gains are deliberately small: this grade runs over the WHOLE frame, so anything stronger tinted the entire
	// image (dim night surfaces went teal, a bright white particle went gold) instead of shaping a painted palette. The
	// gold band also starts well above mid-grey, so only real highlights take it and a white object in moonlight stays white.
	float3 gain = float3(1.0)
		+ float3(-0.07, 0.02, 0.05) * sh    // teal: the darks lose a little red and gain a little blue-green
		+ float3(0.03, -0.02, 0.02) * mid   // magenta: the mids gain a touch of red and blue
		+ float3(0.05, 0.01, -0.06) * hi;   // gold: the lights gain a little red, lose a little blue
	float3 tinted = v * mix(float3(1.0), gain, saturate(strength));
	// keep the luminance: only the hue may move (a tint would read as a contrast change)
	float l0 = max(dot(v, float3(0.2126, 0.7152, 0.0722)), 1e-5);
	float l1 = max(dot(tinted, float3(0.2126, 0.7152, 0.0722)), 1e-5);
	return max(tinted * (l0 / l1), 0.0);
}

static inline float3 shadeSrgbToLinearExact(float3 c) {
	return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);
}
static inline float3 shadeLinearToSrgbExact(float3 c) {
	return select(1.055 * pow(max(c, 0.0), 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
}

// A display-referred colour (what an unshaded pipeline wrote for an RGBA8 target: sRGB-encoded, vanilla-lit) -> the
// pre-exposed scene-linear value that shadeDisplay maps back to it (up to output.w, so white texels don't become lights).
static inline float3 shadeLdrToHdr(float3 srgb, constant ShadeLook &L) {
	float3 y = shadeSrgbToLinearExact(saturate(srgb));
	y = (y - L.grade2.rgb) / max(L.grade3.rgb, 1e-3);
	y = clamp(shadeRows(L.gradeOutInv, max(y, 0.0)), 0.0, L.output.w);
	float3 c = shadeLottesInverse(y, L.tonemap);
	return max(shadeRows(L.gradeInInv, c), 0.0);
}
static inline half4 shadeLdrToHdr(half4 c, constant ShadeLook &L) { return half4(half3(min(shadeLdrToHdr(float3(c.rgb), L), 60000.0)), c.a); }
static inline float4 shadeLdrToHdr(float4 c, constant ShadeLook &L) { return float4(shadeLdrToHdr(c.rgb, L), c.a); }

#endif
