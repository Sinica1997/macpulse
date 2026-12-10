import AppKit

enum ChartsRegressionTests {
    static func run() {
        func check(_ condition: Bool, _ message: String) {
            if !condition { fatalError(message) }
        }
        let dense: [ChartPoint] = (0..<1000).map { index in
            var point = ChartPoint(t: Double(index), value: 20, peak: 30)
            if index == 423 { point.value = 100 }
            if index == 424 { point.value = -10 }
            if index == 425 { point.peak = 150 }
            if index == 426 { point.peak = -20 }
            return point
        }
        let sampled = ChartSampling.reduced(dense, from: 0, to: 999, pixelWidth: 10)
        check(sampled.first?.t == 0 && sampled.last?.t == 999,
              "Chart sampling must retain both ends of the selected time range")
        for time in [423.0, 424, 425, 426] {
            check(sampled.contains { $0.t == time }, "Chart sampling must preserve independent mean and peak extrema")
        }
        check(sampled.count <= 66, "Continuous dense data must be bounded by the plot width")

        var interrupted = (0..<100).map { ChartPoint(t: Double($0), value: 10, peak: 20, gap: false) }
        interrupted[23].gap = true
        interrupted[45].value = nil
        interrupted[46].value = nil
        interrupted[47].value = nil
        interrupted[68].value = nil
        interrupted[68].peak = nil
        let segments = ChartSampling.reduced(interrupted, from: 0, to: 99, pixelWidth: 1)
        check(segments.contains { $0.t == 23 && $0.gap }, "Sampling must retain a collection gap inside a pixel column")
        for time in [22.0, 44, 45, 47, 48, 67, 68, 69] {
            check(segments.contains { $0.t == time }, "Sampling must retain boundaries around missing readings")
        }
        check(segments.contains { $0.t == 45 && $0.value == nil && $0.peak == 20 },
              "A missing mean must preserve a separately available peak")

        let clipped = ChartSampling.reduced(dense, from: 800, to: 900, pixelWidth: 2)
        check(clipped.first?.t == 800 && clipped.last?.t == 900,
              "Sampling a later time range must retain the latest readings")
        let disordered = [dense[900], dense[100], ChartPoint(t: .nan, value: 1), dense[500]]
        let ordered = ChartSampling.ordered(disordered)
        check(ordered.map(\.t) == [100, 500, 900], "Chart search must normalize timestamps once before binary lookup")
        check(ChartSampling.nearest(ordered, time: 499)?.t == 500, "Hover must find the nearest timestamp")
        check(ChartSampling.nearest(ordered, time: 300)?.t == 100, "Equal hover distances must prefer the earlier timestamp")
        check(ChartSampling.nearest(ordered, time: -1)?.t == 100
              && ChartSampling.nearest(ordered, time: 1000)?.t == 900, "Hover lookup must handle range boundaries")
        check(ChartSampling.nearest([], time: 0) == nil, "Empty data must have no hover reading")

        let buckets = ChartSampling.aggregated(dense, from: 0, to: 1000, buckets: 10)
        check(buckets.count == 10, "Aggregated sampling must draw one point per bucket for continuous data")
        check(buckets.map(\.peak).contains(150) && buckets.contains { abs(($0.value ?? 0) - 20.5) < 0.01 },
              "Aggregation must keep the bucket's highest peak and average the means")
        let bucketed = ChartSampling.aggregated(interrupted, from: 0, to: 100, buckets: 2)
        check(bucketed.contains { $0.gap } && bucketed.contains { $0.value == nil },
              "Aggregation must not join across collection gaps or missing readings")
        check(ChartSampling.aggregated(Array(dense[0..<5]), from: 0, to: 1000, buckets: 10).count == 5,
              "Sparse data must be drawn unchanged")
        check(ChartCadence.interval(range: 3600, plotWidth: 480) == 30, "A 1-hour chart must redraw at most every 30 seconds")
        check(ChartCadence.interval(range: 86_400, plotWidth: 480) == 360,
              "Longer ranges must redraw once the curve moves by 2pt")
        check(ChartCadence.interval(range: 3600, plotWidth: 480, minimum: 60) == 60, "Callers may require a longer interval")

        var rendering = ChartRenderState()
        let first = rendering.begin()!
        check(rendering.begin() == nil, "A chart must allow only one bitmap render in flight")
        for _ in 0..<100 { rendering.invalidate() }
        check(!rendering.finish(first, success: true) && !rendering.isCurrent,
              "A completed bitmap must be discarded after its data or geometry changes")
        let latest = rendering.begin()!
        check(latest == rendering.revision, "Updates during a render must coalesce to the latest revision")
        check(!rendering.finish(first, success: true) && rendering.begin() == nil,
              "A duplicate old completion must not release a newer render")
        check(rendering.finish(latest, success: true) && rendering.isCurrent,
              "Only the accepted revision may enable hover readings")
        rendering.invalidate()
        let failed = rendering.begin()!
        check(!rendering.finish(failed, success: false) && rendering.begin() == nil,
              "A failed bitmap must not create an automatic retry loop")
        rendering.invalidate()
        check(rendering.begin() != nil, "New data must remain renderable after an earlier bitmap failure")
    }
}
