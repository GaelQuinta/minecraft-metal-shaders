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
package mcopt.metal.mixin.shade;

import mcopt.metal.shade.ShadeEntity;
import mcopt.metal.shade.ShadeFireflies;
import mcopt.metal.shade.ShadeSelfLit;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.particle.FireflyParticle;
import net.minecraft.client.particle.SingleQuadParticle;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.util.LightCoordsUtil;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.ModifyArg;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * The firefly bush's fireflies (mcopt.shade.fireflies, ShadeFireflies). The game hands a firefly block light 0 to 255 / 16
 * over its life and no sky light; read as torch light it is amber. Marked self-lit instead (ShadeSelfLit.TAG_SELF, as the
 * glow particles), at the full level, with its colour and the fade of its light in the particle's own colour: the world's
 * light stays none, as in the game. Its light also comes and goes on a cycle of its own (ShadeFireflies.pulse), through
 * the particle's alpha: a firefly between two blinks is not drawn as a dark speck, it is not seen.
 *
 * <p>The game reads a particle's colour and alpha BEFORE it asks for its light (SingleQuadParticle.extractRotatedQuad),
 * so what getLightCoords writes is drawn a frame later, and FireflyParticle.tick puts the game's own alpha back twenty
 * times a second: the pulse is applied there too, or a firefly between two blinks is drawn lit on the first frame after
 * each tick.
 */
@Mixin(FireflyParticle.class)
abstract class ShadeFireflyParticleMixin extends SingleQuadParticle {
	@Unique
	private boolean mcopt$tinted;
	/** The y of the bush this firefly came from, NaN when it did not come from one (a command's particle). */
	@Unique
	private double mcopt$base = Double.NaN;

	private ShadeFireflyParticleMixin(ClientLevel level, double x, double y, double z, TextureAtlasSprite sprite) {
		super(level, x, y, z, sprite);
	}

	@Unique
	private float mcopt$seed() {
		return (System.identityHashCode(this) * 0x9E3779B9 >>> 8) * (1f / 16777216f);
	}

	@Inject(method = "<init>", at = @At("RETURN"))
	private void mcopt$born(CallbackInfo ci) {
		mcopt$base = ShadeFireflies.spawnBase();
	}

	/**
	 * (mcopt.shade.fireflies.height) The game gives a firefly a new drift now and then, up to 0.05 blocks a tick on each
	 * axis, which carries it up to 1.25 blocks. The vertical part is scaled with the height the fireflies are kept
	 * under, and turned down near that height and up near the ground (where the game removes a firefly that enters a
	 * plant's block). A soft limit: a firefly can pass it by a few tenths of a block until its next drift.
	 */
	@ModifyArg(method = "tick", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/particle/FireflyParticle;setParticleSpeed(DDD)V"),
		index = 1)
	private double mcopt$lowFlight(double vy) {
		if (Double.isNaN(mcopt$base) || !ShadeEntity.ON || !ShadeSelfLit.self() || !ShadeFireflies.on()) return vy;
		float height = ShadeFireflies.height();
		if (height >= 5f) return vy;
		double v = vy * (height / 5f), up = this.y - mcopt$base;
		return up > height - 0.4 ? -Math.abs(v) : up < 1.2 && up < height * 0.5 ? Math.abs(v) : v;
	}

	@ModifyArg(method = "tick", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/particle/FireflyParticle;setAlpha(F)V"))
	private float mcopt$pulsedAlpha(float alpha) {
		if (!ShadeEntity.ON || !ShadeSelfLit.self() || !ShadeFireflies.on()) return alpha;
		return alpha * ShadeFireflies.pulse(mcopt$seed(), this.age * 0.05f);
	}

	@Inject(method = "getLightCoords", at = @At("RETURN"), cancellable = true)
	private void mcopt$ownLight(float partial, CallbackInfoReturnable<Integer> cir) {
		if (!ShadeEntity.ON) return;
		if (!ShadeSelfLit.self() || !ShadeFireflies.on()) {
			if (mcopt$tinted) { // (the key was switched off in this firefly's life; the game's tick sets the alpha again)
				setColor(1f, 1f, 1f);
				mcopt$tinted = false;
			}
			return;
		}
		int own = cir.getReturnValueI();
		float k = ShadeFireflies.scale(own * (1f / 255f));
		ShadeFireflies.read();
		setColor(ShadeFireflies.red() * k, ShadeFireflies.green() * k, ShadeFireflies.blue() * k);
		mcopt$tinted = true;
		// the game's alpha (FireflyParticle.tick: in over the first half of its life, out over the last 30 %), times the pulse
		float age = this.age + partial, life = Math.max(0f, Math.min(age / this.lifetime, 1f));
		float fade = life >= 0.7f ? (1f - life) / 0.3f : life <= 0.5f ? life / 0.5f : 1f;
		this.alpha = fade * ShadeFireflies.pulse(mcopt$seed(), age * 0.05f);
		if (own > 0) cir.setReturnValue(ShadeSelfLit.mark(LightCoordsUtil.pack(15, 0), 0, ShadeSelfLit.TAG_SELF));
	}
}
