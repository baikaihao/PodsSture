// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, AirPodsPosture by PodsStats（baikaihao） https://github.com/baikaihao/AirPodsPosture

import Testing
@testable import AirPodsPosture

@MainActor struct ShortStepTests {
    private func stepScores(_ moving: Double) -> ChairScores {
        var values = [Double](repeating: 0, count: 53)
        values[49] = 0.995
        values[46] = moving
        values[52] = moving
        return ChairScores(primary: Array(values.prefix(45)), motion: Array(values.prefix(48)), support: values)
    }

    @Test func shortStepRequiresRealSamplesAndDistinguishesOneWayRotation() throws {
        for reverses in [false, true] {
            var features = ChairMotionFeatures()
            for index in 0..<40 {
                let rotation: Float = reverses && index >= 30 ? -0.50 : 0.50
                let sample = ChairSample(acceleration: SIMD3(0, 0, 0.12), rotation: SIMD3(rotation, 0, 0))
                _ = features.append(index < 20 ? .zero : sample)
                if index == 18 {
                    #expect(features.shortStep(gait: features.gait(), action: features.action()) == nil)
                }
            }
            let step = try #require(features.shortStep(gait: features.gait(), action: features.action()))
            #expect(step.accelerating)
            #expect(step.varyingRotation == reverses)
        }
    }

    @Test func shortStepNeverBypassesVibrationReview() {
        var gait = ChairGaitDetector()
        func observe(change: Double, walking: Double = 0.90, riding: Bool = false) -> Bool {
            _ = gait.allowsStart(energy: SIMD3(0.14, 0.50, 0.05), rotationChange: change, rhythm: 0.70,
                                 walking: walking, seated: true, valid: true, riding: riding)
            return gait.allowsShortStep
        }
        #expect(!observe(change: 0.08, riding: true))
        #expect(!observe(change: 0.08, walking: 0.20))
        #expect(observe(change: 0.08))
        for _ in 0..<30 { #expect(!observe(change: 0.30)) }
        // 刚从颠簸转入平滑活动时不能缩短原来的起步复核。
        for _ in 0..<7 { #expect(!observe(change: 0.08)) }
        for _ in 0..<50 { _ = observe(change: 0.08) }
        #expect(observe(change: 0.08))
    }

    @Test func earlySeatedStartNeedsConsecutiveEvidence() {
        let clear = ChairMotionFeatures.ShortStep(accelerating: true, varyingRotation: true)
        let turn = ChairMotionFeatures.ShortStep(accelerating: true, varyingRotation: false)
        var seats = Array(repeating: ChairStateMachine(initial: .sitting), count: 4)
        for tick in 0...6 {
            for i in seats.indices {
                let active = tick >= 4
                seats[i].append(stepScores(active ? 0.90 : 0), energy: active ? SIMD3(0.14, 0.50, 0.05) : .zero,
                                walking: active ? 0.75 : 0, allowsStart: !(i == 1 && tick == 5), mark: nil,
                                tick: tick, initial: true, valid: !(i == 2 && tick == 5),
                                shortStep: active ? (i == 3 ? turn : clear) : nil)
                #expect(seats[i].activity == (i == 0 && tick == 6 ? .walking : .sitting))
            }
        }
    }

    @Test func aShortPauseInScoresIsDifferentFromStopping() {
        var state = ChairStateMachine(initial: .standing)
        let step = ChairMotionFeatures.ShortStep(accelerating: true, varyingRotation: true)
        for tick in 0...12 {
            let starts = tick == 4 || tick == 10
            let active = starts || tick == 5 || tick == 6 || tick == 11
            let moving = starts ? 0.55 : (active ? 0.27 : 0)
            state.append(stepScores(moving), energy: active ? SIMD3(0.14, 0.50, 0.05) : .zero,
                         walking: active ? 0.20 : 0, allowsStart: true, mark: nil, tick: tick,
                         initial: true, valid: true, shortStep: active ? step : nil)
            #expect(state.activity == (active ? .walking : .standing))
        }
    }
}
