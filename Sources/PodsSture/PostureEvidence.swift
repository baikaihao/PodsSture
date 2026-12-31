// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 融合跟踪器、物理窗口和时序网络。滚动间距约半秒。独立录制之间必须显式清空。
/// 窗口时间、事件时间均按同一传感器时钟的秒数表示。回调时钟用于独立验证证据的有效跨度。
struct PostureEvidence: Sendable {
    enum Decision: Int8, Sendable { case unavailable = -1, seated, upright }
    enum Activity: Int, Sendable { case unset, seated, upright, walking }
    struct Events: Sendable {
        var current: Activity
        var rise: Double = -.infinity
        var riseScore: Double = 0
        var sit: Double = -.infinity
        var ride: Double = -.infinity
        var walk: Double = -.infinity
        var inferredUpright: Double = -.infinity
        var gap5: Double = -.infinity
        var gap60: Double = -.infinity
    }
    struct Input: Sendable {
        let time: Double
        let received: Double
        let events: Events
        let motion: Bool
        let proposed: Bool
        let impact: Bool
        let native: Bool
        let verticalNoise: Bool
        let tilted: Bool
        let scores: CausalPosture.Scores?
    }
    private struct Vote: Sendable {
        let time: Double
        let received: Double
        let motion: Bool
        let impact: Bool
        let vertical: Bool
        let turn: Bool
        let low: Bool
        let descending: Bool
        let sitting: Bool
        let walking: Bool
        let still: Bool
        let seatBackground: Bool
        let seatLocal: Bool
    }
    private var votes: [Vote] = []
    private var lastTime = -Double.infinity
    private var lastReceipt = -Double.infinity
    private var lastDown = -Double.infinity
    private var lastCheck = -Double.infinity
    private var lastStep = -Double.infinity
    private var lastNoise = -Double.infinity
    private var lastConflict = -Double.infinity
    private var pendingDescent = -Double.infinity
    private var latestMovement = -Double.infinity
    private(set) var recoveredSeat = false
    private var lastReview = -Double.infinity
    private var lastDisagreement = -Double.infinity
    mutating func reset() { self = Self() }

    mutating func update(_ frame: Input) -> Decision {
        recoveredSeat = false
        let t = frame.time, rx = frame.received
        guard t.isFinite, rx.isFinite, t > lastTime, rx >= lastReceipt else { return .unavailable }
        let ev = frame.events
        if let scores = frame.scores {
            if let local = scores.local, !(0...1).contains(local) { return .unavailable }
            for value in [scores.upright, scores.nonSeat, scores.walking, scores.descending, scores.rising, scores.sitAction] {
                guard (0...1).contains(value) else { return .unavailable }
            }
        }
        if t - lastTime > 60 { reset() }
        lastTime = t
        lastReceipt = rx
        let hard = max(ev.sit, ev.ride, ev.gap60)
        // 新的坐下、乘车或缺帧事件后要有完整窗口，防止把之前的半个脚步算给下一段。
        let cutoff = max(hard, ev.gap5) + 2.5 - 1e-5
        votes.removeAll { $0.time < max(t - 8 + 1e-5, cutoff) || $0.received < rx - 8 + 1e-5 }
        let valid = frame.scores != nil
        let motion = valid && frame.motion && !frame.impact
        let active = valid && frame.proposed && !frame.impact
        if let score = frame.scores, t >= cutoff {
            let p = score.likelihood
            votes.append(Vote(time: t, received: rx, motion: motion, impact: frame.impact,
                              vertical: frame.native && frame.verticalNoise,
                              turn: frame.native && frame.tilted && !active,
                              low: p < 0.15, descending: score.descending > 0.5 && p < 0.5,
                              sitting: score.sitAction > 0.5 && p < 0.25,
                              walking: score.walking > 0.5, still: score.still, seatBackground: p < 0.25,
                              seatLocal: (score.local ?? 1) < 0.4))
            if score.descending > 0.5 { pendingDescent = t }
            if score.rising > 0.5 || (motion && score.walking > 0.5) { latestMovement = t }
            if p > 0.75 || motion { lastDisagreement = t }
        }
        var first: Vote?, last: Vote?
        var quiet = 0, background = 0, localSeats = 0, recentSteps = 0
        var steps = 0, impacts = 0, noise = 0, bend = 0, low = 0, falling = 0, sitting = 0
        for item in votes {
            if item.seatBackground { background += 1 }
            if item.seatLocal { localSeats += 1 }
            if item.time >= t - 3 + 1e-5, item.received >= rx - 3 + 1e-5 {
                if item.still { quiet += 1 }
                if item.walking || item.motion { recentSteps += 1 }
            }
            if item.motion {
                first = first ?? item
                last = item
                steps += 1
            }
            guard item.time >= t - 6 + 1e-5, item.received >= rx - 6 + 1e-5 else { continue }
            if item.impact { impacts += 1 }
            if item.vertical { noise += 1 }
            if item.turn { bend += 1 }
            if item.low { low += 1 }
            if item.descending { falling += 1 }
            if item.sitting { sitting += 1 }
        }
        // 重叠投票可估计持续时长，但必须至少有一对窗口在采集和接收两个时钟上都不重叠。
        if let a = first, let b = last, steps >= 8,
           b.time - a.time >= 2.5 - 1e-6, b.received - a.received >= 2.5 - 1e-6 {
            lastCheck = t
            if motion, impacts < 3, let s = frame.scores, s.walking > 0.5 { lastStep = t }
        }
        if falling >= 1 || sitting >= 2 { lastDown = t }
        let turning = bend >= 4, passive = noise >= 3
        let lifted = ev.rise > hard && ev.riseScore >= 0.65
        let up = ev.current == .upright || ev.current == .walking
        let recent = (ev.inferredUpright > hard && t - ev.inferredUpright <= 4)
            || (ev.walk > hard && t - ev.walk <= 4)
        if valid, up, recent, passive || turning { lastNoise = t }
        if ev.riseScore < 0.65, ev.rise > hard, turning { lastConflict = t }
        guard let score = frame.scores else { return .unavailable }
        let confirmed = lastCheck > hard
        let clean = lastNoise <= hard && lastConflict <= hard
        let prior = up && (clean || lifted || confirmed) && (low < 6 || (lifted && ev.rise > lastDown))
        let now = active && up && motion && impacts < 3
        let firstWindow = ev.current == .unset && score.likelihood > 0.55
            && (!frame.native || (!passive && (motion || (active && !turning))))
        let leavingRide = ev.ride > max(ev.sit, ev.gap60) && confirmed
        // 坐着时只能用当前仍持续的步态提出站立建议。不能把同一次挪动留下的旧票
        // 在后续静止窗口里反复当作新的步态，凑满复核时长。
        let keep = lastStep > max(hard, lastDown) && (ev.current != .seated || lastStep == t)
        let upright = prior || now || firstWindow || leavingRide || keep
        guard let local = score.local, ev.current == .upright, !leavingRide else {
            return upright ? .upright : .seated
        }

        // 先观察坐下方向，随后才可能坐稳。只纠正仍在沿用的旧站姿，不能把停步本身当成坐下。
        // 0.5 秒更新一次，窗口有重叠。下列次数反映持续时长，不能当作独立测量次数。
        let cleared = max(hard, ev.gap5, ev.rise, ev.walk, latestMovement)
        if upright, pendingDescent > cleared, t - pendingDescent <= 60, t - cleared > 2.5,
           !active, !motion, recentSteps == 0, score.still, quiet >= 5,
           background >= 4, score.likelihood < 0.25, localSeats >= 3, local < 0.5 {
            lastReview = t
        }
        // 真正的新动作可以立即打断建议。复核不产生新的坐下事件，也不刷新原跟踪器的计时。
        recoveredSeat = lastReview > max(cleared, lastDisagreement) && t - lastReview <= 60
        return upright && !recoveredSeat ? .upright : .seated
    }
}
