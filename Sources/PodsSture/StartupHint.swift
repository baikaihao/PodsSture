// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import simd

/// 提取首窗和连续复核共用的方向、振动及步态证据。不要覆盖手动纠正、可续接的姿态，或向计时器注入姿态变化。
/// 信号要求是含重力向量的 50 Hz 耳机帧。
enum StartupHint {
    /// time 和 received 使用设备开机后的秒数。ear 为 1 或 2。
    /// 加速度已去重力，单位为 g。角速度用弧度每秒，重力向量使用 Core Motion 方向。
    struct Frame {
        let time: Double
        let received: Double
        let ear: UInt8
        let acceleration: SIMD3<Double>
        let rotation: SIMD3<Double>
        let gravity: SIMD3<Double>
    }

    struct Evidence {
        let angle: Double
        let sway: Bool
        let sustainedMotion: Bool
        let quietMotion: Bool
        // 让原生 50 Hz 检查和 25 Hz 时序模型重用完全相同的重采样输入。
        let acceleration: [SIMD3<Double>]
        let rotation: [SIMD3<Double>]
        let impact: Bool
        let verticalNoise: Bool
        let strongStride: Bool

        var proposesStanding: Bool { sustainedMotion || quietMotion || (sway && angle < 15) }
    }

    private typealias Vector = SIMD3<Double>
    private static let fir = [
        -0.00157788041194943, -0.02230476858166338, 0.010735344175978115,
        0.2739550690446915, 0.47838447154588654, 0.2739550690446915,
        0.010735344175978115, -0.02230476858166338, -0.00157788041194943
    ]

    /// 仅为用到的频率预建窗函数，所需的样本都在当前窗口内。直流项在加窗前去掉。
    private struct Spectrum {
        let weights: [[SIMD2<Double>]]
        init(count: Int, length: Int, last: Int) {
            var table = [[SIMD2<Double>]]()
            for k in 0...last {
                var row = [SIMD2<Double>]()
                for i in 0..<count {
                    let t = 2 * Double.pi * Double(i)
                    let window = 0.5 - 0.5 * cos(t / Double(count - 1))
                    let phase = Double(k) * t / Double(length)
                    row.append(SIMD2(cos(phase), sin(phase)) * window)
                }
                table.append(row)
            }
            weights = table
        }
        func power(_ values: [Vector], bins: Range<Int>) -> Vector {
            let mean = values.reduce(.zero, +) / Double(values.count)
            var sum = Vector.zero
            for k in bins {
                var re = Vector.zero
                var im = Vector.zero
                for i in values.indices {
                    let v = values[i] - mean
                    let coeff = weights[k][i]
                    re += v * coeff.x
                    im += v * coeff.y
                }
                sum += re * re + im * im
            }
            return sum
        }
    }

    private static let native = Spectrum(count: 123, length: 200, last: 95)
    private static let reduced = Spectrum(count: 60, length: 72, last: 36)

    /// 采集与接收时钟各截取 2.5 秒。首帧已积压超过半秒时不能当作即时建议。
    static func analyze(_ frames: [Frame]) -> Evidence? {
        let epsilon = 1e-8
        guard let first = frames.first, first.ear == 1 || first.ear == 2,
              first.received - first.time <= 0.50 + epsilon else { return nil }
        var repeats = 0
        var raw = [Frame]()
        var tilt = [Double]()
        for f in frames {
            if f.received - first.received >= 2.5 || f.time - first.time >= 2.5 { break }
            guard f.time.isFinite, f.received.isFinite, f.received >= f.time else { return nil }
            guard f.ear == first.ear, (0.9...1.1).contains(simd_length(f.gravity)),
                  simd_length(f.acceleration) <= 100, simd_length(f.rotation) <= 1_000 else { return nil }
            if let p = raw.last {
                guard f.time > p.time, f.time - p.time <= 0.15 + epsilon,
                      f.received >= p.received else { return nil }
                // 传感器冻结时可连续上报数值完全相同的帧，不能把它们解释成平稳的姿态。
                repeats = f.acceleration == p.acceleration && f.rotation == p.rotation ? repeats + 1 : 0
                guard repeats <= 10 else { return nil }
            }
            raw.append(f)
            tilt.append(asin(max(-1, min(1, f.gravity.y))) * 180 / .pi)
        }
        guard raw.count >= 100, let last = raw.last, last.time - first.time >= 2.44 - epsilon else { return nil }
        let rateCheck = (1...3).filter { raw[$0].time - raw[$0 - 1].time < 0.030 }
        guard rateCheck.count >= 2 else { return nil }
        tilt.sort()
        let angle = (tilt[tilt.count / 2] + tilt[(tilt.count - 1) / 2]) * 0.5
        var a = [Vector](), w = [Vector]()
        var alignedA = [Vector](), alignedW = [Vector]()
        var j = 1
        for i in 0...122 {
            let t = Double(i) / 50
            while j < raw.count - 1 && raw[j].time - first.time < t { j += 1 }
            let left = raw[j - 1], right = raw[j]
            let weight = max(0, min(1, (t - (left.time - first.time)) / (right.time - left.time)))
            func mix(_ x: Vector, _ y: Vector) -> Vector { x + (y - x) * weight }
            let acc = mix(left.acceleration, right.acceleration)
            let rot = mix(left.rotation, right.rotation)
            let down = simd_normalize(mix(left.gravity, right.gravity))
            let axis = simd_cross(down, Vector(0, 1, 0))
            guard simd_length(axis) > 1e-6 else { return nil }
            let side = simd_normalize(axis)
            let forward = simd_cross(side, down)
            func local(_ x: Vector) -> Vector { Vector(simd_dot(x, side), simd_dot(x, forward), simd_dot(x, down)) }
            a.append(acc)
            w.append(rot)
            alignedA.append(local(acc))
            alignedW.append(local(rot))
        }

        // 首帧向左填充。60 个 25 Hz 输出的末个中心在 2.36 秒，右边界在 2.44 秒。
        func filter(_ x: [Vector]) -> [Vector] {
            var values = [Vector]()
            for center in stride(from: 0, through: 118, by: 2) {
                var v = Vector.zero
                for k in 0..<9 { v += x[max(0, center + k - 4)] * fir[k] }
                values.append(v)
            }
            return values
        }
        let acc = filter(a), rot = filter(w)
        let magnitude = acc.reduce(0.0) { $0 + simd_length($1) } / 60
        let rotation = rot.map { simd_length($0) }
        let spin = rotation.reduce(0.0, +) / 60
        let minimum = stride(from: 0, to: 60, by: 12).map { rotation[$0..<($0 + 12)].reduce(0.0, +) / 12 }.min() ?? 0
        let energy = reduced.power(acc, bins: 1..<37).sum()
        let rhythm = reduced.power(acc, bins: 4..<9).sum() / (energy + 1e-8)
        let normalization = 200.0 * 123.0 * 0.1875
        let step = native.power(alignedA, bins: 5..<13) / normalization
        let horizontal = sqrt(step.x + step.y + 2e-12)
        let verticalShare = sqrt((step.z + 1e-12) / (step.sum() + 3e-12))
        // 用六段中的第二小值估计持续的震动背景，避免一次转头或短暂停顿支配整段。
        var noise = [Double](), planar = [Double]()
        for start in stride(from: 0, to: 120, by: 20) {
            var total = 0.0, motion = 0.0
            for i in start..<(start + 20) {
                let d1 = alignedA[i + 1].z - alignedA[i].z
                let d2 = alignedA[i + 2].z - alignedA[i + 1].z
                let d3 = alignedA[i + 3].z - alignedA[i + 2].z
                total += abs(d3 - 2 * d2 + d1)
                motion += hypot(alignedA[i].x, alignedA[i].y)
            }
            noise.append(total / 20)
            planar.append(motion / 20)
        }
        let floor = noise.sorted()[1]
        let jitter = floor / (0.0002 + planar.sorted()[1])
        let slowA = sqrt(native.power(alignedA, bins: 1..<5).sum() / normalization + 3e-12)
        let slowW = sqrt(native.power(alignedW, bins: 1..<5).sum() / normalization + 3e-12)
        let high = magnitude > 0.10 && spin > 0.30 && (minimum > 0.24 || rhythm > 0.50) && horizontal > 0.04
        let sustained = horizontal > 0.055 && magnitude > 0.09 && jitter < 0.6 && minimum > 0.15
        let sway = jitter < 0.70 && verticalShare < 0.75 && floor < 0.012 && slowA / (slowW + 1e-6) < 0.20
        // 五个 0.48 秒子窗比较运动是否集中在单个尖峰。短走在停步时可能有较安静的子窗。
        var lower = Double.infinity
        var upper = 0.0
        for start in stride(from: 0, to: 60, by: 12) {
            var block = 0.0
            for i in start..<(start + 12) { block += simd_length(acc[i]) }
            lower = min(lower, block / 12)
            upper = max(upper, block / 12)
        }
        let consistency = lower / (upper + 1e-8)
        let continued = consistency > 0.25 || (minimum > 0.25 && jitter < 0.50 && magnitude > 0.12)
        let quiet = magnitude < 0.014 && spin < 0.11 && consistency > 0.60 && jitter < 0.7 && angle < 22
        // 对有冲击的行走，另查是否有持续转动和足够强的水平步频能量。
        // 只用于独立的开场步态复核，不更改现有的姿势与计时输出。
        var strong = false
        if (high || sustained) && continued && minimum > 0.30 && jitter < 0.50 {
            let fast = native.power(alignedA, bins: 48..<96) / normalization
            strong = horizontal / (sqrt(fast.x + fast.y + 2e-12) + 1e-6) > 10
        }
        return Evidence(angle: angle, sway: sway,
                        sustainedMotion: (high || sustained) && continued, quietMotion: quiet,
                        acceleration: acc, rotation: rot,
                        impact: floor > 0.020 && (verticalShare > 0.80 || jitter > 0.68),
                        verticalNoise: floor > 0.015 && (verticalShare > 0.70 || jitter > 0.70),
                        strongStride: strong)
    }
}
