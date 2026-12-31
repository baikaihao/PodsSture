// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

nonisolated enum ChairTransition: UInt8, Sendable {
    case sit = 1
    case rise = 2
}

/// 事件按收到确认帧的时间发布，保留原始候选峰的位置供诊断。步态本身不会产生起立事件。
nonisolated struct ChairActionDetector: Sendable {
    struct Mark: Sendable {
        let action: ChairTransition
        let peak: Double
        let score: Double
    }

    private struct Peak: Sendable {
        let mark: Mark
        let conflict: Bool
        let tick: Int
    }

    /// 躺下与起床的分数需要分开保留。回看时跳过靠近当前峰的部分，避免动作解释自身。
    private struct Context: Sendable {
        var walking = 0.0
        var resting = 0.0
        var down = 0.0
        var up = 0.0
        var downShort = 0.0
        var upShort = 0.0
        var downMedium = 0.0
        var upMedium = 0.0
    }

    private struct Peaks: Sendable {
        private var history = ChairWindow(15, filling: [Double](repeating: 0, count: 45))
        private var activity = ChairWindow(105, filling: Context())
        private var previous = SIMD2<Double>.zero
        private var before = SIMD2<Double>.zero
        private var middle = SIMD2<Double>.zero
        private var delayed = [Peak]()
        private(set) var bed = false
        private(set) var lying = false
        private(set) var lyingShort = false

        func mean(_ column: Int, _ width: Int) -> Double {
            var value = 0.0
            for i in 0..<width { value += history[i][column] }
            return value / Double(width)
        }

        // 只对带姿态头的 support 调用。第 48 列是坐姿概率。
        var seatedBeforeAction: Double {
            (10...14).reduce(0.0) { $0 + history[$1][48] } / 5
        }

        func maximum(_ column: Int, _ width: Int) -> Double {
            var value = 0.0
            for i in 0..<width { value = max(value, history[i][column]) }
            return value
        }

        mutating func append(_ values: [Double], tick: Int, time: Double, valid: Bool) -> [Peak] {
            history.append(values)
            // 第 0 列为背景，1、2 为起坐，3...10 为活动，11...44 为细分动作。
            activity.append(Context(walking: mean(6, 4), resting: mean(7, 15),
                                    down: mean(30, 8) + mean(44, 8), up: mean(31, 8),
                                    downShort: mean(30, 5) + mean(44, 5), upShort: mean(31, 5),
                                    downMedium: mean(30, 6) + mean(44, 6), upMedium: mean(31, 6)))
            var past = Context()
            for i in 4...35 { past.walking = max(past.walking, activity[i].walking) }
            for i in 5...104 {
                let x = activity[i]
                past.resting = max(past.resting, x.resting)
                past.down = max(past.down, x.down)
                past.downShort = max(past.downShort, x.downShort)
                past.downMedium = max(past.downMedium, x.downMedium)
            }
            for i in 15...74 {
                let x = activity[i]
                past.up = max(past.up, x.up)
                past.upShort = max(past.upShort, x.upShort)
                past.upMedium = max(past.upMedium, x.upMedium)
            }
            bed = past.down > 0.42 && past.resting > 0.40 && past.up < 0.42 && past.walking < 0.60
            lying = past.downMedium > 0.5 && past.downMedium > past.upMedium + 0.10
            lyingShort = past.downShort > 0.45 && past.downShort > past.upShort + 0.10

            let support = min(1, max(0, (past.walking - 0.45) / 0.5))
            let weight = 0.5 + 0.5 * min(1, Double(tick) / 12)
            var current = SIMD2((values[1] + mean(1, 3)) * 0.5, (values[2] + mean(2, 3)) * 0.5)
            current += (SIMD2(mean(4, 4), mean(5, 4)) - current) * (0.18 * weight)
            current.x += weight * min(current.x, 1 - current.x) * (0.45 * support - 0.19)
            current.x *= 1 - min(0.65, max(0, (mean(8, 5) + mean(10, 5) - 0.12) * 2))
            current.x *= 1 - min(0.70, max(0, (mean(6, 5) - 0.42) * 1.4))

            let right = (current + previous) * 0.5
            defer {
                previous = current
                before = middle
                middle = right
            }
            delayed.removeAll { tick - $0.tick > 5 }
            guard valid, tick >= 4 else { return [] }
            var found = [Peak]()
            // 取物与落座竞争时最多等一秒，迟到的补充证据只能在实际到达后生效。
            if !delayed.isEmpty, values[1] >= 0.5, mean(11, 5) > mean(21, 5) {
                found = delayed.map { Peak(mark: $0.mark, conflict: false, tick: tick) }
                delayed.removeAll(keepingCapacity: true)
            }
            for i in 0..<2 where middle[i] >= before[i] && middle[i] > right[i] && middle[i] > 0.15 {
                let action: ChairTransition = i == 0 ? .sit : .rise
                let mark = Mark(action: action, peak: time - 0.30, score: middle[i])
                let point = Peak(mark: mark, conflict: bed, tick: tick)
                if i == 0, middle[i] < 0.5, min(mean(6, 5), mean(21, 5)) > mean(11, 5) {
                    delayed.append(point)
                } else {
                    found.append(point)
                }
            }
            return found
        }
    }

    private struct Resolver: Sendable {
        var last = -999
        var action: ChairTransition?

        mutating func accept(_ point: Peak) -> Mark? {
            guard point.tick - last >= 8, action != point.mark.action else { return nil }
            if action == .sit, point.mark.action == .rise, point.conflict { return nil }
            action = point.mark.action
            last = point.tick
            return point.mark
        }
    }

    /// 相邻的主峰有时落在不同帧。独立模型只为漏掉的峰提供复核，沿用主路径的方向和冷却限制。
    private struct Confirmation: Sendable {
        // 模型的两组输出分别为动作（0...6）和姿态（7...9）。
        private enum Column: Int {
            case sit = 1, rise, pick, lieDown, getUp
            case seated = 7, upright
        }

        private var history = ChairWindow(18, filling: [Double](repeating: 0, count: 10))
        private var energy = ChairWindow(15, filling: 0.0)
        private var gait = ChairWindow(10, filling: 0.0)
        private var count = 0

        mutating func update(_ values: [Double]?, valid: Bool, acceleration: Double, walking: Double, riding: Bool) {
            guard let values, !riding else {
                count = 0
                return
            }
            // 短暂冻结仍占用时间，但不能给动作投票。长冻结由 ChairInference 连同主模型一起重置。
            history.append(valid ? values : [Double](repeating: 0, count: 10))
            energy.append(valid ? acceleration : 0)
            gait.append(valid ? walking : 0)
            count = min(count + 1, 18)
        }

        private func mean(_ column: Column, age: Int = 0) -> Double {
            let i = column.rawValue
            return (history[age][i] + history[age + 1][i] + history[age + 2][i]) / 3
        }

        private func peak(_ column: Column) -> Double {
            (0...8).reduce(0.0) { max($0, mean(column, age: $1)) }
        }

        // 挺直上身也会产生起立峰。结合最近三帧的复核结果和当前姿态头，避免误用动作早期的坐姿。
        func remainsSeated(_ scores: ChairScores) -> Bool {
            guard count >= 3, mean(.rise) < 0.20, mean(.upright) < 0.50 else { return false }
            let seated = (mean(.seated) + scores.support[48]) * 0.5
            return seated > 0.60
        }

        func rejectsBend(_ primary: Peaks) -> Bool {
            guard count >= 10, primary.maximum(8, 6) > 0.20 || primary.maximum(21, 6) > 0.20 else { return false }
            let alreadyUp = (0..<8).allSatisfy { history[$0][Column.seated.rawValue] < 0.15 }
            let bend = (0..<8).contains { history[$0][Column.pick.rawValue] > 0.70 }
            let weakRise = (0..<8).allSatisfy { history[$0][Column.rise.rawValue] < 0.75 }
            return alreadyUp && (bend || weakRise)
        }

        func hasLanding(_ primary: Peaks, _ motion: Peaks, _ support: Peaks) -> Bool {
            guard count >= 12, primary.maximum(1, 6) > 0.80, motion.maximum(1, 6) > 0.80,
                  support.maximum(1, 6) > 0.55 else { return false }
            return (0..<3).allSatisfy {
                history[$0][Column.sit.rawValue] > 0.80 && history[$0][Column.pick.rawValue] < 0.10
            }
        }

        func match(_ activity: ChairActivity, scores: ChairScores, walking: Double, time: Double,
                   primary: Peaks, motion: Peaks, support: Peaks, tilted: Bool) -> Mark? {
            guard count >= 18, activity != .walking, scores.movement < 0.25,
                  walking < (activity == .sitting ? 0.80 : 0.60),
                  !primary.bed, !primary.lying, !primary.lyingShort else { return nil }
            let rise = activity != .standing
            let k = rise ? 2 : 1
            let column: Column = rise ? .rise : .sit
            let before: Column = rise ? .seated : .upright
            let score = peak(column)
            guard score > (rise ? 0.50 : 0.85), mean(rise ? .upright : .seated) > (rise ? 0.60 : 0.80),
                  peak(.pick) < 0.18, peak(.lieDown) + peak(.getUp) < 0.20,
                  (0..<15).contains(where: { energy[$0] > 0.10 }) else { return nil }

            // 复核动作前 2.4 至 3.6 秒的姿态。转头后短暂抬高的直立分数不足以确认起立。
            let prior = (mean(before, age: 12) + mean(before, age: 15)) / 2
            let strength = primary.maximum(k, 8)
            let agreement = (strength + motion.maximum(k, 8) + support.maximum(k, 8)) / 3
            guard agreement > 0.25 else { return nil }
            let current = (scores.primary[k] + scores.motion[k] + scores.support[k]) / 3
            let fading = current < agreement - 0.12
            if rise {
                // 强峰交给原有路径。弱峰要求最近三帧整体支持直立，避免单帧尖峰占用起立方向。
                guard prior > 0.15, scores.support[49] > 0.60, support.mean(49, 3) > 0.50, strength < 0.65,
                      support.seatedBeforeAction > 0.30 || strength > 0.35,
                      fading || agreement > 0.55 else { return nil }
            } else {
                guard prior > 0.50, peak(.lieDown) < 0.10 else { return nil }
                // 走完立刻坐下时，三路的坐姿证据可能先于动作回落。仍要求脚步和冲击都在减弱。
                let settling = (2...9).contains { gait[$0] > 0.70 } && primary.mean(1, 4) > 0.80 &&
                    scores.support[48] > 0.95 && mean(.sit) > 0.95 && mean(.seated) > 0.95 &&
                    energy[0] < 0.20 && energy[0] < energy[2] && scores.primary[1] < primary.maximum(1, 4)
                guard settling || (fading && energy[0] < 0.18 && !tilted) else { return nil }
            }
            // 只回填诊断用的峰值时间，发布和计时一律使用实际确认时间。
            let age = (0...8).first { mean(column, age: $0) == score } ?? 0
            return Mark(action: rise ? .rise : .sit, peak: time - Double(age + 1) * 0.2, score: score)
        }
    }

    private var confirmation = Confirmation()
    private var landing: Peak?
    private var walkingTicks = 0
    private var primary = Peaks()
    private var motion = Peaks()
    private var support = Peaks()
    private var agreed = Resolver()
    private var combined = Resolver()
    private var pending = [Peak]()
    private var turnReview: (mark: Mark, tick: Int, primary: Bool)?
    private var waitingForRelease = false

    mutating func append(_ scores: ChairScores, walking: Double, valid: Bool, tick: Int, time: Double,
                         activity: ChairActivity, energy: SIMD3<Double>, turning: Bool = false,
                         riding: Bool = false, tilted: Bool = false) -> Mark? {
        confirmation.update(scores.transition, valid: valid, acceleration: energy.x, walking: walking, riding: riding)
        walkingTicks = valid && activity == .walking ? walkingTicks + 1 : 0
        if walkingTicks == 7 {
            // 已稳定行走约 1.4 秒。即使漏了上一次起立，也应允许下一次真正的坐下。
            if agreed.action == .sit { agreed.action = nil }
            if combined.action == .sit { combined.action = nil }
        }
        let a = primary.append(scores.primary, tick: tick, time: time, valid: valid)
        let b = motion.append(scores.motion, tick: tick, time: time, valid: valid)
        let c = support.append(scores.support, tick: tick, time: time, valid: valid)
        pending.removeAll { tick - $0.tick > 6 }
        guard valid else {
            landing = nil
            if turnReview != nil { waitingForRelease = true }
            turnReview = nil
            return nil
        }

        if let point = landing, tick - point.tick > 15 || turning || activity == .sitting ||
            scores.movement >= 0.70 || primary.bed {
            landing = nil
        }
        if let review = turnReview {
            // 大幅侧转后弯腰取物容易被误判为坐下。等 1.2 秒，确认仍支持坐姿且运动已减弱。
            guard tick - review.tick >= 6 else { return nil }
            turnReview = nil
            guard energy.x < 0.10, walking < 0.60, scores.support[48] > 0.60 else {
                waitingForRelease = true
                return nil
            }
            let point = Peak(mark: review.mark, conflict: false, tick: tick)
            if review.primary { _ = agreed.accept(point) }
            return combined.accept(point)
        }

        // 同一次弯腰可能产生多个相邻峰。三条路径的落座证据都回落后再接受下一次落座。
        if waitingForRelease, max(primary.mean(1, 3), motion.mean(1, 3), support.mean(1, 3)) < 0.35 {
            waitingForRelease = false
        }
        // 步态树正好压住落座峰时，先暂存。后续仍须通过原来的停稳和取消检查。
        if walkingTicks >= 5, !turning, !waitingForRelease, !primary.bed, scores.movement < 0.12,
           walking < 0.5, landing == nil, confirmation.hasLanding(primary, motion, support) {
            let m = Mark(action: .sit, peak: time, score: primary.maximum(1, 6))
            landing = Peak(mark: m, conflict: false, tick: tick)
        }
        let priorAgreed = agreed
        let priorCombined = combined
        var mark = resolve(scores, primaryPeaks: a, motionPeaks: b, supportPeaks: c, walking: walking,
                           tick: tick, energy: energy)
        // 坐着调整姿势、站着弯腰再直起都可能触发起立。撤回时一并恢复方向和冷却，保留下次真起身。
        if mark?.action == .rise {
            let adjustment = activity == .sitting && walking < 0.45 && confirmation.remainsSeated(scores)
            let bend = (activity == .standing || activity == .unknown) && confirmation.rejectsBend(primary)
            if adjustment || bend {
                agreed = priorAgreed
                combined = priorCombined
                return nil
            }
        }
        if mark == nil, !turning, !waitingForRelease,
           let candidate = confirmation.match(activity, scores: scores, walking: walking, time: time,
                                               primary: primary, motion: motion, support: support, tilted: tilted) {
            mark = combined.accept(Peak(mark: candidate, conflict: false, tick: tick))
        }
        if mark != nil || turning { landing = nil }
        guard turning, let mark, mark.action == .sit else { return mark }
        // 待复核时不占用动作方向或冷却间隔。若弯腰后站回去，下一次真坐下仍能触发。
        turnReview = (mark, tick, agreed.last == tick)
        agreed = priorAgreed
        combined = priorCombined
        pending.removeAll(keepingCapacity: true)
        return nil
    }

    private mutating func resolve(_ scores: ChairScores, primaryPeaks a: [Peak], motionPeaks b: [Peak],
                                  supportPeaks c: [Peak], walking: Double, tick: Int, energy: SIMD3<Double>) -> Mark? {
        // 连续迈步且当下仍有明显步幅、姿态头不支持坐姿时，压掉与脚步重叠的下降峰。
        // 只拦当前峰，脚步一旦减弱就能识别走完立即坐下，也不阻止起身后立刻迈步。
        let walkingThrough = walkingTicks >= 2 && walking > 0.60 && energy.x > 0.085 &&
            energy.z > 0.026 && scores.support[48] < 0.50

        // 三路的峰值可能相差几帧。弱峰至少要有另一条动作路径或明确的目标姿态支持，
        // 避免一次读写时的抬头占用起立方向，导致几分钟后真正起身时无法确认。
        func supported(_ k: Int) -> Bool {
            let poseAction = support.maximum(k, 5)
            let agreement = (primary.maximum(k, 5) + motion.maximum(k, 5) + poseAction) / 3
            return agreement >= 0.60 || poseAction >= 0.70 || scores.support[47 + k] > 0.95
        }

        // 主分支允许较弱但被另一网络持续支持的同向峰。复核分支提前确认需要更强的一致性。
        var accepted: Mark?
        for (early, source) in [(false, a), (true, b)] where accepted == nil {
            for peak in source {
                let m = peak.mark
                if m.action == .sit && (walkingThrough || waitingForRelease) { continue }
                let k = Int(m.action.rawValue)
                var score = m.score
                if early {
                    guard score >= 0.90, walking < 0.45, min(primary.mean(k, 4), scores.primary[k]) >= 0.60,
                          primary.mean(8, 4) + primary.mean(10, 4) <= 0.18, primary.mean(3 + k, 4) >= 0.40 else { continue }
                } else if score < 0.4, score >= 0.2, motion.mean(k, 4) > 0.88, walking < 0.45,
                          primary.mean(3 + k, 4) > 0.26 {
                    score = 0.4
                }
                guard score >= 0.4, supported(k) else { continue }
                let lying = primary.lying && score < 0.7 && motion.mean(2, 4) < 0.7
                let conflict = peak.conflict || primary.bed || lying
                let point = Peak(mark: Mark(action: m.action, peak: m.peak, score: score), conflict: conflict, tick: tick)
                if let next = agreed.accept(point) {
                    accepted = next
                    break
                }
            }
        }
        // 两路决策各自保持方向和最短动作间隔，补充路径不得改写主路径的历史。
        var confirmed: Mark?
        if let accepted {
            confirmed = combined.accept(Peak(mark: accepted, conflict: false, tick: tick))
        }
        for peak in c where peak.mark.score >= 0.34 {
            if peak.mark.action == .sit && (walkingThrough || waitingForRelease) { continue }
            let k = Int(peak.mark.action.rawValue)
            guard !peak.conflict, !primary.bed, k != 2 || !primary.lyingShort else { continue }
            let score = 0.52 * peak.mark.score + 0.28 * primary.mean(k, 3) + 0.20 * motion.mean(k, 3)
            if score >= 0.56 {
                let mark = Mark(action: peak.mark.action, peak: peak.mark.peak, score: score)
                let point = Peak(mark: mark, conflict: false, tick: tick)
                if walking <= 0.62 {
                    pending.append(point)
                } else if k == 1, walkingTicks >= 5, scores.support[48] > 0.60, scores.movement < 0.25,
                          primary.mean(1, 3) > 0.30, motion.mean(1, 3) > 0.60,
                          primary.mean(8, 5) < 0.10, primary.mean(21, 5) < 0.05 {
                    // 走到座位直接坐下时，步态树可能仍记着最后几步。只暂存多路支持且
                    // 不像弯腰取物的落座峰，最多等三秒，不占用起坐方向和冷却时间。
                    landing = point
                }
            }
        }
        if let point = landing, tick > point.tick, walking < 0.45, energy.x < 0.075,
           !waitingForRelease, confirmed == nil {
            landing = nil
            confirmed = combined.accept(Peak(mark: point.mark, conflict: false, tick: tick))
        }
        guard !pending.isEmpty, walking <= 0.50 else { return confirmed }
        var waiting = [Peak]()
        for point in pending {
            let k = Int(point.mark.action.rawValue)
            let bend = primary.mean(8, 5)
            let pick = primary.mean(21, 5)
            let weak = pick > 0.05 || bend > 0.10
            let competing = k == 1 && (max(bend, pick) > 0.20 || (weak && (point.tick == tick || primary.mean(1, 3) < 0.40)))
            let faded = tick > point.tick && max(primary.mean(k, 3), scores.support[k]) < 0.35
            if !supported(k) || scores.support[47 + k] < 0.55 || competing || faded {
                waiting.append(point)
            } else if confirmed == nil {
                confirmed = combined.accept(Peak(mark: point.mark, conflict: false, tick: tick))
            }
        }
        pending = waiting
        return confirmed
    }
}
