package mcopt.metal.mixin.own;

import net.minecraft.client.renderer.chunk.SectionRenderDispatcher;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** OwnLife: a section task's cancellation flag (26.4: a volatile boolean, was an AtomicBoolean). */
@Mixin(SectionRenderDispatcher.RenderSection.SectionTask.class)
public interface OwnIntSectionTaskAccess {
	@Accessor("isCancelled")
	boolean mcopt$cancelled();
}
