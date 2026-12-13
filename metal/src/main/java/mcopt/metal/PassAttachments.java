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
package mcopt.metal;

import com.mojang.renderpearl.api.commands.RenderPassDescriptor;
import com.mojang.renderpearl.api.pipeline.RenderPassLayout;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import it.unimi.dsi.fastutil.bytes.ByteList;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Optional;
import java.util.OptionalDouble;
import org.joml.Vector4fc;
import org.jspecify.annotations.Nullable;

/**
 * (26.4) A render pass is a {@link RenderPassLayout} (attachments with formats, one or more subpasses naming which of them
 * each draws into or reads) plus one {@link RenderPassDescriptor.Attachment} per layout attachment. The backend draws one
 * subpass at a time into its color and depth attachments, as 26.3's descriptor had them: this is that view of a subpass.
 *
 * <p>An attachment's clear value and load flag belong to its first use in the pass: a subpass that is not where the attachment
 * is first used loads it (an earlier subpass wrote it).
 */
public final class PassAttachments {
	/** An attachment of one subpass: its view, its clear value at this subpass (empty: none), and whether it loads otherwise. */
	public record Attachment<T>(GpuTextureView textureView, T clearValue, boolean load) {
	}

	private PassAttachments() {
	}

	/** Inspect the sole color attachment before a redirect. Its first use is necessarily subpass zero. */
	public static RenderPassDescriptor.@Nullable Attachment singleColor(RenderPassDescriptor d) {
		ByteList indices = d.layout().subpass(0).colorAttachments();
		if (indices.size() != 1) return null;
		int a = indices.getByte(0);
		return a == RenderPassLayout.ATTACHMENT_UNUSED ? null : d.attachments().get(a);
	}

	/** The first subpass's color attachments (null where the subpass leaves a color target unused). */
	public static List<@Nullable Attachment<Optional<Vector4fc>>> colors(RenderPassDescriptor d) {
		return colors(d, 0);
	}

	/** The first subpass's depth attachment, or null. */
	public static @Nullable Attachment<OptionalDouble> depth(RenderPassDescriptor d) {
		return depth(d, 0);
	}

	public static List<@Nullable Attachment<Optional<Vector4fc>>> colors(RenderPassDescriptor d, int subpass) {
		RenderPassLayout layout = d.layout();
		ByteList indices = layout.subpass(subpass).colorAttachments();
		if (indices.isEmpty()) return List.of();
		List<@Nullable Attachment<Optional<Vector4fc>>> out = new ArrayList<>(indices.size());
		for (int i = 0; i < indices.size(); i++) {
			int a = indices.getByte(i);
			if (a == RenderPassLayout.ATTACHMENT_UNUSED) {
				out.add(null);
				continue;
			}
			RenderPassDescriptor.Attachment attachment = d.attachments().get(a);
			boolean first = subpass == 0 || firstUse(layout, a) == subpass;
			RenderPassDescriptor.Attachment.ClearValue clear = first ? attachment.clearValue() : null;
			out.add(new Attachment<>(attachment.textureView(), clear != null ? Optional.of(clear.color()) : Optional.empty(), !first || attachment.load()));
		}
		return Collections.unmodifiableList(out);
	}

	public static @Nullable Attachment<OptionalDouble> depth(RenderPassDescriptor d, int subpass) {
		RenderPassLayout layout = d.layout();
		int a = layout.subpass(subpass).depthStencilAttachment();
		if (a == RenderPassLayout.ATTACHMENT_UNUSED) return null;
		RenderPassDescriptor.Attachment attachment = d.attachments().get(a);
		boolean first = subpass == 0 || firstUse(layout, a) == subpass;
		RenderPassDescriptor.Attachment.ClearValue clear = first ? attachment.clearValue() : null;
		return new Attachment<>(attachment.textureView(), clear != null ? OptionalDouble.of(clear.depth()) : OptionalDouble.empty(), !first || attachment.load());
	}

	/** Whether the pass has more than one subpass (the backend's plain path: no redirects, delegates or lazy clears). */
	public static boolean multiSubpass(RenderPassDescriptor d) {
		return d.layout().subpasses().size() > 1;
	}

	/**
	 * Attachments of the pass whose first use is as an input attachment (read before any subpass wrote them): their clear, if
	 * any, has to be in memory before the pass starts. Vanilla's layouts have none.
	 */
	static List<RenderPassDescriptor.Attachment> readFirst(RenderPassDescriptor d) {
		RenderPassLayout layout = d.layout();
		List<RenderPassDescriptor.Attachment> out = new ArrayList<>();
		for (int a = 0; a < d.attachments().size(); a++) {
			int first = firstUse(layout, a);
			if (first >= 0 && layout.subpass(first).inputAttachments().contains((byte) a)) out.add(d.attachments().get(a));
		}
		return out;
	}

	/** The index of the first subpass that uses attachment a (as color, depth or input), -1 when none does. */
	static int firstUse(RenderPassLayout layout, int a) {
		List<RenderPassLayout.Subpass> subpasses = layout.subpasses();
		for (int s = 0; s < subpasses.size(); s++) {
			RenderPassLayout.Subpass sp = subpasses.get(s);
			if (sp.depthStencilAttachment() == a || sp.colorAttachments().contains((byte) a) || sp.inputAttachments().contains((byte) a)) return s;
		}
		return -1;
	}
}
