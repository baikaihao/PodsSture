// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Accelerate
import Foundation

/// 左侧补零的单步卷积。每层只保留下一次计算还会用到的输入，卷积核按时间和通道展开。
private nonisolated struct ChairConvolution: Sendable {
    private let weight: [Float]
    private let bias: [Float]
    private let taps: Int
    private let dilation: Int
    private var history: ChairWindow<[Float]>
    private var buffer: [Float]

    init(_ input: inout ChairModelReader, _ from: Int, _ to: Int, _ taps: Int = 1, dilation: Int = 1) throws {
        guard try input.integer(UInt16.self) == to, try input.integer(UInt16.self) == from,
              try input.integer(UInt16.self) == taps else { throw CocoaError(.fileReadCorruptFile) }
        weight = try input.floats(from * to * taps)
        bias = try input.floats(to)
        self.taps = taps
        self.dilation = dilation
        history = ChairWindow((taps - 1) * dilation + 1, filling: [Float](repeating: 0, count: from))
        buffer = [Float](repeating: 0, count: from * taps)
    }

    private static func silu(_ x: Float) -> Float { x / (1 + expf(-x)) }

    var silence: [Float] { bias.map(Self.silu) }

    mutating func push(_ sample: [Float]) { history.append(sample) }

    mutating func output() -> [Float] {
        var offset = 0
        for i in (0..<taps).reversed() {
            let row = history[i * dilation]
            for value in row {
                buffer[offset] = value
                offset += 1
            }
        }
        return project(buffer)
    }

    mutating func step(_ sample: [Float]) -> [Float] {
        if taps == 1 { return project(sample) }
        push(sample)
        return output()
    }

    func project(_ x: [Float], residual: [Float]? = nil, linear: Bool = false) -> [Float] {
        precondition(x.count * bias.count == weight.count)
        var result = [Float](repeating: 0, count: bias.count)
        vDSP_mmul(weight, 1, x, 1, &result, 1, vDSP_Length(bias.count), 1, vDSP_Length(x.count))
        for i in result.indices {
            let value = result[i] + bias[i] + (residual?[i] ?? 0)
            result[i] = linear ? value : Self.silu(value)
        }
        return result
    }
}

private nonisolated struct ChairResidualStack: Sendable {
    private struct Block: Sendable {
        var temporal: ChairConvolution
        let mix: ChairConvolution
    }

    private var blocks: [Block]
    private let head: ChairConvolution
    private let widths: [Int]

    init(_ input: inout ChairModelReader, channels: Int, dilations: [Int], widths: [Int]) throws {
        blocks = try dilations.map {
            try Block(temporal: ChairConvolution(&input, channels, channels, 3, dilation: $0),
                      mix: ChairConvolution(&input, channels, channels))
        }
        self.widths = widths
        head = try ChairConvolution(&input, channels, widths.reduce(0, +))
    }

    mutating func predict(_ input: [Float]) -> [Double] {
        var x = input
        for i in blocks.indices {
            let y = blocks[i].temporal.step(x)
            x = blocks[i].mix.project(y, residual: x)
        }
        return ChairNetworks.probabilities(head.project(x, linear: true), widths)
    }
}

private nonisolated struct ChairRawBranch: Sendable {
    let embed: ChairConvolution
    var stack: ChairResidualStack

    init(_ input: inout ChairModelReader) throws {
        embed = try ChairConvolution(&input, 40, 48)
        stack = try ChairResidualStack(&input, channels: 48, dilations: [1, 2, 4, 8], widths: [3, 8, 34])
    }

    mutating func predict(_ block: [Float]) -> [Double] {
        stack.predict(embed.project(block))
    }
}

private nonisolated struct ChairMotionBranch: Sendable {
    var local: ChairConvolution
    let embed: ChairConvolution
    var stack: ChairResidualStack

    init(_ input: inout ChairModelReader, support: Bool) throws {
        local = try ChairConvolution(&input, 8, 32, 11)
        embed = try ChairConvolution(&input, 72, 64)
        stack = try ChairResidualStack(&input, channels: 64, dilations: [1, 2, 4, 2, 4, 8],
                                       widths: support ? [3, 8, 34, 3, 3, 2] : [3, 8, 34, 3])
    }

    mutating func predict(_ summary: [Float]) -> [Double] {
        stack.predict(embed.project(local.output() + summary))
    }
}

/// 四个输出区间依次为起坐、活动类别、细分动作及可选的步态和姿态头。各头单独归一化。
nonisolated struct ChairScores: Sendable {
    let primary: [Double]
    let motion: [Double]
    let support: [Double]
    var transition: [Double]?

    // 两个动作网络的行走分数。与步态树分开保留，避免拿树自身或恢复分数作佐证。
    var movement: Double { (support[52] + support[46] + motion[46]) / 3 }
}

nonisolated struct ChairNetworks: Sendable {
    var transition: ChairTransitionNetwork?
    private var cnn: [ChairConvolution]
    private var rawA: ChairRawBranch
    private var rawB: ChairRawBranch
    private var shapeLocal: ChairConvolution
    private var shapeStride: ChairConvolution
    private let shapeEmbed: ChairConvolution
    private var shapeStack: ChairResidualStack
    private var motion: ChairMotionBranch
    private var support: ChairMotionBranch
    private var shapeSummary = ChairWindow(11, filling: SIMD8<Float>.zero)
    private var motionSummary = ChairWindow(12, filling: SIMD8<Float>.zero)

    init(from input: inout ChairModelReader) throws {
        cnn = try [
            ChairConvolution(&input, 8, 32, 7), ChairConvolution(&input, 32, 48, 9),
            ChairConvolution(&input, 48, 48, 5), ChairConvolution(&input, 48, 64, 5, dilation: 2),
            ChairConvolution(&input, 64, 48, 5, dilation: 2), ChairConvolution(&input, 48, 3)
        ]
        rawA = try ChairRawBranch(&input)
        rawB = try ChairRawBranch(&input)
        shapeLocal = try ChairConvolution(&input, 8, 32, 7)
        shapeStride = try ChairConvolution(&input, 32, 48, 10)
        // 这条支路在第一层前补 11 帧。第二层看到的前 5 帧已含第一层的偏置。
        for _ in 0..<5 { shapeStride.push(shapeLocal.silence) }
        shapeEmbed = try ChairConvolution(&input, 80, 64)
        shapeStack = try ChairResidualStack(&input, channels: 64, dilations: [1, 2, 4, 4, 8], widths: [3, 8, 34])
        motion = try ChairMotionBranch(&input, support: false)
        support = try ChairMotionBranch(&input, support: true)
    }

    fileprivate static func probabilities(_ values: [Float], _ widths: [Int]) -> [Double] {
        var start = 0
        var answer = [Double](repeating: 0, count: values.count)
        for width in widths {
            let range = start..<(start + width)
            let maximum = values[range].max() ?? 0
            var sum = 0.0
            for i in range {
                answer[i] = exp(Double(values[i] - maximum))
                sum += answer[i]
            }
            for i in range { answer[i] /= sum }
            start += width
        }
        return answer
    }

    /// 每次消耗五个 25 Hz 采样。位置顺序与训练文件相同，线加速度预先放大十倍。
    mutating func predict(_ samples: [SIMD8<Float>], tree: [Double]) -> ChairScores {
        var flat = [Float]()
        flat.reserveCapacity(40)
        var shapeSum = SIMD8<Float>.zero
        var motionSum = SIMD8<Float>.zero
        var rawSum = SIMD8<Float>.zero
        for sample in samples {
            var scaled = sample
            for i in 0..<3 { scaled[i] *= 10 }
            scaled[6] = sqrt(scaled[0] * scaled[0] + scaled[1] * scaled[1] + scaled[2] * scaled[2])
            rawSum += scaled
            let raw = (0..<8).map { scaled[$0] }
            flat.append(contentsOf: raw)
            let local = cnn[0].step(raw)
            cnn[1].push(local)
            var shape = SIMD8<Float>.zero
            var signal = SIMD8<Float>.zero
            for i in 0..<8 {
                shape[i] = asinhf(scaled[i] * 1.5)
                signal[i] = asinhf(scaled[i])
            }
            shapeSum += shape
            motionSum += signal
            let shapeVector = shapeLocal.step((0..<8).map { shape[$0] })
            shapeStride.push(shapeVector)
            let signalVector = (0..<8).map { signal[$0] }
            motion.local.push(signalVector)
            support.local.push(signalVector)
        }
        var compact = cnn[1].output()
        for i in 2...4 { compact = cnn[i].step(compact) }
        let basic = Self.probabilities(cnn[5].project(compact, linear: true), [3])
        let a = rawA.predict(flat)
        let b = rawB.predict(flat)
        shapeSummary.append(shapeSum / 5)
        motionSummary.append(motionSum / 5)
        let shapeInput = shapeStride.output() + Self.describe(shapeSummary, shape: true)
        let c = shapeStack.predict(shapeEmbed.project(shapeInput))
        var base = [Double](repeating: 0, count: 45)
        for i in 0..<45 {
            let sum = a[i] + b[i] + c[i]
            base[i] = i < 3 ? (sum + basic[i] + tree[i]) / 5 : sum / 3
        }
        var detail = Self.describe(motionSummary, shape: false)
        let mean = rawSum / 5
        for i in 0..<8 {
            var ripple: Float = 0
            for j in 0..<5 { ripple += abs(flat[8 * j + i] - mean[i]) }
            detail.append(ripple / 5)
        }
        return ChairScores(primary: base, motion: motion.predict(detail), support: support.predict(detail),
                           transition: transition?.predict(samples))
    }

    private static func describe(_ history: ChairWindow<SIMD8<Float>>, shape: Bool) -> [Float] {
        func mean(_ width: Int, _ skip: Int) -> SIMD8<Float> {
            var total = SIMD8<Float>.zero
            for age in (skip..<(skip + width)).reversed() { total += history[age] }
            return total / Float(width)
        }
        let fast = mean(3, 0)
        let slow = mean(6, 0)
        // 两组网络在训练时采用相反的差分方向，慢分支的回看偏移也不同。
        let first = shape ? mean(3, 3) - fast : fast - mean(3, 3)
        let second = shape ? mean(6, 5) - slow : slow - mean(6, 6)
        var output = [Float]()
        output.reserveCapacity(32)
        for v in [history[0], slow, first, second] {
            for i in 0..<8 { output.append(v[i]) }
        }
        return output
    }
}

/// 用独立的六轴时间窗复核起坐。训练时按身体升降时刻对齐，运行时只读取当前和过去的耳机帧。
nonisolated struct ChairTransitionNetwork: Sendable {
    private var start: ChairConvolution
    private var layers: [ChairConvolution]
    private let head: ChairConvolution

    init(data: Data) throws {
        var reader = ChairModelReader(data: data, offset: 0)
        start = try ChairConvolution(&reader, 8, 32, 10)
        layers = try [1, 2, 3, 1].map { try ChairConvolution(&reader, 32, 32, 5, dilation: $0) }
        head = try ChairConvolution(&reader, 32, 10)
        guard reader.offset == data.count else { throw CocoaError(.fileReadCorruptFile) }
    }

    mutating func predict(_ samples: [SIMD8<Float>]) -> [Double] {
        let scale = SIMD8<Float>(20, 20, 20, 2.5, 2.5, 2.5, 12, 1.6)
        for sample in samples {
            start.push((0..<8).map { asinhf(sample[$0] * scale[$0]) })
        }
        var x = start.output()
        for i in layers.indices {
            // 这里先激活再加残差，与主网络的顺序不同。
            let y = layers[i].step(x)
            for j in x.indices { x[j] += y[j] }
        }
        return ChairNetworks.probabilities(head.project(x, linear: true), [7, 3])
    }
}
