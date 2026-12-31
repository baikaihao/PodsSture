// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 历史、提醒与健康页继续使用两种已知姿态，保持原有 Codable 编码。
public nonisolated enum ChairPosture: Codable, Sendable {
    case sitting, standing
}

public nonisolated enum ChairActivity: UInt8, Sendable {
    case unknown, sitting, standing, walking

    public var posture: ChairPosture? {
        switch self {
        case .unknown: nil
        case .sitting: .sitting
        case .standing, .walking: .standing
        }
    }

    init(posture: ChairPosture?) {
        switch posture {
        case .sitting: self = .sitting
        case .standing: self = .standing
        case nil: self = .unknown
        }
    }
}

/// 姿态在连续采样期间保持。起坐动作优先，步态和持续的坐姿证据可以修正推断。
nonisolated struct ChairStateMachine: Sendable {
    private var pose = ChairWindow(10, filling: SIMD4<Double>.zero)
    private var trend = ChairWindow(8, filling: SIMD4<Double>.zero)
    private var movement = ChairWindow(15, filling: SIMD3<Int32>.zero)
    private var recentForce = ChairWindow(25, filling: false)
    private var sustained = ChairWindow(30, filling: SIMD2<Int32>.zero)
    private var quiet = ChairWindow(15, filling: SIMD3<Int32>.zero)
    private var gentleMotion = ChairWindow(15, filling: SIMD3<Int32>.zero)
    private var seatEvidence = ChairWindow(50, filling: SIMD2<Int32>.zero)
    private var seatVotes = SIMD2<Int32>.zero
    private var run = 0
    private var lastMovement = -2
    private var lastSeatedStep = -2
    private var done = 0
    private var pending = 0
    private var peak = -30
    private var strong = -30
    private var lastChange = -100
    private var previous: ChairActivity = .unknown
    private var start = 0
    private var reviewAt = -1
    // 从乘车坐姿开始的第一段行走也保留此标记，停步时再确定站姿。
    private(set) var riding: Bool
    private(set) var inferredSeat: Bool
    private(set) var activity: ChairActivity
    private static let upright = [5, 6, 7, 10, 12, 13, 15, 16, 17, 28, 32]
    private static let seated = [22, 23, 24, 25, 26, 30, 31]
    private static let shortWalkHold = 115
    static let longWalkHold = 310

    init(initial: ChairActivity = .unknown, remaining: Int? = nil,
         inferredSeat: Bool = false, riding: Bool = false) {
        self.riding = riding && initial == .sitting
        self.inferredSeat = inferredSeat && initial == .sitting
        activity = initial
        if initial == .standing || initial == .walking, let remaining { reviewAt = remaining }
        if initial == .walking {
            // 短暂丢样只保留步态持续时间的档位，不把一两步或短暂暂停升级为长距离行走。
            start = remaining == Self.shortWalkHold ? -7 : -14
            previous = .standing
        }
    }

    private func hold(after tick: Int) -> Int {
        tick - start < 14 ? Self.shortWalkHold : Self.longWalkHold
    }

    /// 沿用旧报告的 remaining。非空表示推断的站姿，倒计时结束后允许复核，不清空姿态。
    func remaining(after tick: Int) -> Int? {
        if activity == .walking, previous != .standing || reviewAt > 0 { return hold(after: tick) }
        if activity == .standing, reviewAt > 0 { return max(1, reviewAt - tick) }
        return nil
    }

    private mutating func postureEvidence(_ scores: ChairScores, _ energy: SIMD3<Double>,
                                          initial: Bool, valid: Bool) -> (standing: Bool, sitting: Bool) {
        func probability(_ indices: [Int]) -> Double {
            var value = 0.0
            for i in indices {
                let k = i + 11
                value += (scores.primary[k] + scores.motion[k] + scores.support[k]) / 3
            }
            return value
        }
        pose.append(SIMD4(scores.support[49], probability(Self.upright), probability(Self.seated), scores.support[50]))
        var average = SIMD4<Double>.zero
        for i in 0..<10 { average += pose[i] }
        average /= 10
        trend.append(average)
        let earlier = trend[7]
        let (up, active, desk, bed) = (average.x, average.y, average.z, average.w)
        let (a, gyro, change) = (energy.x, energy.y, energy.z)
        // 坐姿头与桌前活动需在近 10 秒内共同支持至少 8 秒，且有实际头部运动。
        // 纯静止、躺卧或单次停步不足以推断坐姿，不能用它们补造一次坐下动作。
        let seated = valid && activity != .walking && scores.support[48] > 0.72 &&
            desk > 0.42 && up < 0.22 && bed < 0.22 && a < 0.05
        let vote = SIMD2<Int32>(seated ? 1 : 0, seated && a > 0.003 && gyro > 0.035 ? 1 : 0)
        seatVotes &-= seatEvidence[49]
        seatEvidence.append(vote)
        seatVotes &+= vote
        movement.append(SIMD3(a >= 0.050 ? 1 : 0, gyro > 0.35 ? 1 : 0, change >= 0.022 ? 1 : 0))
        quiet.append(SIMD3(up > 0.64 ? 1 : 0, desk < 0.17 ? 1 : 0, a > 0.05 && gyro > 0.35 ? 1 : 0))
        sustained.append(SIMD2(up > 0.91 && active > 0.6 ? 1 : 0, a > 0.10 ? 1 : 0))
        gentleMotion.append(SIMD3(a > 0.015 && a < 0.05 ? 1 : 0, gyro > 0.12 && gyro < 0.50 ? 1 : 0,
                                  change > 0.012 && change < 0.04 ? 1 : 0))
        var motion = SIMD3<Int32>.zero
        var slow = SIMD3<Int32>.zero
        var gentleCount = SIMD3<Int32>.zero
        var stable = SIMD2<Int32>.zero
        for i in 0..<15 {
            motion &+= movement[i]
            slow &+= quiet[i]
            gentleCount &+= gentleMotion[i]
        }
        for i in 0..<30 { stable &+= sustained[i] }
        recentForce.append(motion.min() >= 3)
        var force = 0
        for i in 0..<25 where recentForce[i] { force += 1 }

        // 按 5 Hz 计数。刚接入时允许多类直立活动互证，长期桌面操作须有更强的运动依据。
        let startup = up >= 0.75 && active >= 0.26 && desk < 0.22 && bed < 0.15 && force >= 3
        let gentle = slow.x >= 9 && slow.y >= 12 && slow.z >= 4 && up > 0.69 && active > 0.08 && bed < 0.18
        // 重采样会衰减相邻帧的差分。差分证据较弱时，要求直立和直立活动的分数同时上升，
        // 桌前活动分数下降。即使姿态分数很高，也要先有一段身体运动，再观察到停稳。
        let steadyMotion = gentleCount.min() >= 7 && up >= 0.76 && change < 0.005
        let shift = min(gentleCount.x, gentleCount.y) >= 5 && active - desk > 0.15 &&
            earlier.z - desk > 0.04 && up > earlier.x && active > earlier.y
        let settled = (steadyMotion || shift) && up > 0.73 && active >= 0.32 && desk < 0.20 &&
            bed < 0.10 && a < 0.012 && change < 0.006
        // 幅度较大的活动停止后，直立概率可能滞后。停稳前后都要有直立活动占优的证据。
        let recent = slow.x >= 5 && slow.y >= 12 && force >= 5 && a < 0.022 && change < 0.012 &&
            desk < 0.15 && bed < 0.08 && up > 0.68 && active > 0.10 && active - desk > 0.05 && earlier.y > earlier.z
        let standing = (initial && (startup || gentle || settled || recent)) || (stable.x >= 18 && stable.y >= 7)
        return (standing, seated && seatVotes.x >= 40 && seatVotes.y >= 5)
    }

    mutating func append(_ scores: ChairScores, energy: SIMD3<Double>, walking: Double, allowsStart: Bool,
                         mark: ChairActionDetector.Mark?, tick: Int, initial: Bool, valid: Bool,
                         rideDetected: Bool = false, shortStep: ChairMotionFeatures.ShortStep? = nil,
                         needsMovementCheck: Bool = false) {
        let posture = postureEvidence(scores, energy, initial: initial, valid: valid)
        if let mark {
            riding = false
            activity = mark.action == .sit ? .sitting : .standing
            inferredSeat = false
            lastChange = tick
            run = 0
            done = 0
            pending = 0
            reviewAt = -1
            return
        }
        guard valid else { return }
        // 不截断已在走的步行。长期被动运动可以修正早先误判的站立，不倒推起点。
        if rideDetected && activity != .walking { riding = true }
        if rideDetected && (activity == .standing || activity == .unknown) {
            activity = .sitting
            inferredSeat = true
            reviewAt = -1
            pending = 0
            run = 0
            done = 0
            lastChange = tick
            return
        }
        let a = energy.x
        let change = energy.z
        let now = scores.support[49]
        let moving = scores.movement
        let probability = max(walking, moving)
        let reliable = a >= 0.060 && change >= 0.020
        let strongStep = a > 0.085 && change > 0.026
        let ready = a > 0.073 && change > 0.022 && now > 0.84 && moving > 0.39
        let starts = probability >= 0.61 && (reliable || walking >= 0.88)
        // 由站姿起步的第一秒内，两步之间模型分数可能短暂回落。运动减弱时仍按原规则停步。
        let pulse = shortStep != nil && now > 0.84 && a > max(0.10, 0.20 * energy.y) && change > 0.035
        let betweenSteps = activity == .walking && previous == .standing && tick - start < 5 && pulse && moving >= 0.25
        let continues = betweenSteps || probability >= 0.48 || (walking >= 0.34 && moving >= 0.25)
        if reliable { peak = tick }
        if strongStep { strong = tick }
        let enough = activity == .standing || (probability > 0.67 && (a > 0.068 || walking > 0.93)) ||
            (a > 0.105 && walking > 0.55)
        run = (starts || (activity == .standing && ready)) && enough ? run + 1 : 0
        let slowing = tick - strong >= 4 && walking < 0.65 && (!reliable || now < 0.6)
        done = !continues || tick - peak >= 5 || slowing ? done + 1 : 0

        if activity == .walking {
            // 短暂挪动后回到先前姿态，持续多个周期的步态才允许把坐姿改成站立。
            let longWalk = tick - start >= 14 && tick - peak < 5 && a > 0.046
            if done >= (longWalk ? 4 : 2) || (done > 0 && a < 0.042 && walking < 0.30) ||
                (a < 0.039 && tick - peak >= 2 && walking < 0.45) {
                if previous == .unknown || tick - start >= 7 ||
                    (tick - start >= 6 && tick - strong <= 4 && previous == .standing && now > 0.7) {
                    activity = .standing
                    // 已从颠簸中识别出持续步行，停步后与一次明确起立相同。
                    if riding && tick - start >= 14 {
                        reviewAt = -1
                    } else if previous != .standing || reviewAt > 0 {
                        reviewAt = tick + hold(after: tick)
                    }
                } else {
                    activity = previous
                }
                if activity != .sitting { riding = false }
            }
        } else {
            // 首次判走后停步也会保留站姿，快速起步需有前一个窗口的运动证据。
            let restarting = pulse && moving > 0.50 && shortStep?.accelerating == true
            let quick = (activity == .standing && ((probability > 0.67 && strongStep) || restarting)) ||
                (activity == .unknown && walking > 0.76 && a > 0.095 && movement[1].x > 0)
            let required: Int
            if activity == .sitting && !inferredSeat {
                // 仍需连续 3 次起步。最后两次须有直立、行走和步态共同支持，单向转头仍等 7 次。
                // 比较推断序号，确保无效帧、被拦截的颠簸或起坐事件都会打断这两次确认。
                let supported = allowsStart && shortStep != nil && now > 0.98 && moving > 0.70
                let early = supported && lastSeatedStep == tick - 1 && shortStep?.varyingRotation == true
                if supported { lastSeatedStep = tick }
                required = early ? 3 : ChairGaitDetector.seatedTicks
            } else {
                required = quick ? 1 : 2
            }
            // 复核只作用于起步。明确起立和已在进行的步行沿用原判断，拦下的时长不累计为长走。
            // 连续颠动和挪身可能让步态树长时间高分。坐姿起步须有连续两次动作网络支持。
            // 运动支持和振动否决分开计。无效帧或动作中断会断票，当次振动否决始终优先。
            let supported = activity == .sitting && run > 0 && moving >= 0.60
            let consecutive = supported && lastMovement == tick - 1
            if supported { lastMovement = tick }
            if !allowsStart || (needsMovementCheck && !riding && !consecutive) { run = min(run, required - 1) }
            if tick >= 4, tick - lastChange >= 4, run >= required {
                previous = inferredSeat ? .unknown : activity
                inferredSeat = false
                start = tick - run + 1
                activity = .walking
            }
        }

        // 证据减弱不能当成断样。只在尚未判定或步行后的保护期结束时接受持续坐姿，
        // 桌前活动本身不能推翻已确认的起立和用户选定的站姿。
        if activity == .unknown || (activity == .standing && reviewAt > 0) {
            pending = posture.standing ? pending + 1 : 0
            if pending >= 3 {
                activity = .standing
                reviewAt = tick + 100
            } else if tick >= reviewAt, posture.sitting, run == 0 {
                activity = .sitting
                inferredSeat = true
                reviewAt = -1
                pending = 0
                lastChange = tick
            }
        } else {
            pending = 0
        }
    }
}
