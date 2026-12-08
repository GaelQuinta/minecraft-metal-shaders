// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Reference image (mcopt.shade.ptgi.test.reference, mcgireference.h). While the camera and the scene hold still, each
// frame's raw traced radiance is added to a per-texel float sum, and the mean is what composition shows in place of the
// filtered image: the estimator's own mean, converging as one over the square root of the frame count. Runs in its own
// encoder after the trace; nothing else reads or writes these textures.
struct GiReferenceFrame {
	uint2 size;
	uint first;      // this frame starts the sum
	uint accumulate; // add this frame (0 once the count is capped: the mean holds)
};
kernel void gi_reference_accumulate(constant GiReferenceFrame &f [[buffer(0)]],
                                    texture2d<half, access::read> raw [[texture(0)]],
                                    texture2d<float, access::read_write> sum [[texture(1)]],
                                    texture2d<half, access::write> mean [[texture(2)]],
                                    uint2 xy [[thread_position_in_grid]]) {
	if (any(xy >= f.size)) return;
	// rgb: summed radiance; a: the frames in which this texel had a receiver (raw alpha is 0 where it had none).
	float4 total = f.first ? float4(0) : sum.read(xy);
	if (f.accumulate) {
		half4 x = raw.read(xy);
		if (x.a >= .5h) total += float4(float3(x.rgb), 1);
		sum.write(total, xy);
	}
	// A correctly rounded divide, so a CPU mean of the same frames gives the same bits.
	float3 value = total.a > 0 ? precise::divide(total.rgb, float3(total.a)) : float3(0);
	mean.write(half4(half3(value), total.a > 0 ? 1.h : 0.h), xy);
}
