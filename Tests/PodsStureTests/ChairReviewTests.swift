// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import Testing
@testable import PodsSture

struct ChairReviewTests {
    @Test func strideRecoveryCannotCombineInterruptedEvidence() {
        var evidence = ChairStrideEvidence()
        func strong() -> Bool {
            evidence.append(walking: true, gait: 0.98, movement: 0.92, rhythm: 0.81)
        }
        // 停步、振动否决、缺少任一模型支持或节律中断都必须重新计数。
        for (walking, gait, movement, rhythm) in [(false, 1.0, 1.0, 1.0), (true, 0.90, 1.0, 1.0),
                                                 (true, 1.0, 0.75, 1.0), (true, 1.0, 1.0, 0.55)] {
            for _ in 0..<4 { #expect(!strong()) }
            let accepted = evidence.append(walking: walking, gait: gait, movement: movement, rhythm: rhythm)
            #expect(!accepted)
        }
        for _ in 0..<4 { #expect(!strong()) }
        #expect(strong())
        #expect(strong())
    }

    private func footfall(_ t: Double) -> ChairMotionFrame {
        let phase = (t - 7) * 2.25 * 2 * Double.pi
        let noise = sin(t * 17) * 0.001
        let moving = (7..<20).contains(t) ? 1.0 : 0.0
        let a = SIMD3(0.105 * sin(phase / 2), 0.083 * sin(phase + 0.4),
                      0.5 * (sin(phase) + 0.4 * cos(2 * phase)))
        let w = SIMD3(0.67 * cos(phase), 0.52 * cos(phase / 2), 0.39 * sin(phase + 0.5))
        let sample = ChairSample(acceleration: SIMD3<Float>(noise + moving * a),
                                 rotation: SIMD3<Float>(noise + moving * w))
        return ChairMotionFrame(time: 100 + t, received: 100.01 + t, sample: sample,
                                gravity: SIMD3(0, 0, -1), quaternion: .zero, vertical: 0, degrees: .zero, ear: 1)
    }

    @Test func walkingAtStartupSurvivesRepeatedImpacts() throws {
        var tracker = ChairMotionTracker()
        var decisions = [String]()
        var firstWalk: Double?
        var tentativeSeat = false
        // 从脚步已经连续出现时开始监测，跨过多轮坐姿复核，随后原地停步。
        for i in 0...900 {
            let elapsed = Double(i) / 50
            let point = footfall(7 + elapsed)
            tracker.append(point)
            if tracker.preview == .tentativeSitting { tentativeSeat = true }
            if let decision = tracker.decision {
                decisions.append(decision.evidence)
                if firstWalk == nil && tracker.activity == .walking { firstWalk = elapsed }
            }
        }
        let start = try #require(firstWalk)
        #expect(start >= 2.5 && start < 5)
        #expect(!tentativeSeat)
        #expect(decisions == ["motionWalk", "motionStop"])
        #expect(tracker.activity == .standing)
    }

    @Test func passiveBumpsAtStartupDoNotStartWalking() {
        var tracker = ChairMotionTracker()
        for i in 0...600 {
            let t = Double(i) / 50
            let phase = 2 * Double.pi * 2.1 * t
            // 步频附近的周期性颠簸，缺少随脚步交替的头部转动。
            let acceleration = SIMD3(0.03 * cos(phase / 2), 0.10 * sin(phase), 0.16 * sin(phase + 0.7))
            let rotation = SIMD3(0.07 * sin(1.8 * phase), 0.07 * cos(1.5 * phase), 0.07 * sin(2.1 * phase))
            let sample = ChairSample(acceleration: SIMD3<Float>(acceleration), rotation: SIMD3<Float>(rotation))
            tracker.append(ChairMotionFrame(time: t, received: t + 0.01, sample: sample,
                gravity: SIMD3(0, 0, -1), quaternion: .zero, vertical: 0, degrees: .zero, ear: 1))
            if tracker.state == .standing || tracker.preview == .likelyWalking {
                Issue.record("第 \(t) 秒将颠簸误认为步行")
                return
            }
        }
    }

    @Test func repeatedFootfallsCanReleaseARejectedStart() throws {
        var tracker = ChairMotionTracker(model: try ChairModel.bundled())
        try tracker.restore(.init(sensor: 100, start: 40, activity: 1, ear: 1, manual: false,
                                  evidence: "motionSeated", origin: 20))
        var held = false
        var decisions = [String]()
        // 纯合成信号。先静坐 7 秒，随后每步都有垂直冲击且左右交替摆动，最后停稳。
        for i in 1...1250 {
            let t = Double(i) / 50
            let point = footfall(t)
            if tracker.append(point)?.activity == .walking && tracker.state == .sitting { held = true }
            if let decision = tracker.decision {
                decisions.append(decision.evidence)
                if decision.evidence == "motionWalk" {
                    #expect(held && t > 7 && t < 13)
                    #expect(tracker.seconds(at: point.time) == 0)
                }
            }
            if i == 950 { #expect(tracker.activity == .walking) }
        }
        #expect(decisions == ["motionWalk", "motionStop"])
        #expect(tracker.activity == .standing)
        #expect(tracker.seconds(at: 125) >= 12)
    }

    private func frame(_ i: Int, ear: UInt8 = 1, frozen: Bool = false, gap: Bool = false) -> ChairMotionFrame {
        let t = Double(i) / 50
        let n: Float = frozen ? 0 : Float(sin(t * 17) * 0.001)
        return ChairMotionFrame(time: t, received: t + 0.015,
            sample: .init(acceleration: SIMD3(n, n, n), rotation: SIMD3(n, n, n)),
            gravity: SIMD3(0, 0, -1), quaternion: .zero, vertical: 0, degrees: .zero, ear: ear, recordedGap: gap)
    }

    @Test func onlyPreviewUntilConfirmation() throws {
        var tracker = ChairMotionTracker()
        for i in 0..<125 { tracker.append(frame(i)) }
        #expect(tracker.preview == nil)
        tracker.append(frame(125))
        #expect(tracker.preview == .tentativeSitting)
        #expect(tracker.state == nil && tracker.decision == nil && tracker.seconds(at: 2.5) == 0)
        for i in 126...500 { tracker.append(frame(i)) }
        #expect(tracker.state == nil && tracker.seconds(at: 10) == 0)
        let accepted = tracker.correct(.sitting, at: 10)
        #expect(accepted)
        #expect(tracker.preview == nil && tracker.seconds(at: 10) == 0)
        for i in 501...800 { tracker.append(frame(i)) }
        #expect(tracker.evidence == "manual" && tracker.seconds(at: 16) == 6)
        tracker.interrupt()
        let saved = try #require(tracker.handoff)
        var restored = ChairMotionTracker()
        try restored.restore(saved)
        restored.append(frame(3800, ear: 2))
        #expect(restored.state == .sitting && restored.seconds(at: 76) == 6)
        restored.append(frame(6801))
        #expect(restored.state == nil && restored.preview == nil)
    }

    @Test func incompleteFramesCannotSupplyPreview() {
        for mode in 0...3 {
            var tracker = ChairMotionTracker()
            for i in 0...140 {
                tracker.append(frame(i, ear: mode == 0 ? 0 : (mode == 1 && i >= 75 ? 2 : 1),
                                     frozen: mode == 2, gap: mode == 3 && i == 80))
            }
            #expect(tracker.preview == nil)
        }
    }

    @Test func bundledOnlyAndInvalidWeights() throws {
        let bundled = try ChairModel.bundled()
        #expect(bundled.review != nil && bundled.version.contains("+review2-"))
        let separate = try ChairModel(contentsOf: ChairModel.bundledURL())
        #expect(separate.review == nil)
        #expect(throws: Error.self) { try CausalPosture(data: Data("PSTBOOT2".utf8)) }
        #expect(throws: Error.self) { try StrideMotion(data: Data("PSTSTEP1".utf8)) }
    }

    @Test func simpleAPIHandlesPreviewAndCorrection() throws {
        var tracker = try PostureTracker()
        for i in 0...135 {
            let v = frame(i)
            tracker.append(timestamp: v.time, received: v.received, userAcceleration: SIMD3(v.sample.acceleration),
                           rotationRate: SIMD3(v.sample.rotation), gravity: SIMD3(v.gravity), ear: .right)
        }
        #expect(tracker.preview == .tentativeSitting && tracker.activity == .unknown)
        let accepted = tracker.correct(.standing, at: 2.7)
        #expect(accepted)
        #expect(tracker.activity == .standing && tracker.preview == nil && tracker.seconds(at: 2.7) == 0)
    }
}
