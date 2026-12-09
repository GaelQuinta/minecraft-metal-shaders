package mcopt.metal.mixin.own;

import mcopt.metal.own.AnimOnePass;
import net.minecraft.client.resources.model.sprite.AtlasManager;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** -Dmcopt.own.int.animOnePass: the tick's noted animation sprites drawn (one pass) and copied when the texture manager's tick ends. */
@Mixin(AtlasManager.class) // (26.4: the atlases' animation tick moved here from TextureManager.tick)
public class OwnAnimFlushMixin {
	@Inject(method = "tick", at = @At("RETURN"))
	private void mcopt$animFlush(CallbackInfo ci) {
		AnimOnePass.flush();
	}
}
