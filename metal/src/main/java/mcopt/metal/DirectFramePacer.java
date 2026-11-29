// Copyright 2026 mcopt-shade contributors. Apache-2.0.
package mcopt.metal;

import java.util.Arrays;

/** Keeps the next real frame's input close to the time the GPU can begin rendering it. */
final class DirectFramePacer {
	private static final int HISTORY = 16;
	private final double[] gpuSeconds = new double[HISTORY];
	private final double[] cpuSeconds = new double[HISTORY];
	private final double[] sorted = new double[HISTORY];
	private int gpuCount, cpuCount, gpuIndex, cpuIndex;
	private double previousGpuEnd, submittedAt;
	private boolean active;

	void suspend() {
		if (!active) return;
		active = false;
		Latency.trackPacing = false;
		gpuCount = cpuCount = gpuIndex = cpuIndex = 0;
		previousGpuEnd = 0;
	}

	void submitted() {
		double now = Native.hostSeconds();
		if (now - submittedAt > .25) suspend();
		active = Latency.trackPacing = true;
		submittedAt = now;
		double cost = (System.nanoTime() - Latency.lastPollNs) * 1e-9;
		if (cost > 0 && cost < .12) {
			cpuSeconds[cpuIndex] = cost;
			cpuIndex = (cpuIndex + 1) % HISTORY;
			cpuCount = Math.min(cpuCount + 1, HISTORY);
		}
	}

	void completed(double start, double end) {
		double cost = end - start;
		if (!active || cost <= 0 || cost > .25) return;
		// Metal can overlap commands or mark them started before a dependency clears.
		// Adjacent completion times bound the sustainable work of one real frame.
		double interval = end - previousGpuEnd;
		if (previousGpuEnd > 0 && interval > 0) cost = Math.min(cost, interval);
		previousGpuEnd = end;
		gpuSeconds[gpuIndex] = cost;
		gpuIndex = (gpuIndex + 1) % HISTORY;
		gpuCount = Math.min(gpuCount + 1, HISTORY);
	}

	void deferInput(long command) {
		if (gpuCount < 4 || cpuCount < 4 || previousGpuEnd == 0 || Native.cmdDone(command)) return;
		// The current command follows the retired one. Leave headroom for changing
		// simulation, upload and shading costs so the GPU can start the next frame on time.
		double gpu = quantile(gpuSeconds, gpuCount, .30);
		double cpu = quantile(cpuSeconds, cpuCount, .85);
		double estimatedEnd = Math.max(submittedAt, previousGpuEnd) + gpu;
		double deadline = estimatedEnd - cpu - Math.max(.0008, gpu * .075);
		double remaining = deadline - Native.hostSeconds();
		if (remaining <= .0003 || remaining > .060) return;
		do {
			Native.sleepPrecise((long)(Math.min(.002, remaining) * 1e9));
			remaining = deadline - Native.hostSeconds();
		} while (remaining > .0003 && !Native.cmdDone(command));
	}

	private double quantile(double[] samples, int count, double fraction) {
		System.arraycopy(samples, 0, sorted, 0, count);
		Arrays.sort(sorted, 0, count);
		return sorted[(int)((count - 1) * fraction)];
	}
}
