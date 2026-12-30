// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 正式前后台共用的六轴站坐入口。步行与站立共用健康统计时钟，模型内部保留独立状态。
public nonisolated struct ChairMotionTracker {
    public static let maximumFrameGap: TimeInterval = 0.15
    // 信号窗口在短断样时就要切断，站坐计时只看间隔，不按耳机身份分段。
    public static let resumeLimit: TimeInterval = 60
    private let loadModel: () -> ChairModel?
    private var inference: ChairInference?
    private var resampler = ChairSignalProcessor()
    private var lastFrame: Double?
    private var origin: Double?
    private var ear: UInt8 = 0
    public private(set) var interrupted = false
    private var start: Double?
    private var manual = false
    private var remaining: Int?
    public private(set) var activity = ChairActivity.unknown
    public private(set) var evidence: String?
    public private(set) var version = "unavailable"
    public private(set) var decision: ChairDecisionTrace?
    public private(set) var gap = false
    public var state: ChairPosture? { activity.posture }
    private var inferredSeat: Bool { !manual && (evidence == "motionSeated" || evidence == "motionRide") }

    public var handoff: ChairHandoff? {
        guard interrupted, let lastFrame, state != nil || origin != nil else { return nil }
        return ChairHandoff(sensor: lastFrame, start: start ?? lastFrame, activity: activity.rawValue,
                            ear: ear, manual: manual, evidence: evidence, remaining: remaining, origin: origin)
    }

    /// 直到收到有效帧才加载包内模型。加载失败时保留手动纠正能力。
    public init() { self.init(loadModel: { try? ChairModel.bundled() }) }

    private init(loadModel: @escaping () -> ChairModel?) { self.loadModel = loadModel }

    /// 指定回放权重，传 nil 时只记录手动姿态。断档重置不改变此选择。
    public init(model: ChairModel?) { self.init(loadModel: { model }) }

    /// 离线回放从接管点开始。下一帧判断能否续计，等待播放的时间不会入账。
    public mutating func restore(_ value: ChairHandoff) throws {
        guard lastFrame == nil, ChairFrameCodec.validTime(value.sensor), ChairFrameCodec.validTime(value.start),
              value.start <= value.sensor, value.ear <= 2, let known = ChairActivity(rawValue: value.activity),
              known != .unknown || (!value.manual && value.origin != nil) else { throw CocoaError(.fileReadCorruptFile) }
        if let first = value.origin {
            guard ChairFrameCodec.validTime(first), first <= value.sensor else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let ticks = value.remaining {
            guard (1...ChairStateMachine.longWalkHold).contains(ticks), known.posture == .standing, !value.manual else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        lastFrame = value.sensor
        start = known == .unknown ? nil : value.start
        origin = value.origin
        activity = known
        ear = value.ear
        manual = value.manual
        remaining = value.remaining
        evidence = value.evidence
        interrupted = true
    }

    public mutating func interrupt() {
        // 短暂丢帧、换耳机和前后台交接只清除运动窗口，不能重新放宽初次站立的条件。
        if let first = inference?.begin, let lastFrame { origin = min(first, lastFrame) }
        inference = nil
        resampler = ChairSignalProcessor()
        interrupted = true
        decision = nil
    }

    // 从最后一帧开始算，反复断连通知不会延长窗口。恰好 60 秒仍允许续计。
    private func expired(at time: Double) -> Bool {
        lastFrame.map { time > $0 + Self.resumeLimit } ?? false
    }

    private mutating func expireIfNeeded(at time: Double) {
        guard expired(at: time) else { return }
        self = Self(loadModel: loadModel)
        interrupted = true
    }

    @discardableResult
    public mutating func correct(_ value: ChairPosture, at requested: Double) -> Bool {
        // 同一帧的十进制时间与按采样间隔累加的时间可能只差一个浮点间距。
        // 这种情况按最新帧处理，不让计时倒退，也不接受真正过期的手动操作。
        guard ChairFrameCodec.validTime(requested), lastFrame.map({ requested.nextUp >= $0 }) ?? true else { return false }
        expireIfNeeded(at: requested)
        let time = max(lastFrame ?? requested, requested)
        // 确认推断的站姿或坐姿时保留已计时长，不额外制造一次站坐切换。
        let confirming = state == value
        guard !confirming || remaining != nil || inferredSeat else { return false }
        interrupt()
        if confirming, let start, let lastFrame { self.start = start + (time - lastFrame) }
        else { start = time }
        interrupted = false
        manual = true
        remaining = nil
        activity = ChairActivity(posture: value)
        evidence = "manual"
        lastFrame = time
        return true
    }

    /// 返回本帧实际完成的一次推断，供离线逐点计分。实时状态和时钟只在收到有效结果后更新。
    @discardableResult
    public mutating func append(_ frame: ChairMotionFrame) -> ChairPrediction? {
        decision = nil
        gap = false
        let time = frame.time
        guard frame.valid, lastFrame.map({ time > $0 }) ?? true else { return nil }
        expireIfNeeded(at: time)
        // 一分钟内可以续计站坐，同耳且间隔不超过一秒才延续步态。
        let continuousWalk = activity == .walking && (lastFrame.map { time - $0 <= 1 } ?? false) &&
            (ear == 0 || frame.ear == 0 || frame.ear == ear)
        if frame.recordedGap || lastFrame.map({ time - $0 > Self.maximumFrameGap }) == true { interrupt() }
        // 左右耳切换会改变运动基准，不能把两副坐标拼成一次动作。
        if frame.ear != 0 {
            if ear != 0, frame.ear != ear { interrupt() }
            ear = frame.ear
        }
        if interrupted, let lastFrame, let start {
            self.start = start + max(0, time - lastFrame)
        }
        gap = interrupted
        interrupted = false
        lastFrame = time
        if inference == nil {
            guard let model = loadModel() else {
                if !manual { evidence = "modelUnavailable" }
                return nil
            }
            version = model.version
            inference = ChairInference(model: model, initial: continuousWalk ? .walking : ChairActivity(posture: state),
                                       remaining: remaining, begin: origin, inferredSeat: inferredSeat,
                                       riding: evidence == "motionRide")
        }
        var output: ChairPrediction?
        let manualStanding = manual && state == .standing
        resampler.append(frame) { sample, sensor in
            if let next = inference?.append(sample, time: sensor, manualStanding: manualStanding) { output = next }
        }
        guard let output, output.valid else { return output }
        let next = output.activity
        remaining = output.remaining
        guard next != activity || output.mark != nil else { return output }
        let reason: String
        if let mark = output.mark {
            reason = mark.action == .sit ? "motionSit" : "motionRise"
        } else {
            switch next {
            case .unknown: return output
            case .sitting:
                if activity == .walking { reason = "motionReturn" }
                else { reason = output.rideSeat ? "motionRide" : "motionSeated" }
            case .walking: reason = "motionWalk"
            case .standing: reason = activity == .walking ? "motionStop" : "motionUpright"
            }
        }
        if next.posture != state {
            manual = false
            start = time
            evidence = reason
        } else if inferredSeat, output.mark != nil {
            // 同类动作只确认之前的推断，交接后也按已确认坐姿复核起步。
            evidence = reason
        }
        activity = next
        decision = ChairDecisionTrace(sensor: time, activity: next.rawValue, evidence: reason,
                                      transition: output.mark?.action.rawValue, peak: output.mark?.peak,
                                      score: output.mark?.score)
        return output
    }

    public func seconds(at time: Double) -> Int {
        guard let start, !interrupted || !expired(at: time) else { return 0 }
        let end = interrupted ? (lastFrame ?? time) : time
        return max(0, Int(exactly: (end - start).rounded(.towardZero)) ?? 0)
    }
}
