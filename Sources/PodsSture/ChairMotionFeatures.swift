// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import simd

/// 梯度提升树沿用训练时的特征顺序。统计量从当前帧向前最多看 4 秒。
nonisolated struct ChairMotionFeatures: Sendable {
    private struct Row: Sendable {
        var sample: ChairSample = .zero
        var axes: SIMD8<Float> = .zero
        var rotationSpeed: Float = 0
        var gait: SIMD4<Float> = .zero

        subscript(_ i: Int) -> Float { i == 8 ? rotationSpeed : axes[i] }
    }

    private var frames = ChairWindow(100, filling: Row())
    private var count = 0
    private var pitchMemory = 0.0
    private static let decay = exp(-0.04 / 3)
    private static let intervals = [(100, 0), (75, 0), (50, 0), (25, 0), (50, 25), (50, 50)]
    private static let products = [(1, 2), (1, 3), (2, 3), (4, 5), (0, 5), (6, 3), (7, 8)]

    mutating func append(_ sample: ChairSample) -> SIMD8<Float> {
        let a = sample.acceleration
        let r = sample.rotation
        let previous = count == 0 ? sample : frames[0].sample
        // 这一列是训练集使用的角速度滤波特征。不能替换成手机实测的重力投影。
        let offset = 0.02 * Double(r.x)
        let filtered = pitchMemory + offset
        pitchMemory = offset + Self.decay * filtered
        let angle = Double.pi / 18 - filtered
        let projection = Float(Double(a.z) * cos(angle) - Double(a.y) * sin(angle))
        let energy = simd_length(a)
        let spin = simd_length(r)
        let difference = SIMD4<Float>(energy, spin, simd_length(a - previous.acceleration),
                                      simd_length(r - previous.rotation))
        let axes = SIMD8<Float>(a.x, a.y, a.z, r.x, r.y, r.z, projection, energy)
        let spin64 = SIMD3<Double>(r)
        frames.append(Row(sample: sample, axes: axes, rotationSpeed: Float(simd_length(spin64)), gait: difference))
        count = min(100, count + 1)
        return SIMD8<Float>(a.x, a.y, a.z, r.x, r.y, r.z, energy, spin)
    }

    // 树训练时不足一窗用首帧延长，节律相关性则在最左端补零。两个边界不可混用。
    private func row(_ age: Int) -> Row { frames[min(age, count - 1)] }

    func action() -> [Float] {
        var result = [Float](repeating: 0, count: 320)
        var offset = 0
        for (width, skip) in Self.intervals {
            let n = Float(width)
            let first = width + skip - 1
            for axis in 0..<9 {
                var total: Float = 0
                var maximum = -Float.infinity
                var minimum = Float.infinity
                var peak = -Float.infinity
                var valley = Float.infinity
                var slope: Float = 0
                var difference: Float = 0
                var previous = row(first)[axis]
                for i in 0..<width {
                    let x = row(first - i)[axis]
                    total += x
                    maximum = max(x, maximum)
                    minimum = min(x, minimum)
                    slope += x * (Float(2 * i - width + 1) / (n - 1))
                    if width >= 75 {
                        peak = max(total, peak)
                        valley = min(total, valley)
                        difference += abs(x - previous)
                        previous = x
                    }
                }
                let mean = total / n
                var variance: Float = 0
                for i in 0..<width {
                    let d = row(first - i)[axis] - mean
                    variance += d * d
                }
                result[offset + axis] = mean
                result[offset + 9 + axis] = sqrt(variance / n)
                result[offset + 18 + axis] = maximum
                result[offset + 27 + axis] = minimum
                result[offset + 36 + axis] = slope
                if width >= 75 {
                    result[offset + 45 + axis] = difference / (n - 1)
                    result[offset + 54 + axis] = peak - valley
                }
            }
            offset += 45
            if width >= 75 {
                offset += 18
                for (a, b) in Self.products {
                    var product: Float = 0
                    for i in 0..<width {
                        let frame = row(first - i)
                        product += frame[a] * frame[b]
                    }
                    result[offset] = product / n
                    offset += 1
                }
            }
        }
        return result
    }

    /// 复用动作树第一窗的角速度累加极差。这里比较耳机局部轴的变化幅度，不能当作人体转向角。
    func hasDominantSideRotation(_ action: [Float]) -> Bool {
        // 必须有完整四秒，短窗中复制的首帧可能人为放大旋转。
        guard count == 100 else { return false }
        let pitch = action[54 + 3] / 25
        let side = action[54 + 4] / 25
        return side > .pi / 2 && side > 2 * pitch
    }

    /// 最近四秒第一轴的角速度均值积分，抑制长时间俯身取物。它只近似头部俯仰变化。
    func hasSustainedTilt(_ action: [Float]) -> Bool {
        count == 100 && abs(action[3] * 4) > .pi / 3
    }

    /// 局部三轴积分的合成极差。往复颠簸会部分抵消，不等同于绝对朝向。
    func rotationSpan(_ action: [Float]) -> Double {
        guard count == 100 else { return 0 }
        return Double(simd_length(SIMD3(action[57], action[58], action[59]))) / 25
    }

    struct ShortStep: Sendable {
        let accelerating: Bool
        let varyingRotation: Bool
    }

    /// 复用步态树的 0.8 秒加速度均方根和两档均值。与前 1.6 秒的整体水平比较，区分起步和余振。
    func shortStep(gait: [Float], action: [Float]) -> ShortStep? {
        guard count >= 20, gait[8] > 0.08 else { return nil }
        // 动作树第 4 窗是最近 1 秒。单向转头时，角速度均值的模接近模的均值。
        // 不足一秒时树会复制首帧，不能据此提前推翻坐姿。
        let offset = 70 + 70 + 45
        let rotation = SIMD3(action[offset + 3], action[offset + 4], action[offset + 5])
        let varying = count >= 25 && simd_length(rotation) < 0.90 * action[offset + 8]
        return ShortStep(accelerating: count >= 40 && gait[0] > 1.25 * gait[28], varyingRotation: varying)
    }

    func gait() -> [Float] {
        var result = [Float]()
        result.reserveCapacity(108)
        func emit(_ v: SIMD4<Float>) {
            result.append(v.x)
            result.append(v.y)
            result.append(v.z)
            result.append(v.w)
        }
        for width in [20, 40, 80] {
            var total = SIMD4<Float>.zero
            var squares = SIMD4<Float>.zero
            var peak = SIMD4<Float>.zero
            var low = SIMD4<Float>(repeating: .infinity)
            var block = SIMD4<Float>.zero
            for i in 0..<width {
                let v = row(width - i - 1).gait
                total += v
                squares += v * v
                peak = simd_max(peak, v)
                if i % (width / 4) == 0 { block = .zero }
                block += v
                if (i + 1) % (width / 4) == 0 {
                    block /= Float(width / 4)
                    low = simd_min(low, block)
                }
            }
            let mean = total / Float(width)
            let rms = (squares / Float(width)).squareRoot()
            var variance = SIMD4<Float>.zero
            for i in (0..<width).reversed() {
                let change = row(i).gait - mean
                variance += change * change
            }
            emit(mean)
            emit((variance / Float(width)).squareRoot())
            emit(rms)
            emit(peak)
            emit(low)
            emit(low / (rms + 0.0001))
            emit(block / (rms + 0.0001))
        }
        for lag in [8, 11, 14, 17, 20, 25] {
            var m = SIMD4<Float>.zero
            var n = SIMD4<Float>.zero
            for i in (0..<40).reversed() {
                m += row(i).gait
                n += row(i + lag).gait
            }
            m /= 40
            n /= 40
            var x = SIMD4<Float>.zero
            var y = SIMD4<Float>.zero
            var cross = SIMD4<Float>.zero
            for i in (0..<40).reversed() {
                let a = row(i).gait - m
                let b = row(i + lag).gait - n
                x += a * a
                y += b * b
                cross += a * b
            }
            emit((cross / 40) / ((x / 40) * (y / 40) + 1e-12).squareRoot())
        }
        return result
    }

    /// 短停后是否重新出现相同节律。分别计算加速度与角速度的去均值相关性。
    func rhythm() -> SIMD4<Float> {
        var confidence: Float = -1
        var meanA = SIMD3<Float>.zero
        var meanR = SIMD3<Float>.zero
        for i in (0..<30).reversed() {
            meanA += frames[i].sample.acceleration
            meanR += frames[i].sample.rotation
        }
        meanA /= 30
        meanR /= 30
        for lag in 9...34 {
            var otherA = SIMD3<Float>.zero
            var otherR = SIMD3<Float>.zero
            for i in (0..<30).reversed() {
                otherA += frames[i + lag].sample.acceleration
                otherR += frames[i + lag].sample.rotation
            }
            otherA /= 30
            otherR /= 30
            var first = SIMD2<Float>.zero
            var second = SIMD2<Float>.zero
            var cross = SIMD2<Float>.zero
            for i in (0..<30).reversed() {
                let a = frames[i].sample.acceleration - meanA
                let b = frames[i + lag].sample.acceleration - otherA
                let r = frames[i].sample.rotation - meanR
                let s = frames[i + lag].sample.rotation - otherR
                first += SIMD2(simd_dot(a, a), simd_dot(r, r))
                second += SIMD2(simd_dot(b, b), simd_dot(s, s))
                cross += SIMD2(simd_dot(a, b), simd_dot(r, s))
            }
            let v = cross / ((first + 1e-9) * (second + 1e-9)).squareRoot()
            confidence = max(confidence, 0.65 * v.x + 0.35 * v.y)
        }
        var low = Float.infinity
        var high: Float = 0
        var sum: Float = 0
        for part in 0..<5 {
            var energy: Float = 0
            for i in 0..<10 { energy += frames[49 - part * 10 - i].gait.x }
            energy /= 10
            low = min(low, energy)
            high = max(high, energy)
            sum += energy
        }
        return SIMD4(confidence, low, high, sum / 5)
    }
}
