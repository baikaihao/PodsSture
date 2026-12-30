// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, AirPodsPosture by PodsStats（baikaihao） https://github.com/baikaihao/AirPodsPosture

import Foundation

/// 以传感器时钟重采样，不使用墙钟或回调间距。所有插值和滤波都要等右端样本真实到达。
nonisolated struct ChairSignalProcessor {
    private typealias Vector = SIMD8<Double>
    private typealias Input = (time: Double, value: Vector)
    // 50 Hz 下的九抽头 Hamming 窗低通，截止频率 12 Hz。对称系数让各轴保持相同的相位延迟。
    private static let kernel = [-0.00157788041194943, -0.02230476858166338, 0.010735344175978115,
                                 0.2739550690446915, 0.47838447154588654]
    private var filter = ChairWindow(9, filling: Vector.zero)
    private var startup = [Input]()
    private var previous: Input?
    private var origin = 0.0
    private var rate = 0
    private var index = 0

    mutating func append(_ frame: ChairMotionFrame, emit: (ChairSample, Double) -> Void) {
        guard frame.valid else { return }
        if let last = previous?.time ?? startup.last?.time {
            guard frame.time > last else { return }
            if frame.time - last > ChairMotionTracker.maximumFrameGap { self = ChairSignalProcessor() }
        }
        let a = frame.sample.acceleration
        let w = frame.sample.rotation
        let raw = Vector(SIMD8<Float>(a.x, a.y, a.z, w.x, w.y, w.z, 0, 0))
        let input = (frame.time, raw)
        if rate == 0 {
            // 用首三个间隔的中位数选原生频率，首帧后偶尔丢一帧不能让整次会话绕过低通。
            startup.append(input)
            guard startup.count == 4 else { return }
            let short = (1...3).filter { startup[$0].time - startup[$0 - 1].time < 0.030 }
            rate = short.count >= 2 ? 50 : 25
            origin = startup[0].time
            filter = ChairWindow(9, filling: startup[0].value)
            for point in startup { process(point, emit: emit) }
            startup.removeAll()
        } else {
            process(input, emit: emit)
        }
    }

    private mutating func process(_ input: Input, emit: (ChairSample, Double) -> Void) {
        let left = previous ?? input
        let dt = input.time - left.time
        defer { previous = input }
        // 以整数序号计算目标时刻，避免长会话中反复加 0.02 秒造成时钟漂移。
        while origin + Double(index) / Double(rate) <= input.time + 1e-7 {
            let at = origin + Double(index) / Double(rate)
            let fraction = dt == 0 ? 1 : min(1, max(0, (at - left.time) / dt))
            let value = left.value + (input.value - left.value) * fraction
            let sample: Vector
            let center: Double
            defer { index += 1 }
            if rate == 50 {
                filter.append(value)
                guard index >= 4, index.isMultiple(of: 2) else { continue }
                var filtered = filter[4] * Self.kernel[4]
                for i in 0..<4 { filtered += (filter[i] + filter[8 - i]) * Self.kernel[i] }
                sample = filtered
                // 波形中心比当前帧早 80 ms。历史计时仍使用收到确认的当前帧。
                center = at - 0.08
            } else {
                sample = value
                center = at
            }
            let v = SIMD8<Float>(sample)
            emit(ChairSample(acceleration: SIMD3(v[0], v[1], v[2]), rotation: SIMD3(v[3], v[4], v[5])), center)
        }
    }
}
