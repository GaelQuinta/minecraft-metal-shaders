// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal.shade;

import net.minecraft.client.CameraType;
import net.minecraft.client.Minecraft;

/**
 * Test aid for unattended runs, which cannot press F5: mcopt.shade.ptgi.test.camera=first|back|front sets the game's camera
 * type while the property is set (read live, every frame, from ShadePathGi), and clearing it gives the player's own type
 * back. Never saved: the options file keeps the player's choice. Unset, it costs one property read a frame.
 */
final class GiTestCamera {
	static final String KEY = "mcopt.shade.ptgi.test.camera";
	private static CameraType own; // the player's type while the test holds the camera, else null

	private GiTestCamera() {}

	static void frame() {
		String wanted = Live.s(KEY, "");
		Minecraft mc = Minecraft.getInstance();
		if (mc.options == null) return;
		CameraType type = switch (wanted) {
			case "first" -> CameraType.FIRST_PERSON;
			case "back" -> CameraType.THIRD_PERSON_BACK;
			case "front" -> CameraType.THIRD_PERSON_FRONT;
			default -> null;
		};
		if (type == null) {
			if (own != null) {
				mc.options.setCameraType(own);
				own = null;
			}
			return;
		}
		if (own == null) own = mc.options.getCameraType();
		if (mc.options.getCameraType() != type) mc.options.setCameraType(type);
	}
}
