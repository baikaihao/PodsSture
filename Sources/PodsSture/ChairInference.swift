// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 每次推断的输出。连续冻结等无效输入不会改变跟踪器公布的姿态。
public nonisolated struct ChairPrediction: Sendable {
    public let activity: ChairActivity
    let mark: ChairActionDetector.Mark?
    public let valid: Bool
    let remaining: Int?
    let rideSeat: Bool
    // 真正从坐姿出发时已通过专用起步检测，复核不能再用起步前的坐姿否定这一步。
    let confirmedStart: Bool
    let sustainedStride: Bool
}

/// 只读按传感器时钟排列的 25 Hz 六轴流。与离线回放共用相同的逐帧入口。
nonisolated struct ChairInference: Sendable {
    private let model: ChairModel
    private var networks: ChairNetworks
    private var features = ChairMotionFeatures()
    private var gait = ChairGaitDetector()
    private var stride = ChairStrideEvidence()
    private var ride = ChairRideDetector()
    private var actions = ChairActionDetector()
    private var state: ChairStateMachine
    private var block = [SIMD8<Float>]()
    private var last: ChairSample?
    private var repeats = 0
    private var tick = 0
    private(set) var begin: Double?
    private var previousTick: Double?

    init(model: ChairModel, initial: ChairActivity = .unknown, remaining: Int? = nil,
         begin: Double? = nil, inferredSeat: Bool = false, riding: Bool = false) {
        self.model = model
        self.begin = begin
        networks = model.networks
        state = ChairStateMachine(initial: initial, remaining: remaining, inferredSeat: inferredSeat, riding: riding)
        block.reserveCapacity(5)
    }

    mutating func append(_ sample: ChairSample, time: Double, manualStanding: Bool = false) -> ChairPrediction? {
        guard time.isFinite, sample.isValid else { return nil }
        // 训练语料中会出现连续重复的六轴帧。第四次起屏蔽输入，超过十次时切断整条卷积历史。
        if sample == last {
            repeats = min(11, repeats + 1)
            if repeats > 10 { return nil }
        } else {
            if repeats > 10 {
                let carry = state.activity == .walking && time + 0.16 - (previousTick ?? time) <= 1.000001
                // 冻结后丢弃旧动作窗口，保留姿态和复核进度。真正的断样由外层按帧时间处理。
                let posture = ChairActivity(posture: state.activity.posture)
                self = ChairInference(model: model, initial: carry ? .walking : posture,
                                      remaining: state.remaining(after: tick), begin: begin,
                                      inferredSeat: state.inferredSeat, riding: state.riding)
            }
            repeats = 0
        }
        last = sample
        let valid = repeats < 4
        block.append(features.append(valid ? sample : .zero))
        guard block.count == 5 else { return nil }
        defer {
            block.removeAll(keepingCapacity: true)
            previousTick = time
            tick += 1
        }
        if begin == nil { begin = time }
        let action = features.action()
        let primary = model.actionTree.probabilities(action)
        let steps = features.gait()
        let walking = model.gaitTree.probabilities(steps)[0]
        let energy = SIMD3(Double(steps[0]), Double(steps[1]), Double(steps[2]))
        let scores = networks.predict(block, tree: primary)
        let rhythm = features.rhythm()
        let recovery = gait.recovery(rhythm, energy: energy)
        let riding = state.activity == .sitting && state.riding
        let rotationChange = Double(steps[3])
        // 恢复分数也可能被连续车震抬高。复核只用原始步态树分数，避免用同一节律重复佐证。
        let waveform = gait.allowsStart(energy: energy, rotationChange: rotationChange,
                                        rhythm: Double(rhythm.x), walking: walking,
                                        seated: state.activity == .sitting, valid: valid, riding: riding,
                                        rotationSpan: riding ? features.rotationSpan(action) : 0)
        let allowsStart = waveform && scores.movement >= gait.minimumMovement
        let mark = actions.append(scores, walking: walking, valid: valid, tick: tick, time: time,
                                  activity: state.activity, energy: energy,
                                  turning: features.hasDominantSideRotation(action), riding: riding,
                                  tilted: features.hasSustainedTilt(action))
        // 明确起坐后重新观察，手动站立不能被被动颠簸推翻。
        if mark != nil { ride = ChairRideDetector() }
        let rideDetected = !manualStanding && mark == nil &&
            ride.append(energy: energy, rotationChange: rotationChange, rhythm: Double(rhythm.x),
                        walking: walking, valid: valid)
        let shortStep = gait.allowsShortStep && !state.riding && !rideDetected
            ? features.shortStep(gait: steps, action: action) : nil
        let confirmedStart = state.activity == .sitting && (riding || !state.inferredSeat ||
            shortStep?.varyingRotation == true)
        state.append(scores, energy: energy, walking: max(walking, recovery), allowsStart: allowsStart,
                     mark: mark, tick: tick, initial: time - (begin ?? time) < 36, valid: valid,
                     rideDetected: rideDetected, shortStep: shortStep,
                     needsMovementCheck: gait.needsMovementCheck)
        // 只取步态树的原始分，不能让停步恢复分和节律互相佐证。
        let sustained = stride.append(walking: state.activity == .walking && valid && !state.riding && waveform,
                                      gait: walking, movement: scores.movement, rhythm: Double(rhythm.x))
        return ChairPrediction(activity: state.activity, mark: mark, valid: valid, remaining: state.remaining(after: tick),
                               rideSeat: state.activity == .sitting && state.riding,
                               confirmedStart: confirmedStart && state.activity == .walking, sustainedStride: sustained)
    }
}

/// 基础模型每秒推断五次。只有连续的强步态才能重新检查被坐姿复核拦下的那次起步。
nonisolated struct ChairStrideEvidence: Sendable {
    private static let requiredTicks = 5
    private var count = 0

    mutating func append(walking: Bool, gait: Double, movement: Double, rhythm: Double) -> Bool {
        guard walking, gait > 0.90, movement > 0.75, rhythm > 0.55 else {
            count = 0
            return false
        }
        count = min(Self.requiredTicks, count + 1)
        return count == Self.requiredTicks
    }
}
