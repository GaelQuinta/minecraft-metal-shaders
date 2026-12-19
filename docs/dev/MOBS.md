# Mobs that glow, and the glow squid

Two looks, on a settings page of their own, **Mobs** (`ShadeOptions.java`). The code is `ShadeSelfLit.java` and
`shade_selflit.metal`, with three mixins (`ShadeSelfLitMixin`, `ShadeGlowSquidMixin`, `ShadeGlowParticleMixin`) and the
entity shading in `shade_entity.metal`. Own colours is a bug fix and on by default. The glow squid's look is opt-in:
off by default and read at startup (`ShadeSelfLit.SQUID_ON`). Off, its code is not compiled (`SHADE_GLOW_SQUID`), its
lanes are not packed, `ShadeGlowSquidMixin` leaves the game's pipeline alone, and a glow squid is a self-lit mob like the
others. With both keys off, nothing is marked and the entity shading is main's.

## Own colours (`mcopt.shade.selfLit`)

The game has no emission for mobs. A renderer that wants its mob drawn at full brightness (allay, vex, blaze, magma
cube, glow squid, wither, their projectiles, experience orbs, glow item frames) hands the lightmap block light 15
wherever the mob stands, and the glow particles do the same over their life. `shadeLit2` reads block light as the light
of torches, an amber ten times redder than blue: a blue allay came out green, a pale vex yellow, the teal glow squid
lime and its mint sparkles yellow.

`ShadeSelfLitMixin` and `ShadeGlowParticleMixin` mark those mobs in the low nibbles of the packed lightmap coordinates,
which the game's own values leave at 0 (multiples of 16):

| Nibble | Value |
|---|---|
| sky, low | 1 a self-lit mob; 2..7 a glow squid out of the water, one of six phases; 8..13 the same in water |
| block, low | the world's block light where the mob stands |
| block, high | the renderer's level, as before |

The marks are for `shadeEntityShade` only. In the patched entity vertex stages (`ShadeEntity.vertexPatch`) the game's
own lightmap lookup and the dynamic lights read the coordinates with both low nibbles cleared when there is a tag: the
renderer's levels, as before. (They sample the lightmap at uv / 256 with no masking, so a tag of 13 moved the lookup by
13/16 of a texel.) A pipeline left unpatched (a resource pack's own shaders) still reads the marked coordinates. The
shader lights a marked mob with the world's light where it stands, as any other mob, and adds its own light as
emission in its own colours: the light a white lamp of the torch's luminance would give (`.gain`, 1). Not marked: a mob
on fire (its fire lights it) and the local player (its level may be the light it holds).

## The glow squid (`mcopt.shade.glowSquid`)

An iridescent film over the texture: a soft blue with patches of magenta and of green, five model texels wide, that
drift over the body and shift a little with the view (magenta toward the grazing edges, green face on). The body glows
faintly in those colours and breathes; the texture's own light points (mint spots, eyes, mouth ring, tentacle tips)
come and go on slow cycles of their own; a band of light runs down the body now and then; one model texel in six
glints for half a second every five to nine. After a hit the lights go out, as the game's do, and come back. The light
the squid casts (`DynLights`, level 7) breathes with its body. The patterns work in model texels (64 x 32), so they keep
their size with a finer resource pack.

| Key | Default | Menu |
|---|---:|---|
| `mcopt.shade.glowSquid` | false | **Bioluminescence** (off: a self-lit mob like the others; restart) |
| `.speed` | 1 | **Speed** of every cycle (0: still) |
| `.opacity` | 0.6 | **Opacity in the dark**: where its own light is what one sees of it |
| `.dayOpacity` | 0.6 | **Opacity in light**: by day, near torches. Both at 1: the game's cutout pipeline, as before |
| `.blur` | 0.6 | **Blur** of what shows through the body, below |
| `.body`, `.spots` | 0.3, 0.7 | **Body glow**, **Light spots** |
| `.iridescence` | 0.85 | **Iridescence** (0: the texture's teal) |
| `.rim` | 0.6 | **Outline glow** |
| `.magenta`, `.green` | 0.5 each | **Magenta patches**, **Green patches** (share of the body; 0: none) |
| `.pulse`, `.wave` | 0.6, 0.5 | **Pulsing**, **Light band** |
| `.openSky` | true | not on the page; below |
| `.time` | | not on the page: pins the animation's clock at that second, for pictures |

With patches eight texels wide, or a stronger pull of the view, a squid was at times lilac all over; with the film's
colours as stripes it read as neon candy, and with the film saturated as its lit albedo it was dark purple by day.
Simulated over the six phases, 400 s and three view angles, the defaults keep magenta at 14 % of the body on average
(a third at most) and green at 10 % (a quarter).

The settings ride in spare lanes, three bytes a float (`ShadeSelfLit.pack3`, `shadeLane3`): `ShadeLook` rainbow.w (the
clock), gradeOut[1].w, gradeOut[2].w and gradeInInv[2].w, and `ShadeFrame` ambientToward.w and ambientAway.w. No size or
offset changed. `shadeLane3` reads `uint(v)`: `uint(v + 0.5)` is a tie from 2^23 up and returned an odd byte one higher
(a setting at its maximum came back 0).

### The clear body, and the water

`ShadeGlowSquidMixin` draws the squid through the game's translucent entity pipeline (back faces culled: one sees the
arms' roots inside its body, not its far side). The game draws a blended mob before the water, and the water then takes
the squid for what lies behind its surface. Three cases go wrong:

- From above, through the surface, the bed seen through the body gets the water of the short way to the squid only: a
  brown, dry window in the blue.
- In the air over water, the water behind the squid fails the depth test: the bare bed shows.
- From the water, looking up at the surface, the surface is not drawn behind the body: the sky shows, sharp.

Blending is right only when the eye and the squid are both in the water and the view does not go up to the surface.
So two opacities: one where the squid's own light is what one sees of it (in the dark, where it lives and none of this
shows; its insides are what one wants to see there), one where the world's light is, half way where that light is half
its glow's level. Where the world's light is what one sees, what shows through is by default the **blur**: what
surrounds the fragment in last frame's finished picture (`ShadeResources.prevScene`, HDR path), eight taps in a ring
0.385 to 0.7 blocks away, turned by the pixel's noise, reprojected and brought to this frame's exposure, painted on a
body that is then output solid, so no pass takes it for a window. Only where blending is right does the share
`1 - blur` show what is really behind. The taps are weighted `1 / (1 + luminance)^2`: with a plain mean, lava or
another glow squid beside a squid in a dark cave reached one or two taps of some pixels and none of others, a grain the
TAA left. In the dark the blur is never applied: there it painted the dark around the squid on its body and hid its
insides. At blur 0: clear only where blending is right, solid elsewhere.

Seen from the water looking up, the water's colour (the game's fog colour, as on far terrain) is painted on what of the
body is above the eye, for the surface drawn after it, but only where the squid has sky light (`.openSky`,
`smoothstep(0, 2/15)` of its sky light). Under a cave's roof the view up ends on rock, which blending shows right.
Without that gate, a squid in a cave pool with its opacities at 10 % was 90 % painted where it was above the eye and
clear at eye level: half a block of the eye's height switched it.

What the blur is not: what is behind the body. No copy of the scene before the squids exists; a real frosted glass
needs the clear part drawn after one (a render-order change). Known limits: taps on what stands in front of the squid
count too (`prevDepth` could reject them, at eight more taps); `prevScene` is taken before the final pass adds the haze.

### Cost

M1 Max, 2706 x 1440 window, balanced preset, three glow squids two to six blocks from the eye under water by day, GPU ms
per frame, medians of three alternated 10 s phases:

| main (both keys off) | the look, blur 0 | the look, defaults |
|---:|---:|---:|
| 8.231 | 8.334 | 8.512 |

The blur is the larger part (+0.18 ms here): wide, noise-turned taps on a full-size RGBA16F picture miss the cache.
Untried: fewer taps, a ring not turned per pixel.

### Tried and dropped: a look for the plain squid

The plain squid is drawn as the game draws it. Tried on it: a clear body (a glass box with nothing inside: from the
front its texture's flat pale middle read as a hole, which the blur and then pigment spots were added to hide), then a
solid body with a living skin (pigment patches that drift, a wet sheen, chromatophores that open and close). A squid
keeps moving, and the skin was not seen in play.

## After the first review

- The look's switch went to startup and off by default (above). Its other keys stay live while it is on.
- A glow squid made dark by a hit asks its renderer for the brighter of its fading level and the world's, so beside a
  block of light 15 it asked for 15, which the shader reads as its lights being on. While it is dark, its level is capped
  at 14 there (`ShadeSelfLit.squidDark`).
- Marked glow particles reach lightmap 15/15 under the open sky and in bright places, and took the full-bright particles'
  early return (flames, sparks) before their own light. They are excluded from it.
- The blur's ring of taps turns with the frame index only when the TAA can smooth it (`ssr.y`).
- The clear body's pipeline follows the shading: in the Nether and End without their own lighting, entities keep the
  game's colour and alpha, so the squid keeps the game's pipeline there too (`ShadeDims.entitiesLit`).

Checked offline: `validate.sh` with the game's entity stages (`MCOPT_GEN_DIR`), with and without
`-Dmcopt.shade.glowSquid=true` (38 entity pipelines build both ways), `own/check.sh`, `lightingcheck`,
`mixins/check.sh`, `lang/check.py` and `taatest moments`. In game, the dark cave with three glow squids, an allay and a
vex, once with the defaults and once with the look on: the defaults show the squid in its own teal, the allay blue and
the vex white. With the look on, the picture is the PR's.

## Not checked

The Nether and End paths, many self-lit mobs at once, TAA off, the baby glow squid.

## The rim light (`mcopt.shade.entityRim`)

`shadeEntityRim` (`shade_entity.metal`) adds a Fresnel edge to mobs, block entities, armour, items and moving blocks —
not particles (two-sided quads facing the eye have no silhouette to outline) and not the hand. `(1 - N.V)^4`, carrying
the key light where it reaches the fragment and the sky's colour where it doesn't, times a **share of what the fragment
is already lit by** (`saturate(luma * 6)`).

Both of those follow the terrain's iridescent rim (`shade_m2.metal` `shadeFantasyRim`), which records why: a fixed
radiance turns every face seen at a grazing angle white as soon as the scene behind it is dark, and the rim then reads as
a glitch travelling with the view. Being a fraction of the scene's light keeps it a glint at any hour and in a cave.

Packed into `ShadeLook.lookExtra.y` (1328, `ShadeLook.LOOK_EXTRA`), read every frame, 1 = as released, 0 = the shader
skips it with one compare. `mcopt.shade.entityRim`, Lighting → Entities, 0–200 %.

Verified offline: `metal:build`, `validate.sh` (`validate: ALL OK`), `own/check.sh`, `lightingcheck/run.sh` (every line
`OK`: the `shadeSunGate` extraction left `shadeLit2`'s gate exactly as it was), `lang/check.py` (1034 texts, 0 problems).
The struct offset was measured, not assumed: a probe kernel compiled against the real `shade_look.metal` in all four
variants (plain, `MCOPT_GI`, `SHADE_PBR_SSR`, both) reads `lookExtra` at byte 1328 and `seaLantern`/`lookEm` at 1264/1248
in each.

Not checked: the look in game, its cost, and how it reads at night and in the Nether (both are where a rim is most
wanted and where the light it carries is weakest). A run with `-Dmcbench.variantShots` switching `mcopt.shade.entityRim`
0 | 1 on a dark-background mob shot is what the next session should do first.
