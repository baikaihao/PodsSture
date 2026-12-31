// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Testing
@testable import PodsSture

struct SeatedMotionTests {
    private func scores(moving: Double = 0, primary: Double = 0, motion: Double = 0,
                        support: Double = 0, seated: Double = 0) -> ChairScores {
        func values(_ count: Int, _ action: Double) -> [Double] {
            var x = [Double](repeating: 0, count: count)
            x[1] = action
            x[4] = action
            if count > 46 { x[46] = moving }
            if count > 52 {
                x[48] = seated
                x[49] = 1 - seated
                x[52] = moving
            }
            return x
        }
        return ChairScores(primary: values(45, primary), motion: values(48, motion), support: values(53, support))
    }

    @Test func vibrationCheckNeedsValidHistoryAndRespectsRideExit() {
        var gait = ChairGaitDetector()
        func observe(seated: Bool = true, riding: Bool = false, valid: Bool = true, shake: Bool = true) -> Bool {
            _ = gait.allowsStart(energy: SIMD3(0.13, 0.50, 0.06), rotationChange: shake ? 0.25 : 0.05,
                                  rhythm: 0.65, walking: 0.97, seated: seated, valid: valid, riding: riding)
            return gait.needsMovementCheck
        }
        for _ in 0..<9 { #expect(!observe()) }
        #expect(!observe(valid: false))
        #expect(observe())
        #expect(!observe(seated: false))
        #expect(!observe(riding: true))
        for _ in 0..<50 { _ = observe(shake: false) }
        #expect(!observe(shake: false))
    }

    @Test func suddenShakingNeedsMoreThanAHighGaitScore() {
        func allows(seated: Bool, rotationChange: Double, rhythm: Double) -> Bool {
            var gait = ChairGaitDetector()
            var result = false
            for _ in 0..<ChairGaitDetector.seatedTicks {
                result = gait.allowsStart(energy: SIMD3(0.13, 0.25, 0.06), rotationChange: rotationChange,
                                          rhythm: rhythm, walking: 0.92, seated: seated, valid: true)
            }
            return result
        }
        #expect(!allows(seated: true, rotationChange: 0.20, rhythm: 0.25))
        #expect(allows(seated: false, rotationChange: 0.20, rhythm: 0.25))
        #expect(allows(seated: true, rotationChange: 0.06, rhythm: 0.25))
        #expect(allows(seated: true, rotationChange: 0.20, rhythm: 0.65))
    }

    @Test func aTurnDuringRecoveryNeedsSupportUntilTheWindowIsFull() {
        var gait = ChairGaitDetector()
        func observe(_ moving: Double) -> Bool {
            gait.allowsStart(energy: SIMD3(0.14, 2.4, 0.07), rotationChange: 0.4, rhythm: 0.1,
                             walking: 0.85, seated: true, valid: true) && moving >= gait.minimumMovement
        }
        #expect(!observe(0.1))
        #expect(observe(0.8))
        for _ in 2..<ChairGaitDetector.seatedTicks - 1 { #expect(!observe(0.1)) }
        #expect(observe(0.1))
    }

    @Test func noisyRecoveryCanUseEitherRhythmOrMovement() {
        var history = ChairGaitDetector()
        func start(_ gait: inout ChairGaitDetector, rhythm: Double, moving: Double) -> Bool {
            gait.allowsStart(energy: SIMD3(0.12, 0.52, 0.05), rotationChange: 0.22, rhythm: rhythm,
                             walking: 0.9, seated: true, valid: true) && moving >= gait.minimumMovement
        }
        for _ in 0..<5 { _ = start(&history, rhythm: 0.2, moving: 0.12) }
        #expect(!start(&history, rhythm: 0.2, moving: 0.12))
        #expect(start(&history, rhythm: 0.2, moving: 0.8))
        var rhythmic = ChairGaitDetector()
        for _ in 0..<6 { _ = start(&rhythmic, rhythm: 0.8, moving: 0.1) }
        #expect(start(&rhythmic, rhythm: 0.8, moving: 0.1))
    }

    @Test func aVetoPreventsDepartureButRetainsIndependentMovementEvidence() {
        var state = ChairStateMachine(initial: .sitting)
        for tick in 0...12 {
            state.append(scores(moving: 0.95), energy: SIMD3(0.10, 0.19, 0.05), walking: 0.65,
                         allowsStart: tick == 12, mark: nil, tick: tick, initial: false, valid: true,
                         needsMovementCheck: true)
            #expect(state.activity == (tick == 12 ? .walking : .sitting))
        }
        #expect(state.remaining(after: 12) == 115)
    }

    @Test func highTreeScoresNeedConsecutiveMovementWhenVibrating() {
        for inferred in [false, true] {
            var state = ChairStateMachine(initial: .sitting, inferredSeat: inferred)
            for tick in 0...20 {
                let moving = [8, 12, 14, 15, 16, 17, 19, 20].contains(tick) ? 0.85 : 0.01
                state.append(scores(moving: moving), energy: SIMD3(0.14, 0.55, 0.08), walking: 0.98,
                             allowsStart: tick != 15 && tick != 16, mark: nil, tick: tick, initial: false, valid: tick != 17,
                             needsMovementCheck: true)
                #expect(state.activity == (tick == 20 ? .walking : .sitting))
            }
            #expect(state.remaining(after: 20) == 115)
        }
    }

    @Test func vibrationDoesNotDelayARiseOrAWellSupportedShortWalk() {
        for rising in [false, true] {
            var state = ChairStateMachine(initial: .sitting)
            let mark = ChairActionDetector.Mark(action: .rise, peak: 0.9, score: 0.84)
            for tick in 0...6 {
                state.append(scores(moving: !rising && tick >= 5 ? 0.88 : 0.01),
                             energy: SIMD3(0.12, 0.55, 0.05), walking: 0.95, allowsStart: !rising,
                             mark: rising && tick == 6 ? mark : nil, tick: tick, initial: false,
                             valid: true, needsMovementCheck: true)
                if tick < 6 { #expect(state.activity == .sitting) }
            }
            #expect(state.activity == (rising ? .standing : .walking))
        }
    }

    @Test func anOldStepCannotKeepVotingAgainstASeat() {
        var evidence = PostureEvidence()
        func observe(_ index: Int, walking: Bool) -> PostureEvidence.Decision {
            let s = walking ? 0.98 : 0.01
            let t = 3 + Double(index) / 2
            return evidence.update(.init(time: t, received: t + 0.02, events: .init(current: .seated, sit: 0),
                motion: walking, proposed: walking, impact: false, native: true, verticalNoise: false, tilted: false,
                scores: .init(upright: s, nonSeat: s, walking: s, descending: 0, rising: 0, sitAction: 0)))
        }
        for i in 0..<7 { #expect(observe(i, walking: true) == .seated) }
        #expect(observe(7, walking: true) == .upright)
        for i in 8..<24 { #expect(observe(i, walking: false) == .seated) }
        // 连续的新步态仍应能跨过两个不重叠的复核窗口。
        for i in 24..<38 {
            let value = observe(i, walking: true)
            if i >= 31 { #expect(value == .upright) }
        }
    }

    @Test func aDescentOverlappingTheLastStepsMustActuallySettle() throws {
        enum Path { case settle, keepWalking, invalid, turn, resume, expire, weak }
        func detect(_ path: Path) -> [(Int, ChairActionDetector.Mark)] {
            var detector = ChairActionDetector()
            var results: [(Int, ChairActionDetector.Mark)] = []
            for tick in 0...35 {
                let dropping = (5...12).contains(tick)
                let peak = (5...8).contains(tick)
                let steady = path != .keepWalking && tick >= (path == .expire ? 30 : 17)
                let output = scores(moving: path == .resume && tick == 14 ? 0.95 : 0.04,
                                    primary: dropping ? 0.36 : 0, motion: dropping ? 0.84 : 0,
                                    support: peak ? 0.96 : 0, seated: path == .weak ? 0.4 : 0.85)
                if let mark = detector.append(output, walking: steady ? 0.18 : 0.92,
                    valid: path != .invalid || tick != 14, tick: tick, time: Double(tick) / 5,
                    activity: .walking, energy: steady ? SIMD3(0.03, 0.13, 0.01) : SIMD3(0.15, 0.5, 0.05),
                    turning: path == .turn && tick == 14) {
                    results.append((tick, mark))
                }
            }
            return results
        }
        let landed = detect(.settle)
        #expect(landed.count == 1)
        let (tick, mark) = try #require(landed.first)
        #expect(tick == 17 && mark.action == .sit)
        #expect(mark.peak < Double(tick) / 5)
        for path in [Path.keepWalking, .invalid, .turn, .resume, .expire, .weak] {
            #expect(detect(path).isEmpty)
        }
    }
}
