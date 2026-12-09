// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.mixin.ptgi;

import java.util.List;
import mcopt.metal.shade.ShadePathGi;
import net.minecraft.client.gui.components.debug.DebugEntryFps;
import net.minecraft.client.gui.components.debug.DebugGroup;
import net.minecraft.client.gui.components.debug.DebugScreenDisplayer;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.chunk.LevelChunk;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * F3's path-traced lighting lines (ShadePathGi.debugLines): the status, the stage times and the test switches that are on, as
 * a group of short lines of their own below the priority lines. On the priority line they made it long enough to run over the
 * fps line in the other column. The shade mixins' priority line is left as it is. mcopt.shade.f3=false: no lines.
 */
@Mixin(DebugEntryFps.class)
abstract class PathGiDebugMixin {
	@Unique
	private static final DebugGroup GI_GROUP = DebugGroup.Builder.titleless().build(); // (26.4: groups are objects, not ids)

	@Inject(method = "display", at = @At("TAIL"))
	private void mcopt$pathGiLines(DebugScreenDisplayer displayer, Level level, LevelChunk clientChunk, LevelChunk serverChunk, CallbackInfo ci) {
		if ("false".equals(System.getProperty("mcopt.shade.f3"))) return;
		List<String> gi = ShadePathGi.debugLines();
		if (!gi.isEmpty()) displayer.addToGroup(GI_GROUP, gi);
	}
}
