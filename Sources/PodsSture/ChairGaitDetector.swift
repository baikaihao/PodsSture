// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import simd

/// 将起步前的颠簸与停步后的步态恢复分开判断，两者都只使用已经收到的耳机信号。
nonisolated struct ChairGaitDetector: Sendable {
    private var history = ChairWindow(24, filling: SIMD4<Double>.zero)
    private var reference = SIMD3<Double>.zero
    private var age = 105

    private static let contextTicks = 50
    static let seatedTicks = 7

    private struct Point: Sendable {
        var acceleration = 0.0
        var rotationChange = 0.0
        var vibrating = false
        var valid = false
    }

    private var context = ChairWindow(contextTicks, filling: Point())
    private var recent = ChairWindow(seatedTicks, filling: SIMD4<Double>.zero)
    private var count = 0
    private(set) var allowsShortStep = false
    // 波形只提出起步所需的动作证据，交给推断入口对照网络得分。
    private(set) var minimumMovement = 0.0
    private(set) var needsMovementCheck = false

    /// 5 Hz 下最近 7 次是待确认的起步，之前最多 43 次只用于判断环境，避免把起步本身当作颠簸。
    /// 角速度变化量与角速度同为 rad/s。相对变化大且伴随加速度时，检查振动是否早在迈步前就存在。
    mutating func allowsStart(energy: SIMD3<Double>, rotationChange: Double, rhythm: Double,
                              walking: Double, seated: Bool, valid: Bool, riding: Bool = false,
                              rotationSpan: Double = 0) -> Bool {
        count = min(count + 1, Self.contextTicks)
        let vibrating = energy.x > 0.04 && rotationChange > 0.32 * energy.y
        context.append(Point(acceleration: energy.x, rotationChange: rotationChange, vibrating: vibrating, valid: valid))
        recent.append(valid ? SIMD4(energy.x, energy.y, rhythm, walking) : .zero)

        var recentChange = 0.0
        var prior = 0
        var current = 0
        var background = 0.0
        var samples = 0
        for i in 0..<count {
            let point = context[i]
            guard point.valid else { continue }
            if i < Self.seatedTicks {
                recentChange += point.rotationChange
                if point.vibrating { current += 1 }
            } else {
                if point.vibrating { prior += 1 }
                background += point.acceleration
                samples += 1
            }
        }

        // 断样或手动纠正会清空窗口。历史不足时，按现有振动占比与近窗抖动分别检查。
        let total = prior + current
        let early = seated && total >= Self.seatedTicks && total * 2 > count
        // 已明确坐姿时，约 1.6 秒颠簸就值得复核。其他姿态要求约 7 秒，避免拦截停步后的重启。
        let sustained = prior >= (seated ? 8 : 35)
        // 提前确认比普通起步更保守。背景或近窗已有明显颠簸时，即使通过下方复核也要等足原来的时长。
        // 只看原始步态分，不能用上一次行走留下的恢复分数缩短等待。
        allowsShortStep = valid && !riding && prior < 8 && current < 4 && energy.y > 0.30 &&
            rotationChange < 0.32 * energy.y && walking > (seated ? 0.40 : 0.15)
        needsMovementCheck = false
        minimumMovement = 0
        // 刚恢复采样时，起步窗口尚未填满。快速转头可单独抬高
        // 步态树分数，此时先看动作网络，避免将坐姿交接后的转头当作第一步。
        if seated, !riding, count < Self.seatedTicks, energy.y > 2 { minimumMovement = 0.25 }
        guard sustained || early || riding || (seated && (current >= 4 || total >= 10)) else { return true }

        var mean = SIMD4<Double>.zero
        for i in 0..<Self.seatedTicks { mean += recent[i] }
        mean /= Double(Self.seatedTicks)
        let (acceleration, rotation, periodicity, gait) = (mean.x, mean.y, mean.z, mean.w)
        let change = recentChange / Double(Self.seatedTicks)
        if riding {
            // 重连时不拼接旧波形。新窗口平稳就按普通起步处理，持续颠簸时要求额外的头部运动证据。
            if total <= 2 || (!sustained && !early && count >= Self.contextTicks && gait > 0.50) { return true }
            // 同样的角速度幅度，主动转动的帧间变化通常小于被动冲击。短走不必先形成稳定周期。
            let smooth = rotation > 0.35 && acceleration < 0.30 * rotation &&
                change < 0.25 * rotation && (gait > 0.50 || rotation > 0.90)
            let strides = periodicity > 0.60 && rotation > 0.35 && gait > 0.80
            let strong = gait > 0.90 && (rotation > 0.60 || (rotationSpan > 0.60 && rotation > 0.50))
            return smooth || strides || strong
        }
        // 已经站立或尚未判定时，只有持续颠簸且头部转动很小才推迟起步，保留走停走的快速路径。
        if !seated { return rotation > 0.35 }
        // 近窗持续急促抖动但转动量小、节律弱时，不能只凭高分起步。
        // 累计约两秒振动后再要求动作网络连续支持。主动转身起步时角速度可能很大，
        // 但帧间变化相对平滑。已识别乘车则沿用上方的离车条件。
        let shaking = change > 0.30 * rotation
        needsMovementCheck = total >= 10 && shaking
        // 采样初期还没有足够背景。若已有观测中抖动占多数，节律和动作支持至少要有一项可信。
        if current >= 4, total * 2 > count, shaking, periodicity < 0.45 { minimumMovement = 0.35 }
        if current >= 4, rotation < 0.30, change > 0.60 * rotation, periodicity < 0.50 { return false }
        guard sustained || early else { return true }
        // 手动改坐后还没有足够背景时，单靠线性振动与高步态分不能推翻坐姿。
        if !sustained {
            // 头部转动较小时，再看节律，保留步幅小且稳定的真实起步。
            let supported = rotation > 0.20 || (rotation > 0.15 && periodicity > 0.45)
            return rotation > 0.45 || (supported && gait > 0.50)
        }

        // 短走常来不及形成稳定周期。步态树与头部运动同时支持时允许起步，不强求节律。
        let rhythmic = periodicity > 0.55 && rotation > 0.35 && gait > 0.60
        // 到这里已满足持续振动条件，背景至少有 8 个有效观测。只和起步前的信号比较幅度。
        let baseline = background / Double(samples)
        let onset = acceleration > max(0.10, 2 * baseline) && rotation > 0.45 && gait > 0.80
        let strong = rotation > 0.60 && gait > 0.90
        return rhythmic || onset || strong
    }

    /// 只在连续步态足够长时记住本次佩戴的振动范围。停止后约 21 秒失效。
    mutating func recovery(_ rhythm: SIMD4<Float>, energy: SIMD3<Double>) -> Double {
        let (quality, low, high, mean) = (rhythm.x, rhythm.y, rhythm.z, rhythm.w)
        let stable = quality > 0.65 && low > 0.026 && high < low * 3.5 && mean > 0.060
        history.append(stable ? SIMD4(1, Double(mean), energy.y, energy.z) : .zero)
        var total = SIMD4<Double>.zero
        for i in 0..<24 { total += history[i] }
        if total.x / 24 >= 0.67 {
            age = 0
            reference = SIMD3(total.y, total.z, total.w) / total.x
        } else if age < 105 {
            age += 1
        }
        guard age < 105 else { return 0 }
        let a = energy.x
        let r = energy.y
        let da = energy.z
        let same = stable && a > max(0.045, 0.70 * reference.x) && da > 0.60 * reference.z
        let restart = a > max(0.043, 0.64 * reference.x) && r > 0.41 * reference.y && da > 0.6 * reference.z
        let near = a < reference.x * 1.55 && r < reference.y * 2 && da < reference.z * 2
        if same || (restart && near) { return 0.95 }
        return a > max(0.043, 0.62 * reference.x) && quality > 0.50 ? 0.54 : 0
    }
}

/// 车内的连续起伏可能同时抬高活动网络和站姿分数。用更长的窗口检查被动振动，
/// 避免仅靠停步、单个冲击或缺少动作就把站姿改成坐姿。
nonisolated struct ChairRideDetector: Sendable {
    private static let length = 150
    private var history = ChairWindow(length, filling: SIMD4<Int32>.zero)
    private var total = SIMD4<Int32>.zero

    mutating func append(energy: SIMD3<Double>, rotationChange: Double, rhythm: Double,
                         walking: Double, valid: Bool) -> Bool {
        // 线性加速度以 g 表示，角速度及其帧差以 rad/s 表示。数值比值只用于比较运动幅度。
        let (a, rotation, delta) = (energy.x, energy.y, energy.z)
        let passive = a > 0.024 && delta > 0.014 && rotation < 0.30 && a > 0.28 * rotation &&
            rotationChange > max(0.03, 0.42 * rotation) && rhythm < 0.55 && walking < 0.70
        let step = walking >= 0.70 && (rotation > 0.30 || rhythm > 0.55)
        // 四列依次累计有效观测、被动颠簸、低转动颠簸和有节律或转动支持的步态。
        let vote = SIMD4<Int32>(1, passive ? 1 : 0, passive && rotation < 0.16 ? 1 : 0, step ? 1 : 0)
        total &-= history[Self.length - 1]
        let sample = valid ? vote : .zero
        history.append(sample)
        total &+= sample
        // 按 5 Hz 要求 30 秒完整观测，至少 18 秒有颠簸，其中至少 15 秒头部转动很小。
        return valid && passive && total.x == Self.length && total.y >= 90 && total.z >= 75 && total.w <= 6
    }
}
