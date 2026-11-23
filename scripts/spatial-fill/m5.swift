// Section m5: CPU cost of the tracker per frame (optimised build, like the app's).

import Foundation

func runPerformance(_ r: Report) throws {
    r.add("## M5: real-time cost\n\nTracker update per frame in CPU time (analysis 256×144, importance, warp, HUD detection, HUD table), this machine, optimised build, 60 fps clips with HUD. GPU time is measured by `SpatialFillGPUTests` in the app's tests; GPU/CPU agreement by the parity tests.\n\n| screen | clip | mean ms | p95 ms | max ms |\n|---|---|---|---|---|\n")
    var worstMean = 0.0
    for screen in screens {
        let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height))
        for clip in hudClips().prefix(2) {
            let frames = analysisFrames(clip)
            let tracker = SpatialFillTracker(params: SpatialFillStyle.balanced.params)
            var times: [Double] = []
            for (t, l) in frames {
                let start = clock()   // CPU time of this (single) thread: what the analysis queue spends
                tracker.update(luma: l, at: t, expansion: rr)
                times.append(Double(clock() - start) / Double(CLOCKS_PER_SEC) * 1000)
            }
            let s = times.sorted(), mean = times.reduce(0, +) / Double(times.count)
            worstMean = max(worstMean, mean)
            r.add("| \(screen.name) | \(clip.name) | \(f2(mean)) | \(f2(s[Int(Double(s.count - 1) * 0.95)])) | \(f2(s.last ?? 0)) |\n")
        }
    }
    r.add("\n")
    var load = [Double](repeating: 0, count: 3)
    getloadavg(&load, 3)
    r.add("Load average while measuring: \(f2(load[0])).\n\n")
    r.note("M5", "tracker CPU time per frame: worst mean \(f2(worstMean)) ms on this machine (load \(f2(load[0]))) (runs off the render thread; a frame is skipped if the last one is still being analysed)")
}
