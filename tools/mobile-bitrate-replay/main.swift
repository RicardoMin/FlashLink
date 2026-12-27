// SPDX-License-Identifier: GPL-3.0-only

// Compile alongside the production Swift policy and measurement types.
// Each two-column header starts a new session with an initial host readback.
var controller = AppleAdaptiveBitrate(ceiling: 0)
while let line = readLine() {
    let v = line.split(separator: " ").map { Int($0)! }
    if v.count == 2 {
        controller = AppleAdaptiveBitrate(ceiling: v[0])
        controller.read(v[1], now: 0)
        continue
    }
    let sample = AppleVideoWindow(
        durationMs: 1_000, received: v[2], rendered: v[3], missing: v[4], videoKbps: v[6],
        rttMs: v[1] < 0 ? nil : v[1], poor: v[8] != 0, decodeMs: v[5], decoded: v[2]
    )
    var target = 0
    if v[9] != 0 {
        controller.resetWindows(observingRTT: sample.rttMs)
    } else if let request = controller.sample(sample, fps: v[7], now: v[0]) {
        target = request
        controller.complete(v[11] == 1 ? controller.confirmed : request, now: v[0] + v[10])
    }
    print(target, controller.confirmed, controller.cuts, controller.rises, controller.reversals)
}
