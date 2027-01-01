# Fireflies

The game's own fireflies and firefly bushes under the shade lighting (issue #174, part 3). Nothing is added to the
world: no fireflies of ours, no light on the ground. Settings page **Foliage**, group **Fireflies**; key
`mcopt.shade.fireflies`, **off by default** and live. The code is `ShadeFireflies.java`, three mixins
(`ShadeFireflyParticleMixin`, `ShadeFireflyBushBlockMixin`, `ShadeFireflyBushSpriteMixin`, `ShadeFireflyBushAnimMixin`),
two lanes of `ShadeLook`
(`fireflyBush`, `fireflyLook`), one line of the terrain mesher (`OwnQuads.put`), the helpers `shadeFirefly*` in
`shade_m2.metal` and two places in `terrain_own.metal`: beside the alpha test, and a branch ahead of the glow chain.

It needs the entity lighting (`mcopt.shade.entities`, Lit mobs, and `mcopt.shade.selfLit`): that is what draws a flying
firefly in its colour. `ShadeFireflies.on()` is the one test of all three keys. Without Lit mobs the bush's points alone used
to turn green, beside fireflies still amber.

## What the game does (26.3)

- `FireflyBushBlock.animateTick` spawns a `FIREFLY` particle within 5 blocks of a bush (up to 5 above it) at 70 % odds
  whenever the local raw brightness is 13 or less. Nothing reacts to mobs or to the player.
- `FireflyParticle` is one pale texel (255, 255, 235) on the translucent layer, living 200 to 300 ticks. Its light
  coordinates are block light 0 to 15 following a fade over its life, with no sky light; its alpha fades in over the first
  half of its life and out over the last 30 %. Each one lights up once.
- The bush is a `cross_emissive` model: two extra elements at light emission 15 with `block/firefly_bush_emissive`, a
  10-frame animated sprite (3 ticks a frame, a 1.5 s loop) that holds three texels. It is **one animation for every bush in
  the world**, so all bushes blink in step.

## What the shade lighting made of it

Block light is read as torch light, so both came out amber, like embers: mean (242, 217, 159) in a capture with the
bloom, where the game without the shader gives (255, 255, 225). The bloom halo was already there. Only `GlowParticle` was
marked self-lit (`docs/dev/MOBS.md`).

## The look

- **Colour**: a yellow green, `mcopt.shade.fireflies.colour` (hex, `b8f23a`), with `.brightness` (0 to 1, a share of a
  self-lit mob's light). Captures: flying fireflies (184, 218, 46), the bush's points (190, 217, 46).
- **A slow swell and fade, each on its own** (`.blink`, on with the key; `.blinkSpeed`, default 0.3, menu **Speed**
  10 to 300 %): a point or a firefly lights up, fades and stays dark for a while, on a cycle of 2.5 to 5 s over the
  speed, so 8 to 17 s at the default. At speed 1 it reads as blinking, which was judged restless; real fireflies go
  fully dark between two lights, so nothing is kept in between. `.blinkDuty` (0.25) is the share of the cycle spent
  lit, rise and fall included.
- **Flying fireflies**: the mixin marks them self-lit (`ShadeSelfLit.TAG_SELF`, as the glow particles), writes the
  colour into the particle's own colour and multiplies the game's fade by the firefly's own pulse (`.pulse`, on with
  `.blink`; the seed is the particle's identity hash, the clock its age). One between two lights is not drawn as a
  dark speck: its alpha is 0.
- **The bush's points** are terrain. `ShadePbr` looks the emissive sprite up in the block atlas and `ShadeLook` carries
  its rectangle (`fireflyBush`). The sprite's animation is held on its middle frame, where all three texels are there
  (the mixin on `SpriteContents.AnimationState.tick`; the mod's own animation paths follow `needsToDraw`), and the
  terrain's cutout pass lights each texel itself (`shadeFireflyLit`): the cycle's length and phase come from a hash
  of the block and of the texel's cell in the sprite, on `sf.time.y`. That clock wraps every hour, so a cycle is a whole
  number of cycles an hour and nothing jumps at the wrap; it follows `/tick freeze`.
- **What a point is lit by**: the game lights the emissive quads at light emission 15, which here is sky 15 and block
  15 (`LightCoordsUtil.lightCoordsWithEmission`), torch amber. With the key on the mesher drops that emission for this
  one sprite (`ShadeFireflies.ownLight` in `OwnQuads.put`), so the quad carries the light the plant gets. In the shader
  a texel with no glow (resting, or Glowing blocks or the brightness at 0) is cut away and the opaque leaf texel under
  it shows (same plane, drawn by the plant's own quad), beside the alpha test and not after the lighting (see the cost
  below); a lit one is what the plant's light leaves on a leaf (x 0.06 of
  the pale texel: the glowing texels are linear 0.9, the leaf's under them 0.04 to 0.1) in the firefly's hue, plus the
  glow x how lit it is x the Glowing blocks slider. The glow chain is not entered for these texels. So a point fades in
  over the leaf beside a torch and by day as in the dark. The hue matters: the bush gives off block light itself, so
  the pale texel under the plant's light alone is amber, and at a slow fade it showed amber for a moment before its
  glow covered it (seen in the game; stills with the brightness at 1 %: amber points before, green after).
- **Flight height** (`.height`, default 2 blocks, menu 1 to 5): the game spawns a firefly anywhere up to 5 blocks above
  the bush, and its drift (a new speed of up to 0.05 blocks a tick on each axis, 5 % of the ticks) carries it 1.25
  blocks at a time. On open ground about half of them are then above the eyes, against the sky, where they read as green
  stars that move. `ShadeFireflyBushBlockMixin` scales the spawn height and hands the bush's y to the particle being
  made; the particle scales its vertical drift by height / 5 and turns it down within 0.4 blocks of the height and up
  near the ground (the game removes a firefly that enters a plant's block). At 5 nothing is touched. Client side and
  visual only.
- The emission is baked into the chunk meshes: `ShadeFrameUpdater` meshes every chunk again when the key changes (as
  the face shade does).

With the key off nothing is marked, the lanes are packed as zeros, the mesher keeps the emission and the terrain branch
is not taken. The mixins are shade mixins: with `mcopt.shade=false` they are not applied.

## Measured

- **In step or not**: five bushes placed on a diagonal, a 20 fps series of the green in a box around each, 17 s.
  Correlation between bushes 0.89 (0.78 to 0.96) with the phase taken linearly from the world position, -0.03 (-0.35 to
  0.35) with the per-block hash. The linear phase used two multipliers whose sum was 2 past the 1024-block wrap, so a
  diagonal neighbour was 2 parts in 1024 of a cycle away: a row along x or z looked independent, a diagonal did not.
- **Flying fireflies at the tick rate**: the particle's quad reads its alpha before `getLightCoords` runs, and
  `FireflyParticle.tick` sets the alpha again 20 times a second, so a pulse written only in `getLightCoords` was a frame
  late after every tick: a firefly at rest flashed at 20 Hz. The pulse now goes into the alpha `tick` sets as well
  (`@ModifyArg` on its `setAlpha`). Green pixels in the air per 60 fps frame, wide view: frame-to-frame change 35.8 % of
  the mean before, 8.7 % after; power at 19 to 21 Hz over that at 5 to 15 Hz 22.48 before, 0.13 after.
- **Beside a torch**: with the emission kept, a resting texel was drawn with what was left of its torch-lit colour: a
  black hole on a lit leaf (5 % kept) or a steady point (more). With the plant's own light there is neither: stills of a
  5 x 5 patch with a torch at its edge, night and noon.
- **Flight height**: three bushes seen from eye height 10 blocks away, 15 s of clip a height, the share of lit pixels
  above the eye-level row: 48 % at the game's 5 blocks (tracks up to 6 blocks, some out of frame), 60 % at 3, 20 % at 2,
  2 % at 1.5. Lit pixels in view 4212 / 5340 / 5396 / 5233: lowering the flight does not thin them out.
- **Cost, key off** (2026-12-23), M1 Max, output 3840x2036 at 75 %, Distant Horizons, AO High, still camera, frame interval in
  ms, the mean of two or four 6 s phases a game (within 0.06 of each other), `main` timed before, between and after:

  | | `main` | texel cut after the lighting | beside the alpha test |
  |---|---|---|---|
  | under the trees, noon | 17.89 / 17.88 / 17.88 | 20.41 | 17.91 |
  | open sea, noon | 26.90 / 27.00 / 27.08 | 27.92 | 27.03 |
  | open sea, night | 25.91 / 25.96 / 26.02 | 26.86 | 26.04 |

  This GPU settles a pixel's depth at the last `discard_fragment()` a shader may take. With one after the lighting, every
  leaf and blade hidden behind another was lit in full, whether the key was on or not. Cut away first, the test of the
  sprite's rectangle is all that is left of it with the key off, and it is inside `main`'s own drift.
- **Cost, key on against off**: none measured. 25 bushes filling the lower half of the screen at night, the key switched live
  between alternated 15 s phases of one game: medians 30.02 ms off, 29.99 on, where equal phases differ by up to 0.29 ms. This
  was timed with the late cut, so it says nothing about the table above: both phases paid for it. The particles' part is a few
  multiplications a firefly on the CPU.

## ShadeLook grew 32 bytes

`fireflyBush` sits at 1280 and `fireflyLook` at 1296 (x the colour, a byte a channel; y the brightness byte and the lit
share x 510 in the next one, 0 = the terrain does not blink; z the speed); `giScene`, `giControl` and `pbrSsr` moved up
by 32 (sizes 1312 / 1344 with PTGI / 1360 with PBR SSR). `lookEm.z` and `.w` are left alone: the night sky work uses
them. The offline tools that copy the size by hand were updated: `raincheck/check.m`, `skystrokecheck`,
`gipixelcheck/look.h` and `lookcost.h`, `hdrcheck`. A game under Metal's validation layer (`MTL_DEBUG_LAYER=1`) with
the key off, on and on without the blink printed no validation error.

## Tried and dropped

- **Fireflies flying off a bush that a mob or the player walks through**: built with the game's own particles (eight
  from the bush's top, lit at once, the bush resting 8 s), at three speeds. Rejected on the clips: it reads as a small
  explosion, not as insects. Do not bring it back in that form.
- **A short flash every 2.5 to 5 s** (speed 1): approved on clips, then judged restless once seen for longer; lighting
  up and going dark is wanted, blinking is not. Hence the default speed 0.3.
- **Some light kept between two lights** (30 % and 100 %): the points stay green when "off" and the change is too
  discreet.
- **A longer lit time** (`blinkDuty` 0.375, two thirds of the cycle): too many lit at once.
- **Keeping the emission and tinting the resting texel** (5 % of its torch-lit colour at night, 35 % by day): black
  holes on a torch-lit bush at night, and under a roof by day the point never went dark, since the quad's sky and
  block light are both 15 wherever it is.
- **Discarding the resting texel with a dithered coverage on the way up and down** (a per-frame noise against how lit
  it is, for the temporal pass to blend): at a slow fade the stipple shows for seconds, and stills catch it. With the
  plant's own light the fade needs no coverage trick.
- **Cutting the resting texel away after the lighting** (as first published, 2026-12-23): see the cost above.
- **Marking the bush's points without a new lane**: through the foliage class in the vertex colour's alpha (only within
  the sway's 48 blocks, and one more texture read), or packing the rectangle into two free lanes (too coarse).

## Known limits

- With path tracing on, a cutout draw gets a depth pass first and its colour is then drawn with an equal depth test and no
  alpha test (`SO_CEQ`). The resting texel is still cut away in that colour draw. The pixels hidden behind another should
  fail the depth test there all the same. Not measured: path tracing needs an M3 or newer.
- In the Nether and the End with `mcopt.shade.dims=false` (the game's own lightmap there) the mesher has still dropped the
  bush's emission, so its points are as dark as the plant. The game places no firefly bush in either.

## Looking at it

A row or a patch of `minecraft:firefly_bush` placed with commands, at night, with half a minute for the fireflies to
build up (they live 10 to 15 s: after a change of the flight height, wait that long too). A 5 x 5 patch hides what
differs from bush to bush: use a row, or a diagonal. The flight height shows from eye height on open ground, in a
long exposure (the maximum over a clip's frames). The colour a point starts from shows with
`mcopt.shade.fireflies.brightness=0.01` and `.blink=false`. When cutting a recording into clips, place each clip by
wall-clock time, not by frame count: below 60 fps a cut by frame count starts every clip after the first one early.
