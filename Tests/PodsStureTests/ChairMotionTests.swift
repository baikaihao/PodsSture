// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import Testing
@testable import PodsSture

/// 这些人工波形只检验数值、时序和接线。跨用户准确率另用留出受试者的真实录制评估。
@MainActor struct ChairMotionTests {
    private func model() throws -> ChairModel { try ChairModel.bundled() }

    private func frame(_ time: Double, _ sample: ChairSample = .zero, ear: UInt8 = 1) -> ChairMotionFrame {
        ChairMotionFrame(time: time, received: time + 0.015, sample: sample,
                         gravity: SIMD3(0, 0, -1), quaternion: SIMD4(0, 0, 0, 1),
                         vertical: Double(sample.acceleration.z),
                         degrees: SIMD3<Double>(sample.rotation) * (180 / .pi), ear: ear)
    }

    private func gesture(_ time: Double, sit: Bool) -> ChairSample {
        let u = (time - 1.8) / 1.1
        func bell(_ center: Double, _ width: Double) -> Double {
            let x = (u - center) / width
            return exp(-x * x)
        }
        let noise = sin(time * 18) * 0.002
        let y = 0.07 * (bell(0.2, 0.24) - bell(0.9, 0.28))
        let z = (sit ? 0.25 : -0.25) * (bell(0.24, 0.22) - bell(0.77, 0.22))
        let pitch = -0.52 * bell(0.1, 0.24) + 0.62 * bell(0.73, 0.28)
        let rate = SIMD3(pitch, 0.09 * bell(0.5, 0.4), -0.14 * bell(0.4, 0.3))
        return ChairSample(acceleration: SIMD3<Float>(SIMD3(noise, y, z)), rotation: SIMD3<Float>(rate + noise))
    }

    private func steps(_ time: Double, moving: Bool) -> ChairSample {
        let k = 2 * Double.pi * 1.83 * time
        let noise = sin(time * 17) * 0.001
        let acceleration = SIMD3(0.055 * cos(k / 2), 0.10 * sin(k), 0.19 * sin(k + 0.7))
        let rotation = SIMD3(0.48 * sin(k + 0.5), 0.47 * cos(k / 2), 0.41 * sin(k / 2))
        return ChairSample(acceleration: SIMD3<Float>((moving ? acceleration : .zero) + noise),
                           rotation: SIMD3<Float>((moving ? rotation : .zero) + noise))
    }

    @Test func corruptedWeightsAreRejectedAndManualModeRemainsUsable() throws {
        var data = try Data(contentsOf: ChairModel.bundledURL())
        #expect(try ChairModel(data: data).version.hasPrefix("airpods-6x25-v1-"))
        data[data.count / 2] ^= 1
        #expect(throws: CocoaError.self) { try ChairModel(data: data) }
        #expect(throws: CocoaError.self) { try ChairModel(data: data.prefix(37)) }
        var tracker = ChairMotionTracker(model: nil)
        tracker.append(frame(0))
        #expect(tracker.state == nil)
        #expect(tracker.evidence == "modelUnavailable")
        tracker.correct(.sitting, at: 0)
        for i in 1...100 { tracker.append(frame(Double(i) / 50)) }
        #expect(tracker.state == .sitting)
        #expect(tracker.evidence == "manual")
        #expect(tracker.seconds(at: 2) == 2)
    }

    @Test func gesturesRequireEvidenceAndUseConfirmationTime() throws {
        let model = try model()
        for sit in [true, false] {
            for hz in [25, 50] {
                var tracker = ChairMotionTracker(model: model)
                var decisions = [ChairDecisionTrace]()
                for i in 0..<(8 * hz) {
                    let t = Double(i) / Double(hz)
                    tracker.append(frame(t, gesture(t, sit: sit)))
                    if let decision = tracker.decision, decision.transition != nil {
                        decisions.append(decision)
                        #expect(tracker.seconds(at: t) == 0)
                    }
                }
                #expect(decisions.count == 1)
                let event = try #require(decisions.first)
                #expect(event.transition == (sit ? ChairTransition.sit : .rise).rawValue)
                #expect(event.sensor > (event.peak ?? .infinity))
                #expect((3.5...5.5).contains(event.sensor))
                if hz == 25 { #expect(abs(event.sensor - (sit ? 4.56 : 4.76)) < 0.001) }
                #expect(tracker.state == (sit ? .sitting : .standing))
                #expect(tracker.seconds(at: 8) == Int(8 - event.sensor))
            }
        }
    }

    @Test func sustainedJoltsDoNotOverruleSittingOrDelayAnExplicitRise() {
        var gait = ChairGaitDetector()
        var state = ChairStateMachine(initial: .sitting)
        var values = [Double](repeating: 0, count: 53)
        values[52] = 0.98
        values[46] = 0.98
        let scores = ChairScores(primary: Array(values.prefix(45)), motion: Array(values.prefix(48)), support: values)
        // 已有振动时，即使活动网络持续报走、节律分数很高，也不能单凭它们取消坐姿。
        for tick in 0...80 {
            let energy = SIMD3(tick < 30 ? 0.055 : 0.11, 0.16, 0.045)
            let allowed = gait.allowsStart(energy: energy, rotationChange: 0.10, rhythm: 0.78,
                                          walking: 0.38, seated: true, valid: true)
            let rise = ChairActionDetector.Mark(action: .rise, peak: 15.7, score: 0.9)
            state.append(scores, energy: energy, walking: tick < 30 ? 0.12 : 0.38, allowsStart: allowed,
                         mark: tick == 80 ? rise : nil, tick: tick, initial: false, valid: true)
            if tick >= 30 { #expect(!allowed) }
            #expect(state.activity == (tick < 80 ? .sitting : .standing))
        }
    }

    @Test func rhythmicGaitAndShortStartsCanBothLeaveAVibratingSeat() {
        var background = ChairGaitDetector()
        for _ in 0..<50 {
            _ = background.allowsStart(energy: SIMD3(0.06, 0.15, 0.03), rotationChange: 0.08,
                                       rhythm: 0.31, walking: 0.32, seated: true, valid: true)
        }
        func allows(_ acceleration: Double, _ rotation: Double, _ rhythm: Double, _ walking: Double) -> Bool {
            var gait = background
            var result = false
            for _ in 0..<ChairGaitDetector.seatedTicks {
                result = gait.allowsStart(energy: SIMD3(acceleration, rotation, 0.05), rotationChange: 0.09,
                                          rhythm: rhythm, walking: walking, seated: true, valid: true)
            }
            return result
        }
        #expect(!allows(0.10, 0.40, 0.20, 0.70))
        #expect(allows(0.10, 0.40, 0.70, 0.70))
        #expect(!allows(0.10, 0.50, 0.20, 0.83))
        #expect(allows(0.15, 0.50, 0.20, 0.83))
        #expect(allows(0.11, 0.70, 0.20, 0.94))
        // 原地停稳后再起步，旧颠簸记录必须自然过期。
        for _ in 0..<50 {
            _ = background.allowsStart(energy: .zero, rotationChange: 0, rhythm: 0,
                                       walking: 0, seated: true, valid: true)
        }
        #expect(allows(0.10, 0.40, 0.20, 0.70))
    }

    @Test func delayedWalkDoesNotInheritTimeFromRejectedVibration() {
        var state = ChairStateMachine(initial: .sitting)
        let scores = ChairScores(primary: .init(repeating: 0, count: 45), motion: .init(repeating: 0, count: 48),
                                 support: .init(repeating: 0, count: 53))
        for tick in 0...40 {
            state.append(scores, energy: SIMD3(0.12, 0.4, 0.05), walking: 0.95, allowsStart: tick == 40,
                         mark: nil, tick: tick, initial: false, valid: true)
            #expect(state.activity == (tick == 40 ? .walking : .sitting))
        }
        #expect(state.remaining(after: 40) == 115)
        state.append(scores, energy: .zero, walking: 0, allowsStart: false, mark: nil,
                     tick: 41, initial: false, valid: true)
        #expect(state.activity == .standing)
        #expect(state.remaining(after: 41) == 115)
    }

    @Test func earlyVibrationNeedsRotationAsWellAsGaitEvidence() {
        func allows(rotation: Double, rhythm: Double) -> Bool {
            var gait = ChairGaitDetector()
            var result = false
            for _ in 0..<ChairGaitDetector.seatedTicks {
                result = gait.allowsStart(energy: SIMD3(0.1, rotation, 0.05), rotationChange: 0.13,
                                          rhythm: rhythm, walking: 0.72, seated: true, valid: true)
            }
            return result
        }
        #expect(!allows(rotation: 0.14, rhythm: 0.18))
        #expect(!allows(rotation: 0.14, rhythm: 0.65))
        #expect(!allows(rotation: 0.18, rhythm: 0.25))
        #expect(allows(rotation: 0.18, rhythm: 0.55))
        #expect(allows(rotation: 0.32, rhythm: 0.18))
    }

    @Test func rideNeedsThirtySecondsOfValidPassiveMovement() {
        let vibration = SIMD3(0.06, 0.11, 0.04)
        var ride = ChairRideDetector()
        func observe(_ energy: SIMD3<Double>, rhythm: Double = 0.30, walking: Double = 0.20,
                     valid: Bool = true) -> Bool {
            ride.append(energy: energy, rotationChange: 0.08, rhythm: rhythm, walking: walking, valid: valid)
        }
        for i in 1...150 {
            let detected = observe(vibration)
            #expect(detected == (i == 150))
        }
        #expect(!observe(vibration, valid: false))
        for _ in 1..<150 { #expect(!observe(vibration)) }
        #expect(observe(vibration))
        // 强步态即使只占窗口的一小段，也不能被之前的颠簸掩盖。
        for _ in 0..<7 { #expect(!observe(vibration, rhythm: 0.75, walking: 0.90)) }
        #expect(!observe(vibration))
        for _ in 0..<150 { #expect(!observe(.zero)) }
        #expect(!observe(vibration))
        for _ in 0..<150 { #expect(!observe(vibration, rhythm: 0.80)) }
    }

    @Test func aRideCanReviseAutomaticStandingButRespectsManualStanding() throws {
        let weights = try model()
        var automatic = ChairMotionTracker(model: weights)
        try automatic.restore(.init(sensor: 0, start: 0, activity: ChairActivity.standing.rawValue,
                                    ear: 1, manual: false, evidence: "motionRise"))
        var selected = ChairMotionTracker(model: weights)
        selected.correct(.standing, at: 0)
        var correction: ChairDecisionTrace?
        // 固定种子产生无固定步频的六轴抖动，两个入口逐帧接收相同输入。
        var seed: UInt64 = 12345
        func noise() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Float(seed >> 40) / 8_388_608 - 1
        }
        for i in 1...1_000 {
            let sample = ChairSample(acceleration: SIMD3(noise(), noise(), noise()) * 0.06,
                                     rotation: SIMD3(noise(), noise(), noise()) * 0.10)
            let point = frame(Double(i) / 25, sample)
            automatic.append(point)
            selected.append(point)
            if automatic.decision?.evidence == "motionRide" { correction = automatic.decision }
            #expect(selected.state == .standing)
        }
        let decision = try #require(correction)
        #expect(decision.sensor >= 30 && decision.transition == nil && decision.peak == nil)
        #expect(automatic.state == .sitting && selected.evidence == "manual")
        #expect(automatic.seconds(at: 40) == Int(40 - decision.sensor))
        automatic.interrupt()
        let handoff = try #require(automatic.handoff)
        #expect(handoff.evidence == "motionRide" && !handoff.manual)
        var resumed = ChairMotionTracker(model: weights)
        try resumed.restore(handoff)
        resumed.append(frame(45))
        let seconds = resumed.seconds(at: 45)
        let confirmed = resumed.correct(.sitting, at: 45)
        #expect(confirmed && resumed.seconds(at: 45) == seconds && seconds == Int(40 - decision.sensor))

        // 短断样可以续计推断的坐姿，重新接入后也必须能直接起步。
        for i in 0..<100 {
            let t = Double(i) / 25
            automatic.append(frame(45 + t, steps(t, moving: true)))
        }
        #expect(automatic.activity == .walking)
    }

    @Test func rideCannotOverrideARiseOrAnOngoingWalk() {
        let scores = ChairScores(primary: .init(repeating: 0, count: 45), motion: .init(repeating: 0, count: 48),
                                 support: .init(repeating: 0, count: 53))
        var state = ChairStateMachine()
        state.append(scores, energy: .zero, walking: 0, allowsStart: false, mark: nil,
                     tick: 150, initial: false, valid: true, rideDetected: true)
        #expect(state.activity == .sitting && state.inferredSeat && state.riding)
        var rising = state
        let rise = ChairActionDetector.Mark(action: .rise, peak: 30, score: 0.96)
        rising.append(scores, energy: .zero, walking: 0, allowsStart: false, mark: rise,
                      tick: 151, initial: false, valid: true, rideDetected: true)
        #expect(rising.activity == .standing && !rising.riding && !rising.inferredSeat)
        for tick in 151...174 {
            state.append(scores, energy: SIMD3(0.14, 0.60, 0.08), walking: 0.96, allowsStart: tick >= 156,
                         mark: nil, tick: tick, initial: false, valid: true, rideDetected: tick >= 160)
            #expect(state.activity == (tick < 156 ? .sitting : .walking))
        }
        state.append(scores, energy: .zero, walking: 0, allowsStart: false, mark: nil,
                     tick: 175, initial: false, valid: true)
        #expect(state.activity == .standing && !state.riding && state.remaining(after: 175) == nil)
    }

    @Test func aRideAllowsShortSmoothStepsButRejectsImpulses() {
        var background = ChairGaitDetector()
        for _ in 0..<50 {
            _ = background.allowsStart(energy: SIMD3(0.07, 0.12, 0.05), rotationChange: 0.10,
                                       rhythm: 0.3, walking: 0.25, seated: true, valid: true, riding: true)
        }
        func allows(_ change: Double) -> Bool {
            var gait = background
            var result = false
            for _ in 0..<ChairGaitDetector.seatedTicks {
                result = gait.allowsStart(energy: SIMD3(0.11, 0.46, 0.05), rotationChange: change,
                                          rhythm: 0.22, walking: 0.92, seated: true, valid: true, riding: true)
            }
            return result
        }
        #expect(!allows(0.24))
        #expect(allows(0.08))
    }

    @Test func aBumpyRideCanBeFollowedByActualWalkingWithoutAnotherCorrection() throws {
        var tracker = ChairMotionTracker(model: try model())
        let corrected = tracker.correct(.sitting, at: 0)
        #expect(corrected)
        var started: Double?
        for i in 1...500 {
            let t = Double(i) / 25
            let k = 2 * Double.pi * 2.1 * t
            // 先有背景振动，再有更大的周期性冲击。故意让频率落在步频范围内。
            let amplitude = t < 6 ? 0.45 : 1.0
            let acceleration = SIMD3(0.03 * cos(0.5 * k), 0.10 * sin(k), 0.16 * sin(k + 0.7))
            let rotation = SIMD3(0.07 * sin(1.8 * k), 0.07 * cos(1.5 * k + 0.3), 0.07 * sin(2.1 * k))
            let ride = ChairSample(acceleration: SIMD3<Float>(amplitude * acceleration),
                                   rotation: SIMD3<Float>(rotation))
            tracker.append(frame(t, t < 12 ? ride : steps(t, moving: true)))
            if t < 12 { #expect(tracker.activity == .sitting) }
            if tracker.activity == .walking, started == nil { started = t }
        }
        let first = try #require(started)
        #expect(first >= 12 && first < 16)
    }

    @Test func walksAndStopsShareOneStandingClock() throws {
        var tracker = ChairMotionTracker(model: try model())
        var states = [ChairActivity]()
        var start: Double?
        for i in 0...800 {
            let t = Double(i) / 25
            let moving = (t > 3 && t < 14) || (t > 18 && t < 22)
            tracker.append(frame(t, steps(t, moving: moving)))
            if let decision = tracker.decision {
                #expect(decision.transition == nil)
                states.append(tracker.activity)
                if start == nil { start = t }
            }
        }
        #expect(states == [.walking, .standing, .walking, .standing])
        #expect(tracker.state == .standing)
        let first = try #require(start)
        #expect(tracker.seconds(at: 32) == Int(32 - first))
    }

    @Test func walkingContinuesOnlyAcrossShortGapsOnTheSameEar() throws {
        let model = try model()
        let handoff = ChairHandoff(sensor: 6, start: 1, activity: ChairActivity.walking.rawValue, ear: 1,
                                   manual: false, evidence: "motionWalk", remaining: 115, origin: 0.16)
        for (gap, ear, expected) in [(0.4, UInt8(1), ChairActivity.walking),
                                     (0.4, UInt8(2), .standing), (1.1, UInt8(1), .standing)] {
            var tracker = ChairMotionTracker(model: model)
            try tracker.restore(handoff)
            for i in 0...4 {
                let t = 6 + gap + Double(i) / 25
                tracker.append(frame(t, steps(t, moving: true), ear: ear))
            }
            #expect(tracker.activity == expected)
            #expect(tracker.seconds(at: 6.16 + gap) == 5)
            #expect(tracker.decision?.transition == nil)
            for i in 5...1_800 {
                let t = 6 + gap + Double(i) / 25
                tracker.append(frame(t, steps(t, moving: false), ear: ear))
            }
            #expect(tracker.activity == .standing)
            #expect(tracker.seconds(at: 6 + gap + 72) == 77)
        }
    }

    @Test func stoppingAfterAWalkKeepsTheClockThroughLongStillness() throws {
        var tracker = ChairMotionTracker(model: try model())
        var first: Double?
        var resets = 0
        for i in 0...12_500 {
            let time = Double(i) / 25
            // 覆盖长走后静止超过 8 分钟，中间一段数值重复触发卷积窗口重建。
            let sample = (120..<122).contains(time) ? ChairSample.zero : steps(time, moving: time < 9)
            tracker.append(frame(time, sample))
            if tracker.activity == .walking, first == nil { first = time }
            if first != nil, tracker.state != .standing { resets += 1 }
        }
        let start = try #require(first)
        #expect(resets == 0)
        #expect(tracker.activity == .standing)
        #expect(tracker.seconds(at: 500) == Int(500 - start))
        for i in 1...200 {
            let t = Double(i) / 25
            tracker.append(frame(500 + t, gesture(t, sit: true)))
        }
        #expect(tracker.state == .sitting && tracker.evidence == "motionSit")
        #expect((3...4).contains(tracker.seconds(at: 508)))
    }

    @Test func aSingleImpulseCannotStartAStandingClock() {
        let scores = ChairScores(primary: .init(repeating: 0, count: 45), motion: .init(repeating: 0, count: 48),
                                 support: .init(repeating: 0, count: 53))
        var state = ChairStateMachine()
        for tick in 0...60 {
            let impulse = tick == 20
            state.append(scores, energy: impulse ? SIMD3(0.16, 0.45, 0.06) : .zero,
                         walking: impulse ? 0.95 : 0, allowsStart: true, mark: nil,
                         tick: tick, initial: true, valid: true)
            #expect(state.activity == .unknown)
        }
    }

    @Test func inferredSeatCanBeConfirmedAcrossHandoffWithoutResettingTime() throws {
        var tracker = ChairMotionTracker(model: try model())
        try tracker.restore(.init(sensor: 12, start: 2, activity: ChairActivity.sitting.rawValue,
                                  ear: 1, manual: false, evidence: "motionSeated", origin: 1))
        tracker.append(frame(17))
        let confirmed = tracker.correct(.sitting, at: 17)
        let repeated = tracker.correct(.sitting, at: 17)
        #expect(confirmed && !repeated)
        #expect(tracker.seconds(at: 17) == 10)
        tracker.interrupt()
        let handoff = try #require(tracker.handoff)
        #expect(handoff.evidence == "manual" && handoff.manual)
    }

    @Test func inferredSeatStillChecksVibrationButAllowsAShortWalk() {
        var estimated = ChairStateMachine(initial: .sitting, inferredSeat: true)
        var selected = ChairStateMachine(initial: .sitting)
        let scores = ChairScores(primary: .init(repeating: 0, count: 45), motion: .init(repeating: 0, count: 48),
                                 support: .init(repeating: 0, count: 53))
        for tick in 0..<20 {
            let energy = tick < 15 ? SIMD3(0.15, 0.55, 0.05) : .zero
            let gait = tick < 15 ? 0.96 : 0.0
            estimated.append(scores, energy: energy, walking: gait, allowsStart: tick >= 12,
                             mark: nil, tick: tick, initial: true, valid: true)
            selected.append(scores, energy: energy, walking: tick >= 12 ? gait : 0, allowsStart: true,
                            mark: nil, tick: tick, initial: true, valid: true)
            if tick < 12 { #expect(estimated.activity == .sitting) }
            if tick == 14 { #expect(estimated.activity == .walking) }
            #expect(selected.activity == .sitting)
        }
        #expect(estimated.activity == .standing && !estimated.inferredSeat)
    }

    @Test func sustainedSeatedEvidenceOnlyRevisesUnconfirmedPostures() {
        var values = [Double](repeating: 0, count: 53)
        values[48] = 0.95
        values[33] = 0.80
        let scores = ChairScores(primary: Array(values.prefix(45)), motion: Array(values.prefix(48)), support: values)
        for initial in [ChairActivity.unknown, .standing] {
            var state = ChairStateMachine(initial: initial, remaining: initial == .standing ? 100 : nil)
            var confirmed = ChairStateMachine(initial: .standing)
            for tick in 0..<120 {
                let energy = tick < 50 ? SIMD3<Double>.zero : SIMD3(0.01, 0.08, 0.004)
                state.append(scores, energy: energy, walking: 0, allowsStart: true, mark: nil,
                             tick: tick, initial: false, valid: true)
                confirmed.append(scores, energy: energy, walking: 0, allowsStart: true, mark: nil,
                                 tick: tick, initial: false, valid: true)
                if tick < 50 || (initial == .standing && tick < 100) { #expect(state.activity == initial) }
                #expect(confirmed.activity == .standing)
            }
            #expect(state.activity == .sitting)
            let rise = ChairActionDetector.Mark(action: .rise, peak: 23.7, score: 0.93)
            state.append(scores, energy: .zero, walking: 0, allowsStart: true, mark: rise,
                         tick: 120, initial: false, valid: true)
            #expect(state.activity == .standing)
        }
    }

    @Test func coldStartAndProlongedStillnessDoNotInventASeat() throws {
        let model = try model()
        var cold = ChairMotionTracker(model: model)
        var known = ChairMotionTracker(model: model)
        known.correct(.standing, at: 0)
        var changed = false
        for i in 1...2_000 {
            let t = Double(i) / 25
            let sample = frame(t, steps(t, moving: false))
            cold.append(sample)
            known.append(sample)
            if cold.state != nil || known.activity != .standing { changed = true }
        }
        #expect(!changed)
        #expect(known.seconds(at: 80) == 80)
    }

    @Test func correctionDropsAnUnconfirmedGesture() throws {
        var tracker = ChairMotionTracker(model: try model())
        for i in 0..<200 {
            let t = Double(i) / 25
            tracker.append(frame(t, gesture(t, sit: true)))
            if i == 85 { tracker.correct(.standing, at: t) }
        }
        #expect(tracker.activity == .standing)
        #expect(tracker.evidence == "manual")
        tracker.correct(.standing, at: 7)
        #expect(tracker.seconds(at: 8) == 4)
    }

    @Test func interruptionAndEarChangesNeverCountMissingTimeTwice() throws {
        var tracker = ChairMotionTracker(model: try model())
        tracker.correct(.standing, at: 0)
        for i in 1...110 { tracker.append(frame(Double(i) / 50)) }
        tracker.interrupt()
        tracker.interrupt()
        #expect(tracker.seconds(at: 6.2) == 2)
        tracker.append(frame(6.2))
        #expect(tracker.gap)
        for i in 311...370 { tracker.append(frame(Double(i) / 50)) }
        #expect(tracker.seconds(at: 7.4) == 3)
        tracker.append(frame(7.42, ear: 2))
        #expect(tracker.gap)
        tracker.append(frame(7.44, ear: 2))
        #expect(!tracker.gap)
        tracker.append(frame(9, ear: 2))
        #expect(tracker.gap)
        #expect(tracker.state == .standing)
        #expect(tracker.seconds(at: 9) == 3)
    }

    @Test func longGapDoesNotJoinTwoSeatedPeriods() throws {
        // 构造一小时坐姿和两小时空档，重连后不能把新样本计入之前的时段。
        let before = 10_000.0
        let after = before + 7_200
        var tracker = ChairMotionTracker(model: try model())
        try tracker.restore(.init(sensor: before, start: before - 3_600, activity: ChairActivity.sitting.rawValue,
                                  ear: 1, manual: false, evidence: "motionSit", origin: before - 4_000))
        #expect(tracker.seconds(at: before) == 3_600)
        tracker.interrupt()
        tracker.interrupt()
        for i in 0...25 {
            tracker.append(frame(after - 1 + Double(i) / 25))
            if i == 0 { #expect(tracker.gap) }
        }
        #expect(tracker.state == nil)
        #expect(tracker.seconds(at: after) == 0)
        #expect(tracker.evidence == nil)
        let corrected = tracker.correct(.sitting, at: after)
        #expect(corrected && tracker.seconds(at: after) == 0)
        for i in 1...25 { tracker.append(frame(after + Double(i) / 25)) }
        #expect(tracker.seconds(at: after + 1) == 1)
    }

    @Test(arguments: [59.999, 60.0, 60.001])
    func reconnectWindowUsesLastValidFrame(seconds: Double) throws {
        let model = try model()
        for posture in [ChairPosture.sitting, .standing] {
            var live = ChairMotionTracker(model: model)
            live.correct(posture, at: 0)
            for i in 1...100 { live.append(frame(Double(i) / 25)) }
            live.interrupt()
            live.interrupt()
            var replay = ChairMotionTracker(model: model)
            try replay.restore(try #require(live.handoff))
            let resumed = 4 + seconds
            let keep = seconds <= 60
            #expect(live.seconds(at: resumed) == (keep ? 4 : 0))
            var input = frame(resumed)
            live.append(input)
            input.recordedGap = true
            replay.append(input)
            for tracker in [live, replay] {
                #expect(tracker.gap)
                #expect(tracker.state == (keep ? posture : nil))
                #expect(tracker.seconds(at: resumed) == (keep ? 4 : 0))
                #expect(tracker.evidence == (keep ? "manual" : nil))
            }
            if !keep {
                let accepted = live.correct(posture, at: resumed)
                #expect(accepted && live.seconds(at: resumed) == 0)
            }
        }
    }

    @Test func implicitGapDiscardsWalkAndOldEvidence() throws {
        var tracker = ChairMotionTracker(model: try model())
        try tracker.restore(.init(sensor: 20, start: 5, activity: ChairActivity.walking.rawValue,
                                  ear: 1, manual: false, evidence: "motionWalk", remaining: 115, origin: 1))
        tracker.append(frame(20.04))
        tracker.append(frame(81))
        #expect(tracker.gap && tracker.state == nil && tracker.seconds(at: 81) == 0)
        tracker.interrupt()
        #expect(tracker.handoff == nil)
        for i in 1...200 {
            let t = Double(i) / 25
            tracker.append(frame(81 + t, gesture(t, sit: true)))
        }
        #expect(tracker.state == .sitting && tracker.evidence == "motionSit")
        #expect((3...4).contains(tracker.seconds(at: 89)))
    }

    @Test func manualChoiceAfterTimeoutStartsANewClock() {
        var tracker = ChairMotionTracker(model: nil)
        tracker.correct(.sitting, at: 5)
        tracker.interrupt()
        let accepted = tracker.correct(.sitting, at: 65.01)
        #expect(accepted && tracker.seconds(at: 65.01) == 0)
    }

    @Test func playbackRestoresForegroundHandoffAndMatchesEveryFrame() throws {
        let model = try model()
        var live = ChairMotionTracker(model: model)
        live.correct(.standing, at: 1)
        for i in 26...150 { live.append(frame(Double(i) / 25)) }
        live.interrupt()
        let handoff = try #require(live.handoff)
        #expect(handoff.manual && handoff.sensor == 6 && handoff.start == 1)
        var playback = ChairMotionTracker(model: model)
        try playback.restore(JSONDecoder().decode(ChairHandoff.self, from: JSONEncoder().encode(handoff)))
        #expect(throws: CocoaError.self) { try playback.restore(handoff) }
        var mismatch = false
        for i in 0..<400 {
            let t = Double(i) / 50
            let input = frame(t + 15, gesture(t, sit: true))
            live.append(input)
            var data = Data([0])
            ChairFrameCodec.append(input, gap: live.gap, to: &data)
            try ChairFrameCodec.read(data) { _, time, frame in
                playback.append(try #require(frame))
                if live.activity != playback.activity || live.evidence != playback.evidence ||
                    live.seconds(at: time) != playback.seconds(at: time) || live.gap != playback.gap ||
                    live.decision?.transition != playback.decision?.transition { mismatch = true }
            }
            if i == 0 { #expect(playback.seconds(at: 15) == 5) }
        }
        #expect(!mismatch)
        #expect(playback.state == .sitting)
    }

    @Test func unknownPostureKeepsTheOriginalStartAcrossDropoutsAndHandoffs() throws {
        let model = try model()
        var live = ChairMotionTracker(model: model)
        for i in 0...100 { live.append(frame(Double(i) / 25)) }
        live.interrupt()
        let handoff = try #require(live.handoff)
        let first = try #require(handoff.origin)
        #expect(first < 1 && handoff.activity == ChairActivity.unknown.rawValue)
        var tracker = ChairMotionTracker(model: model)
        var broken = handoff
        broken.origin = handoff.sensor + 1
        #expect(throws: CocoaError.self) { try tracker.restore(broken) }
        try tracker.restore(JSONDecoder().decode(ChairHandoff.self, from: JSONEncoder().encode(handoff)))
        for offset in [5.0, 40.0, 60.0] {
            for i in 0...100 { tracker.append(frame(offset + Double(i) / 25)) }
        }
        tracker.interrupt()
        #expect(tracker.handoff?.origin == first)
        #expect(tracker.state == nil && tracker.seconds(at: 64) == 0)
    }

    @Test func aGapPreservesInferredStandingWithoutMakingItConfirmed() throws {
        var tracker = ChairMotionTracker(model: try model())
        try tracker.restore(ChairHandoff(sensor: 5, start: 2, activity: 2, ear: 1,
                                         manual: false, evidence: "motionStop", remaining: 10))
        for i in 0...25 { tracker.append(frame(10 + Double(i) / 25, steps(Double(i) / 25, moving: false))) }
        #expect(tracker.state == .standing)
        tracker.interrupt()
        let carry = try #require(tracker.handoff)
        #expect((carry.remaining ?? 10) < 10)
        for i in 0...75 { tracker.append(frame(20 + Double(i) / 25, steps(Double(i) / 25, moving: false))) }
        #expect(tracker.state == .standing)
        #expect(tracker.seconds(at: 23) == 7)
        tracker.interrupt()
        #expect(tracker.handoff?.remaining == 1)
        tracker.append(frame(83.01))
        #expect(tracker.state == nil && tracker.seconds(at: 83.01) == 0)
    }

    @Test func manualConfirmationKeepsTheClockAndEndsStandingReview() throws {
        var tracker = ChairMotionTracker(model: try model())
        try tracker.restore(ChairHandoff(sensor: 5, start: 2, activity: 2, ear: 1,
                                         manual: false, evidence: "motionStop", remaining: 15))
        tracker.append(frame(10))
        let stale = tracker.correct(.sitting, at: 9)
        let earlier = tracker.correct(.sitting, at: Double(10).nextDown.nextDown)
        let confirmed = tracker.correct(.standing, at: Double(10).nextDown)
        let duplicate = tracker.correct(.standing, at: 10)
        #expect(!stale)
        #expect(!earlier)
        #expect(confirmed)
        #expect(!duplicate)
        #expect(tracker.seconds(at: 10) == 3)
        for i in 1...250 {
            let t = 10 + Double(i) / 25
            tracker.append(frame(t, steps(t, moving: false)))
        }
        #expect(tracker.activity == .standing && tracker.evidence == "manual")
        #expect(tracker.seconds(at: 20) == 13)
        tracker.interrupt()
        let value = try #require(tracker.handoff)
        #expect(value.manual && value.remaining == nil)
    }

    @Test func repeatedSensorValuesDoNotEraseAConfirmedPosture() throws {
        let model = try model()
        for sit in [true, false] {
            var tracker = ChairMotionTracker(model: model)
            for i in 0..<450 {
                let t = Double(i) / 25
                let sample = t < 8 ? gesture(t, sit: sit) : (t < 11 ? .zero : steps(t, moving: false))
                tracker.append(frame(t, sample))
            }
            #expect(tracker.state == (sit ? .sitting : .standing))
            #expect(tracker.seconds(at: 18) > 12)
        }
    }

    @Test func stepsRejectAConflictingDropAndAllowSittingAgainAfterAMissedRise() {
        var detector = ChairActionDetector()
        var accepted = [Int]()
        for tick in 0..<60 {
            let walking = (14..<35).contains(tick)
            let active = (5..<9).contains(tick) || (23..<27).contains(tick) || (42..<46).contains(tick)
            var values = [Double](repeating: 0, count: 53)
            values[1] = active ? 0.95 : 0
            values[4] = values[1]
            values[48] = walking ? 0.05 : 0.99
            let scores = ChairScores(primary: Array(values.prefix(45)), motion: Array(values.prefix(48)), support: values)
            if let mark = detector.append(scores, walking: walking ? 0.85 : 0, valid: true,
                                          tick: tick, time: Double(tick) / 5,
                                          activity: walking ? .walking : .standing,
                                          energy: walking ? SIMD3(0.16, 0.5, 0.06) : .zero) {
                #expect(mark.action == .sit)
                accepted.append(tick)
            }
        }
        #expect(accepted.count == 2)
        #expect(accepted.first.map { $0 < 14 } == true)
        #expect(accepted.last.map { $0 > 35 } == true)
    }

    @Test func sideRotationNeedsAFullWindowAndDominantLateralMotion() {
        for sign in [-1.0, 1.0] {
            for mixed in [false, true] {
                var features = ChairMotionFeatures()
                let rotation = SIMD3<Float>(mixed ? 0.8 : 0.1, Float(sign) * 0.6, 0.2)
                let sample = ChairSample(acceleration: .zero, rotation: rotation)
                for _ in 0..<99 { _ = features.append(sample) }
                #expect(!features.hasDominantSideRotation(features.action()))
                _ = features.append(sample)
                #expect(features.hasDominantSideRotation(features.action()) == !mixed)
            }
        }
    }

    @Test func turningBeforeSittingRequiresSettlingAndDoesNotBlockTheNextSeat() throws {
        func decisions(turning: Bool, continueMoving: Bool, interrupted: Bool) -> [Int] {
            var detector = ChairActionDetector()
            var times = [Int]()
            for tick in 0..<50 {
                let active = (5..<9).contains(tick) || (30..<34).contains(tick)
                let motion = continueMoving && (10...20).contains(tick)
                var values = [Double](repeating: 0, count: 53)
                values[1] = active ? 0.95 : 0
                // 复核不通过后，未回落的同次动作在 3 秒附近又出现一个高峰。
                if continueMoving, (9...18).contains(tick) { values[1] = (14...16).contains(tick) ? 0.98 : 0.58 }
                values[4] = values[1]
                values[48] = 0.99
                let scores = ChairScores(primary: Array(values.prefix(45)), motion: Array(values.prefix(48)), support: values)
                if let mark = detector.append(scores, walking: 0, valid: !interrupted || tick != 12,
                                              tick: tick, time: Double(tick) / 5, activity: .standing,
                                              energy: motion ? SIMD3(0.25, 1, 0.08) : .zero,
                                              turning: turning && tick < 15) {
                    #expect(mark.action == .sit)
                    times.append(tick)
                }
            }
            return times
        }
        let immediate = try #require(decisions(turning: false, continueMoving: false, interrupted: false).first)
        #expect(decisions(turning: true, continueMoving: false, interrupted: false) == [immediate + 6])
        for interrupted in [true, false] {
            let times = decisions(turning: true, continueMoving: !interrupted, interrupted: interrupted)
            #expect(times.count == 1 && times.first.map { $0 >= 30 } == true)
        }
    }

    @Test func unsupportedHeadMovementDoesNotConsumeTheNextRise() {
        var detector = ChairActionDetector()
        var accepted = [Int]()
        for tick in 0..<45 {
            let early = (6..<10).contains(tick)
            let later = (31..<35).contains(tick)
            var scores = [Double](repeating: 0, count: 53)
            scores[2] = early || later ? 0.66 : 0
            scores[5] = scores[2]
            var other = scores
            other[2] = later ? 0.95 : 0.04
            other[49] = later ? 0.98 : 0.05
            let x = ChairScores(primary: Array(scores.prefix(45)), motion: Array(other.prefix(48)), support: other)
            if let mark = detector.append(x, walking: 0, valid: true, tick: tick, time: Double(tick) / 5,
                                          activity: .sitting, energy: .zero) {
                #expect(mark.action == .rise)
                accepted.append(tick)
            }
        }
        #expect(accepted.count == 1)
        #expect(accepted.first.map { $0 >= 31 } == true)
    }

    @Test func aGentleUprightActivityMustSettleBeforeItCanSupportStanding() {
        var scores = [Double](repeating: 0, count: 53)
        scores[49] = 0.83
        scores[16] = 0.45
        let x = ChairScores(primary: Array(scores.prefix(45)), motion: Array(scores.prefix(48)), support: scores)
        for initial in [ChairActivity.unknown, .sitting] {
            var state = ChairStateMachine(initial: initial)
            for tick in 0..<16 {
                state.append(x, energy: SIMD3(0.025, 0.21, 0.015), walking: 0, allowsStart: true,
                             mark: nil, tick: tick, initial: true, valid: true)
            }
            #expect(state.activity == initial)
            for tick in 16..<22 {
                state.append(x, energy: SIMD3(0.005, 0.02, 0.002), walking: 0, allowsStart: true,
                             mark: nil, tick: tick, initial: true, valid: true)
            }
            #expect(state.activity == (initial == .unknown ? .standing : .sitting))
        }
    }

    @Test func invalidFramesAreIgnoredWithoutPoisoningTheNextPrediction() throws {
        var tracker = ChairMotionTracker(model: try model())
        tracker.append(frame(.infinity))
        tracker.append(frame(.greatestFiniteMagnitude))
        tracker.append(frame(15, ChairSample(acceleration: SIMD3(.nan, 0, 0), rotation: .zero)))
        tracker.append(frame(16, ear: 255))
        #expect(tracker.state == nil)
        for i in 0..<200 {
            let time = Double(i) / 25
            tracker.append(frame(time, gesture(time, sit: true)))
        }
        #expect(tracker.state == .sitting)
        #expect(tracker.seconds(at: .nan) == 0)
    }

    @Test func resamplingRejectsOutOfOrderFramesAndStaysOnSensorTime() {
        var resampler = ChairSignalProcessor()
        var samples = [Double]()
        let signal = ChairSample(acceleration: SIMD3(0.5, -0.3, 0.4), rotation: SIMD3(0.1, 0.2, 0.3))
        var error: Float = 0
        for i in 0...500 where i != 1 && i != 170 {
            let t = 91_234 + Double(i) / 50
            resampler.append(frame(t, signal)) { sample, time in
                samples.append(time)
                error = max(error, abs(sample.acceleration.y - signal.acceleration.y))
            }
            resampler.append(frame(t - 0.003)) { _, _ in Issue.record("时间倒退的帧被送入模型") }
        }
        #expect(error < 0.00001)
        #expect(samples.count == 249)
        #expect(samples.enumerated().allSatisfy { abs($0.element - 91_234 - Double($0.offset) / 25) < 1e-6 })
    }

    @Test func v2KeepsAxesUnitsAndBoundariesAndRejectsTruncation() throws {
        let source = frame(2.12, gesture(2.12, sit: false), ear: 2)
        var data = Data()
        ChairFrameCodec.boundary(.standing, time: 1.3, to: &data)
        data.append(ChairFrameCodec.Code.frame.rawValue)
        ChairFrameCodec.append(source, gap: true, to: &data)
        ChairFrameCodec.boundary(.sampleGap, time: 2.2, to: &data)
        #expect(data.count == 121)
        #expect(data[111] == 1)
        var actions = [ChairFrameCodec.Code]()
        try ChairFrameCodec.read(data) { code, time, value in
            actions.append(code)
            if let value {
                #expect(time == source.time)
                #expect(value.received == source.received)
                #expect(value.sample == source.sample)
                #expect(value.gravity == source.gravity)
                #expect(value.quaternion == source.quaternion)
                #expect(value.degrees == source.degrees)
                #expect(value.vertical == source.vertical)
                #expect(value.ear == source.ear)
                #expect(value.recordedGap)
            }
        }
        #expect(actions == [.standing, .frame, .sampleGap])
        for broken in [data.dropLast(), data.prefix(110), Data([255])] {
            #expect(throws: CocoaError.self) { try ChairFrameCodec.read(broken) { _, _, _ in } }
        }
    }
}

extension ChairMotionTests {
    @Test func initialVerticalOscillationDoesNotStartWalkingClock() throws {
        var base = ChairMotionTracker(model: try ChairModel(contentsOf: ChairModel.bundledURL()))
        var tracker = ChairMotionTracker()
        var provisionalWalk = false
        for i in 0..<150 {
            let t = Double(i) / 50
            let signal = steps(t, moving: true)
            let n = Float(sin(t * 17) * 0.001)
            let sample = ChairSample(acceleration: SIMD3(n, n, signal.acceleration.z), rotation: signal.rotation)
            let point = frame(t, sample)
            base.append(point)
            tracker.append(point)
            if base.activity == .walking { provisionalWalk = true }
            #expect(tracker.decision == nil && tracker.state == nil)
        }
        #expect(provisionalWalk)
        #expect(tracker.preview == .tentativeSitting && tracker.seconds(at: 3) == 0)
    }

    @Test func reviewDoesNotInventASeatAfterStopping() throws {
        var tracker = ChairMotionTracker()
        var events = [ChairActivity]()
        var start: Double?
        for i in 0...2000 {
            let t = Double(i) / 50
            let moving = t < 5 || (8..<10).contains(t) || (15..<20).contains(t)
            tracker.append(frame(t, steps(t, moving: moving)))
            if tracker.decision != nil {
                events.append(tracker.activity)
                if start == nil { start = t }
            }
        }
        #expect(events == [.walking, .standing, .walking, .standing, .walking, .standing])
        let first = try #require(start)
        #expect(first >= 2.5 && first < 3)
        #expect(tracker.seconds(at: 40) == Int(40 - first))
    }

    @Test func reviewKeepsShortWalkAfterSit() throws {
        // 用独立的基础模型作对照。起步前的坐姿证据不能吞掉基础模型已确认的短走。
        // 3 秒的慢步模拟波形本身可能没有得到确认，另测更快的步频和 5 秒连续步行。
        let model = try ChairModel(contentsOf: ChairModel.bundledURL())
        for (rate, duration) in [(1.83, 3.0), (2.20, 3.0), (1.83, 5.0)] {
            var base = ChairMotionTracker(model: model)
            var tracker = ChairMotionTracker()
            var starts = [Double]()
            var reference = [Double]()
            for i in 0...1250 {
                let t = Double(i) / 50
                let moving = (10..<(10 + duration)).contains(t)
                let signal = t < 9 ? gesture(t, sit: true) : steps(t * (rate / 1.83), moving: moving)
                let value = frame(t, signal)
                base.append(value)
                tracker.append(value)
                if t == 9 { #expect(tracker.state == .sitting && base.state == .sitting) }
                if base.decision?.evidence == "motionWalk" { reference.append(t) }
                if tracker.decision?.evidence == "motionWalk" { starts.append(t) }
            }
            if rate > 2 || duration > 3 { #expect(!reference.isEmpty) }
            #expect(starts == reference)
            if !reference.isEmpty { #expect(tracker.state == .standing) }
        }
    }
}
