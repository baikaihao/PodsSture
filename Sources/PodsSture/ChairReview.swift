// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 信号足够但姿势尚未确认时的界面建议。不能用于启动时钟或写历史。
public nonisolated enum ChairPreview: Sendable, Equatable {
    case tentativeSitting, likelyWalking
}

/// 按两个单调时钟截窗。每半秒更新一次，只保留尚未处理的 2.5 秒原始信号。
nonisolated struct ChairReview {
    private var frames = [StartupHint.Frame]()
    private var origin: Double?
    private var tick = 0
    private var memory = CausalPosture.Memory()
    private var evidence = PostureEvidence()
    private var events = PostureEvidence.Events(current: .unset)
    private var candidate: ChairPosture?
    private var since = 0.0
    private var arrival = 0.0
    private var sawMotion = false
    private(set) var preview: ChairPreview?
    private var awaitingStride = false
    private var strideTime: Double?
    private var lastBaseStride: Double?
    private var recoveredWalk = false

    // 半秒更新的复核窗口须独立支持走路。过期或缺失的窗口不能参与确认。
    func supportsStride(at time: Double) -> Bool {
        guard let strideTime else { return false }
        return (0...0.75).contains(time - strideTime)
    }

    mutating func noteBaseStride(at time: Double) {
        lastBaseStride = time
    }

    // 仅对尚无历史的原生信号等待首窗。25 Hz、无重力或失效窗口仍使用原检测器。
    var waitForStride: Bool {
        if tick > 0 { return awaitingStride }
        guard frames.count >= 4, let first = frames.first,
              (0.81...1.21).contains((first.gravity * first.gravity).sum()) else { return false }
        return (1...3).filter { frames[$0].time - frames[$0 - 1].time < 0.030 }.count >= 2
    }
    private var lastResult: PostureEvidence.Decision = .unavailable

    // 只有持续坐姿且近期没有主动步态时才复核疑似起步。新动作仍可立即解除。
    var seatedAgainstMotion: Bool { lastResult == .seated && candidate == .sitting }

    mutating func breakWindow(at t: Double, elapsed: Double) {
        frames.removeAll(keepingCapacity: true)
        origin = nil
        tick = 0
        preview = nil
        candidate = nil
        sawMotion = false
        awaitingStride = false
        strideTime = nil
        lastBaseStride = nil
        recoveredWalk = false
        if elapsed > 5 { events.gap5 = t }
    }

    mutating func record(_ activity: ChairActivity, reason: String, at time: Double, score: Double?,
                         recovered: Bool = false) {
        recoveredWalk = recovered
        awaitingStride = false
        strideTime = nil
        lastBaseStride = nil
        events.current = .init(rawValue: Int(activity.rawValue)) ?? .unset
        candidate = nil
        preview = nil
        switch reason {
        case "motionRise": events.rise = time; events.riseScore = score ?? 0
        case "motionSit": events.sit = time
        case "motionRide": events.ride = time
        case "motionWalk": events.walk = time
        case "motionUpright": events.inferredUpright = time
        default: break
        }
    }

    mutating func append(_ frame: ChairMotionFrame, raw: ChairActivity, models: ChairModel.ReviewModels) -> ChairPosture? {
        let t = frame.time, rx = frame.received
        guard rx >= t, rx - t <= 1, frame.ear != 0, frames.last.map({ rx >= $0.received }) ?? true,
              frames.count < 192 else {
            self = Self()
            return nil
        }
        events.current = .init(rawValue: Int(raw.rawValue)) ?? .unset
        if origin == nil { origin = t }
        defer {
            frames.append(.init(time: t, received: rx, ear: frame.ear,
                                acceleration: SIMD3(frame.sample.acceleration), rotation: SIMD3(frame.sample.rotation),
                                gravity: SIMD3(frame.gravity)))
        }
        guard let first = frames.first, let origin else { return nil }
        let end = first.time + 2.5, delivery = first.received + 2.5
        guard t >= end || rx >= delivery else { return nil }
        defer {
            tick += 1
            let start = origin + Double(tick) * 0.5
            frames.removeFirst(frames.prefix { $0.time < start }.count)
        }
        // 当前帧只标记上一窗口截止，不能提前进入其特征或被当作已发生的动作。
        awaitingStride = false
        strideTime = nil
        guard let x = StartupHint.analyze(frames) else {
            candidate = nil
            preview = nil
            lastResult = .unavailable
            return nil
        }
        let a = x.acceleration.map { SIMD3<Double>(SIMD3<Float>($0)) }
        let r = x.rotation.map { SIMD3<Double>(SIMD3<Float>($0)) }
        guard let features = HeadFeatures.extract(acceleration: a, rotation: r),
              let scores = models.network.observe(features, at: end, reset: false, memory: &memory) else {
            candidate = nil
            preview = nil
            return nil
        }
        let likelyStride = x.sustainedMotion && scores.walking > 0.75
        if likelyStride { strideTime = t }
        if raw == .unknown {
            var walk = likelyStride || (x.sustainedMotion && !x.impact && scores.walking > 0.5)
            if !walk, tick == 0, x.strongStride, let extra = models.stride.estimate(acceleration: a, rotation: r) {
                walk = StrideMotion.additional(x, original: scores.walking, auxiliary: extra)
            }
            // 持续运动伴随冲击时，证据不足就继续识别。隐藏提示不能放行计时。
            if walk {
                preview = .likelyWalking
            } else {
                preview = x.sustainedMotion && x.impact ? nil : .tentativeSitting
            }
            // 初始计时要求基础动作与当前窗相互支持。辅助网络的提示不能单独启动计时。
            let activeStride = x.sustainedMotion && !x.impact &&
                (scores.walking > 0.5 || (x.strongStride && !x.verticalNoise))
            awaitingStride = !activeStride
        }
        // 落脚时复核分数可能短暂下降。只采纳当前窗口内的强步态，停步或有下坐迹象时恢复冲击过滤。
        let baseStride = lastBaseStride.map { $0 >= first.time } ?? false
        let footfalls = (likelyStride || baseStride) && scores.sitAction < 0.5 && scores.descending < 0.5
        let impact = x.impact && !(raw == .walking && x.sustainedMotion && footfalls)
        lastResult = evidence.update(.init(time: end, received: delivery, events: events,
            motion: x.sustainedMotion, proposed: x.proposesStanding, impact: impact,
            native: true, verticalNoise: x.verticalNoise, tilted: x.angle > 20, scores: scores))
        // 仅由连续复核启动计时时，要求两个不重叠窗口同意且确实发生过运动。
        // 仅有静止、低分或首屏的默认坐姿都不构成确认。
        if !scores.still && !x.impact { sawMotion = true }
        guard lastResult != .unavailable,
              raw != .unknown || (sawMotion && tick > 0 && preview == .tentativeSitting) else {
            candidate = nil
            return nil
        }
        let next: ChairPosture = lastResult == .upright ? .standing : .sitting
        // 停步后的静止不足以推断下坐。
        let standingStill = raw == .standing && scores.still && !evidence.recoveredSeat
        let walking = raw == .walking && x.sustainedMotion &&
            (!impact || (recoveredWalk && scores.walking > 0.5))
        if next == .sitting && (standingStill || walking) {
            candidate = nil
            return nil
        }
        if candidate != next {
            candidate = next
            since = end
            arrival = delivery
        }
        guard end - since >= 2.5 - 1e-6, delivery - arrival >= 2.5 - 1e-6 else { return nil }
        return next
    }
}
