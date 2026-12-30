// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import PodsSture
import Testing

/// 通过公开接口验证宿主应用无需访问包内部实现或提供权重。
struct RecordingTests {
    @Test func recordingAndSimpleTrackerAgreeAcrossEarChanges() throws {
        var simple = try PostureTracker()
        var detailed = ChairMotionTracker()
        let model = try ChairModel.bundled()
        let first = simple.correct(.sitting, at: 0)
        let second = detailed.correct(.sitting, at: 0)
        #expect(first && second)
        for n in 1...180 {
            let t = Double(n) / 25
            let a = SIMD3(0.01, sin(t * 10) * 0.1, cos(t * 10) * 0.2)
            let r = SIMD3(sin(t), 0.3, 0.05)
            let ear: PostureTracker.Ear = n < 90 ? .left : .right
            let frame = ChairMotionFrame(time: t, received: t + 0.02,
                                         sample: ChairSample(acceleration: SIMD3(a), rotation: SIMD3(r)),
                                         gravity: .zero, quaternion: .zero, vertical: a.z, degrees: .zero,
                                         ear: ear.rawValue)
            detailed.append(frame)
            let value = simple.append(timestamp: t, userAcceleration: a, rotationRate: r, ear: ear)
            #expect(value.rawValue == String(describing: detailed.activity))
            #expect(simple.seconds(at: t) == detailed.seconds(at: t))
            #expect(detailed.version == model.version)
        }
    }

    @Test func restoresLegacyHandoffWithoutNewFields() throws {
        let raw = Data(#"{"sensor":10,"start":2,"activity":1,"ear":1,"manual":true,"evidence":"manual"}"#.utf8)
        let handoff = try JSONDecoder().decode(ChairHandoff.self, from: raw)
        var tracker = ChairMotionTracker()
        try tracker.restore(handoff)
        #expect(tracker.handoff == handoff)
        #expect(tracker.seconds(at: 70) == 8)
        #expect(tracker.seconds(at: 70.01) == 0)
        #expect(try PostureTracker.licenseText().contains("https://github.com/baikaihao/PodsSture"))
        #expect(try PostureTracker.modelSources().contains("ChairModel.bin"))
    }
}
