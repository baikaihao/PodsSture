// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import simd

/// Core Motion 与离线模型均使用去重力的用户加速度（g）和角速度（rad/s）。
public nonisolated struct ChairSample: Sendable, Equatable {
    public var acceleration: SIMD3<Float>
    public var rotation: SIMD3<Float>
    public static let zero = ChairSample(acceleration: .zero, rotation: .zero)

    public init(acceleration: SIMD3<Float>, rotation: SIMD3<Float>) {
        self.acceleration = acceleration
        self.rotation = rotation
    }

    public var isValid: Bool {
        // 非有限值或明显损坏的读数不能进入卷积缓存，避免后续整段被污染。
        simd_abs(acceleration).max() <= 100 && simd_abs(rotation).max() <= 1_000 &&
            acceleration[0].isFinite && acceleration[1].isFinite && acceleration[2].isFinite &&
            rotation[0].isFinite && rotation[1].isFinite && rotation[2].isFinite
    }
}

/// 采集瞬间同时保留模型输入和诊断字段。三轴角速度在模型内用弧度，旧报告对照列仍用度。
public nonisolated struct ChairMotionFrame: Sendable {
    public let time: Double
    public let received: Double
    public let sample: ChairSample
    public let gravity: SIMD3<Float>
    public let quaternion: SIMD4<Float>
    public let vertical: Double
    public let degrees: SIMD3<Double>
    public let ear: UInt8
    // 离线读取时保留采集侧的断段标记，避免孤立批次仅凭时间间隔把断段连起来。
    public var recordedGap = false

    public init(time: Double, received: Double, sample: ChairSample, gravity: SIMD3<Float>,
                quaternion: SIMD4<Float>, vertical: Double, degrees: SIMD3<Double>,
                ear: UInt8, recordedGap: Bool = false) {
        self.time = time
        self.received = received
        self.sample = sample
        self.gravity = gravity
        self.quaternion = quaternion
        self.vertical = vertical
        self.degrees = degrees
        self.ear = ear
        self.recordedGap = recordedGap
    }

    public var valid: Bool {
        ChairFrameCodec.validTime(time) && received.isFinite && sample.isValid && ear <= 2
    }
}

/// 正式记录接管同一副耳机时，检测器已切断卷积历史。只需保存可跨过这条边界的状态。
public nonisolated struct ChairHandoff: Codable, Sendable, Equatable {
    public let sensor: Double
    public let start: Double
    public let activity: UInt8
    public let ear: UInt8
    public let manual: Bool
    public let evidence: String?
    public var remaining: Int?
    public var origin: Double?

    public init(sensor: Double, start: Double, activity: UInt8, ear: UInt8, manual: Bool,
                evidence: String?, remaining: Int? = nil, origin: Double? = nil) {
        self.sensor = sensor
        self.start = start
        self.activity = activity
        self.ear = ear
        self.manual = manual
        self.evidence = evidence
        self.remaining = remaining
        self.origin = origin
    }
}

/// 按状态改变和动作确认记录。peak 是证据峰而非人体动作起点，不能自动用于历史回填。
public nonisolated struct ChairDecisionTrace: Codable, Sendable {
    public let sensor: Double
    public let activity: UInt8
    public let evidence: String
    public let transition: UInt8?
    public let peak: Double?
    public let score: Double?

    public init(sensor: Double, activity: UInt8, evidence: String, transition: UInt8?,
                peak: Double?, score: Double?) {
        self.sensor = sensor
        self.activity = activity
        self.evidence = evidence
        self.transition = transition
        self.peak = peak
        self.score = score
    }
}

/// 运动帧沿用原有 Debug JSONL 的 102 字节布局。监测报告在帧前加类型，边界仅存类型与时间。
public nonisolated enum ChairFrameCodec {
    public static let size = 102
    public enum Code: UInt8, Sendable { case frame = 0, reset = 1, sitting = 2, standing = 3, sampleGap = 4 }

    // 系统开机时钟为非负秒。拒绝数量级大到无法再表示采样间隔的损坏时间戳。
    public static func validTime(_ value: Double) -> Bool { (0...1e12).contains(value) }

    public static func append(_ frame: ChairMotionFrame, gap: Bool, to frames: inout Data) {
        let a = frame.sample.acceleration
        let g = frame.gravity
        let w = frame.sample.rotation
        let q = frame.quaternion
        let r = frame.degrees
        let numbers = (frame.time.bitPattern.littleEndian, frame.received.bitPattern.littleEndian,
                       frame.vertical.bitPattern.littleEndian, r.x.bitPattern.littleEndian,
                       r.y.bitPattern.littleEndian, r.z.bitPattern.littleEndian)
        withUnsafeBytes(of: numbers) { frames.append(contentsOf: $0) }
        let axes = (a.x, a.y, a.z, g.x, g.y, g.z, w.x, w.y, w.z, q.x, q.y, q.z, q.w)
        // 逐个写 Float 的位型，避免直接拷贝 SIMD3 时混入对齐字节。
        let finite = withUnsafeBytes(of: axes) { raw in
            var valid = true
            for value in raw.bindMemory(to: Float.self) {
                valid = valid && value.isFinite
                withUnsafeBytes(of: value.bitPattern.littleEndian) { frames.append(contentsOf: $0) }
            }
            return valid
        }
        frames.append(frame.ear)
        let projectionValid = frame.vertical.isFinite && frame.degrees.x.isFinite &&
            frame.degrees.y.isFinite && frame.degrees.z.isFinite
        frames.append((gap || frame.recordedGap ? 1 : 0) | (finite && projectionValid ? 0 : 2))
    }

    public static func boundary(_ code: Code, time: Double, to data: inout Data) {
        precondition(code != .frame)
        data.append(code.rawValue)
        withUnsafeBytes(of: time.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    /// 遇到未知类型、截断块或非法输入立刻报错，不尝试在运动数据中搜索下一个边界。
    public static func read(_ data: Data, consume: (Code, Double, ChairMotionFrame?) throws -> Void) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            func number(_ at: Int) -> Double {
                let bits = bytes.loadUnaligned(fromByteOffset: offset + at * 8, as: UInt64.self)
                return Double(bitPattern: UInt64(littleEndian: bits))
            }
            func axis(_ at: Int) -> Float {
                let bits = bytes.loadUnaligned(fromByteOffset: offset + 48 + at * 4, as: UInt32.self)
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
            while offset < bytes.count {
                guard let code = Code(rawValue: bytes[offset]) else { throw CocoaError(.fileReadCorruptFile) }
                offset += 1
                let length = code == .frame ? size : 8
                guard offset + length <= bytes.count, validTime(number(0)) else { throw CocoaError(.fileReadCorruptFile) }
                let time = number(0)
                var input: ChairMotionFrame?
                if code == .frame {
                    let sample = ChairSample(acceleration: SIMD3(axis(0), axis(1), axis(2)),
                                             rotation: SIMD3(axis(6), axis(7), axis(8)))
                    let frame = ChairMotionFrame(time: time, received: number(1), sample: sample,
                                                 gravity: SIMD3(axis(3), axis(4), axis(5)),
                                                 quaternion: SIMD4(axis(9), axis(10), axis(11), axis(12)),
                                                 vertical: number(2), degrees: SIMD3(number(3), number(4), number(5)),
                                                 ear: bytes[offset + 100], recordedGap: bytes[offset + 101] & 1 != 0)
                    guard frame.valid, bytes[offset + 101] < 4 else { throw CocoaError(.fileReadCorruptFile) }
                    input = frame
                }
                try consume(code, time, input)
                offset += length
            }
        }
    }
}
