// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import Testing
@testable import PodsSture

struct TransitionConfirmationTests {
    @Test func weightsAreIsolatedAndRejectBrokenShapes() throws {
        let model = try ChairModel.bundled()
        #expect(model.version.contains("+transition1-14bee4be"))
        let base = try ChairModel(contentsOf: ChairModel.bundledURL())
        #expect(base.networks.transition == nil)
        let weights = try #require(Bundle.module.url(forResource: "transition", withExtension: "psture"))
        let paired = try ChairModel(contentsOf: ChairModel.bundledURL(), transitionWeights: weights)
        #expect(paired.networks.transition != nil)
        #expect(paired.review == nil)
        var data = try Data(contentsOf: weights)
        #expect(throws: CocoaError.self) { try ChairTransitionNetwork(data: data.dropLast()) }
        data[0] ^= 1
        #expect(throws: CocoaError.self) { try ChairTransitionNetwork(data: data) }
    }

    @Test func streamingConvolutionsMatchReference() throws {
        // 与训练端在相同合成信号上的末帧输出比对，覆盖左补零、步幅、卷积膨胀和残差顺序。
        var network = try #require(ChairModel.bundled().networks.transition)
        var frames = [SIMD8<Float>]()
        var result = [Double]()
        for i in 0..<65 {
            var frame = SIMD8<Float>.zero
            for j in 0..<6 {
                let value = Float((i * (j + 1) + 7) % 31 - 15)
                frame[j] = value / (j < 3 ? 125 : 25)
            }
            for axis in 0..<3 {
                frame[6] += frame[axis] * frame[axis]
                frame[7] += frame[axis + 3] * frame[axis + 3]
            }
            frame[6] = sqrt(frame[6])
            frame[7] = sqrt(frame[7])
            frames.append(frame)
            if frames.count == 5 {
                result = network.predict(frames)
                frames.removeAll(keepingCapacity: true)
            }
        }
        let reference = [0.03507388, 0.00006485, 0.00005849, 0.00011343, 0.00009039, 0.00005150, 0.96454751,
                         0.00033462, 0.99940658, 0.00025871]
        #expect(result.count == reference.count)
        for (actual, expected) in zip(result, reference) {
            #expect(abs(actual - expected) < 0.00001)
        }
    }

    private func detect(_ action: ChairTransition, riding: Bool = false, tilted: Bool = false,
                        competing: Bool = false, interrupted: Bool = false, prior: Bool = true,
                        auxiliary: Bool = true, spike: Bool = false) -> [Int] {
        var detector = ChairActionDetector()
        let k = Int(action.rawValue)
        var events = [Int]()
        for tick in 0..<28 {
            let peak = (16...20).contains(tick)
            let seated = (tick < 16) == (action == .rise)
            let prob = (tick < 16 && !prior) ? 0.0 : (seated ? 0.96 : 0.04)
            func branch(_ count: Int) -> [Double] {
                var y = [Double](repeating: 0, count: count)
                y[k] = peak ? 0.30 : 0
                if count == 53 {
                    // 模拟动作结束时孤立的一帧直立分数，前后仍支持坐姿。
                    y[49] = spike && tick != 21 ? 0.02 : 1 - prob
                    y[48] = 1 - y[49]
                }
                return y
            }
            var extra = [Double](repeating: 0, count: 10)
            extra[k] = peak ? (competing ? 0.30 : 0.94) : 0
            extra[3] = competing && peak ? 0.70 : 0
            extra[7] = prob
            extra[8] = 1 - prob
            let scores = ChairScores(primary: branch(45), motion: branch(48), support: branch(53),
                                     transition: auxiliary ? extra : nil)
            let mark = detector.append(scores, walking: 0.05, valid: !interrupted || !peak,
                                       tick: tick, time: Double(tick) / 5,
                                       activity: action == .rise ? .sitting : .standing,
                                       energy: SIMD3(peak ? 0.15 : 0.05, 0.30, 0.01),
                                       riding: riding, tilted: tilted)
            if let mark {
                #expect(mark.action == action)
                #expect(mark.score > 0.9)
                #expect(mark.peak < Double(tick) / 5)
                events.append(tick)
            }
        }
        return events
    }

    @Test func weakPeaksNeedTheStartAndEndPosture() {
        for kind in [ChairTransition.sit, .rise] {
            #expect(detect(kind) == [21])
            #expect(detect(kind, riding: true).isEmpty)
            #expect(detect(kind, interrupted: true).isEmpty)
            #expect(detect(kind, auxiliary: false).isEmpty)
            #expect(detect(kind, competing: true).isEmpty)
        }
        #expect(detect(.rise, prior: false).isEmpty)
        #expect(detect(.rise, spike: true).isEmpty)
        #expect(detect(.sit, tilted: true).isEmpty)
    }

    @Test func sittingUpDoesNotConsumeTheNextRise() {
        func rises(auxiliary: Bool = true, walking: Double = 0.1, riding: Bool = false,
                   seat: Double = 0.7, rise: Double = 0.02, upright: Double = 0.05) -> [Int] {
            var detector = ChairActionDetector()
            var events = [Int]()
            for tick in 0..<32 {
                // 两个同向主峰，第一次坐直，第二次才真正离座。中间没有坐下事件重置方向。
                let first = tick < 16
                let peak = (6...10).contains(tick) || (18...22).contains(tick)
                func branch(_ width: Int) -> [Double] {
                    var x = [Double](repeating: 0, count: width)
                    x[2] = peak ? 0.75 : 0
                    x[5] = x[2]
                    if width == 53 {
                        x[48] = first ? seat : 0.05
                        x[49] = 1 - x[48]
                    }
                    return x
                }
                var review = [Double](repeating: 0, count: 10)
                review[2] = first ? rise : 0.90
                review[7] = first ? 1 - upright : 0.05
                review[8] = 1 - review[7]
                let scores = ChairScores(primary: branch(45), motion: branch(48), support: branch(53),
                                         transition: auxiliary ? review : nil)
                let mark = detector.append(scores, walking: walking, valid: true, tick: tick,
                                           time: Double(tick) / 5, activity: .sitting,
                                           energy: SIMD3(0.18, 0.6, 0.10), riding: riding)
                if mark?.action == .rise { events.append(tick) }
            }
            return events
        }
        #expect(rises() == [23])
        #expect(rises(auxiliary: false) == [11])
        #expect(rises(riding: true) == [11])
        #expect(rises(walking: 0.8) == [11])
        #expect(rises(seat: 0.05) == [11])
        #expect(rises(rise: 0.8) == [11])
        #expect(rises(seat: 0.95, upright: 0.6) == [11])
    }
}
