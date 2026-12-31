// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 每路耳机输入使用独立实例，在同一串行上下文中按传感器时间传入样本。
public struct PostureTracker {
    public enum Activity: String, Sendable {
        case unknown, sitting, standing, walking
    }

    public enum Ear: UInt8, Sendable {
        case unspecified = 0, left = 1, right = 2
    }

    public enum Posture: Sendable {
        case sitting, standing
    }

    private var tracker: ChairMotionTracker

    /// 内置权重随 Swift 包分发。读取及校验失败时抛出错误，避免静默关闭识别。
    public init() throws {
        tracker = ChairMotionTracker(model: try ChairModel.bundled())
    }

    /// 可把完整许可文本放在应用的「关于」或「开源声明」里。
    public static func licenseText() throws -> String {
        try String(contentsOf: resource("LICENSE", extension: "txt"), encoding: .utf8)
    }

    /// 模型的训练数据来源和处理说明，供宿主展示。
    public static func modelSources() throws -> String {
        try String(contentsOf: resource("SOURCES", extension: "md"), encoding: .utf8)
    }

    private static func resource(_ name: String, extension suffix: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: suffix) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    /// 使用本地的兼容权重，适用于模型回放与评测。
    public init(weightsURL: URL) throws {
        tracker = ChairMotionTracker(model: try ChairModel(contentsOf: weightsURL))
    }

    public var activity: Activity {
        switch tracker.activity {
        case .unknown: .unknown
        case .sitting: .sitting
        case .standing: .standing
        case .walking: .walking
        }
    }

    /// 暂定值仅用于展示，不进入 activity、连续时长和提醒。
    public var preview: ChairPreview? { tracker.preview }

    /// 时间为单调递增的秒数。去重力加速度使用 g，角速度使用 rad/s。
    @discardableResult
    public mutating func append(timestamp: Double, userAcceleration: SIMD3<Double>,
                                rotationRate: SIMD3<Double>, ear: Ear = .unspecified) -> Activity {
        append(timestamp: timestamp, received: timestamp, userAcceleration: userAcceleration,
               rotationRate: rotationRate, gravity: .zero, ear: ear)
    }

    /// 传入耳机重力方向及回调时钟可启用约 50 Hz 的首窗与连续复核。
    @discardableResult
    public mutating func append(timestamp: Double, received: Double, userAcceleration: SIMD3<Double>,
                                rotationRate: SIMD3<Double>, gravity: SIMD3<Double>, ear: Ear) -> Activity {
        let sample = ChairSample(acceleration: SIMD3<Float>(userAcceleration),
                                 rotation: SIMD3<Float>(rotationRate))
        let point = ChairMotionFrame(time: timestamp, received: received, sample: sample,
                                     gravity: SIMD3<Float>(gravity), quaternion: .zero, vertical: 0, degrees: .zero,
                                     ear: ear.rawValue)
        tracker.append(point)
        return activity
    }

    @discardableResult
    public mutating func correct(_ posture: Posture, at timestamp: Double) -> Bool {
        tracker.correct(posture == .sitting ? .sitting : .standing, at: timestamp)
    }

    public mutating func interrupt() { tracker.interrupt() }

    /// 站立和行走共享同一段连续站立时间。
    public func seconds(at timestamp: Double) -> Int { tracker.seconds(at: timestamp) }
}
