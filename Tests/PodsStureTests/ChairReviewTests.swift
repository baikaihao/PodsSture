// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import Testing
@testable import PodsSture

struct ChairReviewTests {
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
