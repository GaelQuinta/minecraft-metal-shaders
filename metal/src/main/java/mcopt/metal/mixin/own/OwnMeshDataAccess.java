package mcopt.metal.mixin.own;

import com.mojang.blaze3d.vertex.ByteBufferBuilder;
import com.mojang.blaze3d.vertex.MeshData;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/**
 * (26.4) MeshData.sortQuads reads the quads' centres from the game's per-face section format; the own mesher's translucent layer is
 * still BLOCK-format vertices, so it sorts them itself (OwnMesher.sortTranslucent) and sets the sorted index buffer here.
 */
@Mixin(MeshData.class)
public interface OwnMeshDataAccess {
	@Accessor("indexBuffer")
	void mcopt$setIndexBuffer(ByteBufferBuilder.Result indexBuffer);
}
