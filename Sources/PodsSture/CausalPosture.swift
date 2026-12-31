// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 连续姿势复核的单向网络。接收 HeadFeatures 的本窗特征，推断过程中没有动作名、被试、文件名或绝对时间。
/// 权重可共享。每条独立的信号流应各自持有 Memory，避免重连、切换任务时混用。
struct CausalPosture: Sendable {
    enum LoadFailure: Error { case format, invalidData }
    struct Memory: Sendable {
        fileprivate var h = Array(repeating: 0.0, count: 56)
        fileprivate var last: Double?
        mutating func reset() { self = Self() }
    }
    struct Scores: Sendable {
        let upright: Double
        let nonSeat: Double
        let walking: Double
        let descending: Double
        let rising: Double
        let sitAction: Double
        var local: Double? = nil
        var still = false
        var likelihood: Double { (upright + nonSeat) * 0.5 }
    }
    private struct Linear: Sendable {
        let w: [Double]
        let b: [Double]
        func callAsFunction(_ x: [Double]) -> [Double] {
            precondition(x.count * b.count == w.count)
            var out = b
            for row in b.indices {
                var v = b[row]
                let k = row * x.count
                for i in x.indices { v += x[i] * w[k + i] }
                out[row] = v
            }
            return out
        }
    }
    private struct Norm: Sendable {
        let w: [Double]
        let b: [Double]
        func callAsFunction(_ x: [Double]) -> [Double] {
            let mu = x.reduce(0,+) / Double(x.count)
            let v = x.reduce(0) { $0 + ($1 - mu) * ($1 - mu) } / Double(x.count)
            let damp = 1 / sqrt(v + 1e-5)
            return x.indices.map { i in
                let y = w[i] * (x[i] - mu) * damp + b[i]
                return y / (1 + exp(-y))
            }
        }
    }
    private let signed: [Bool]
    private let mean: [Double]
    private let scale: [Double]
    private let first: Linear
    private let firstNorm: Norm
    private let second: Linear
    private let secondNorm: Norm
    private let input: Linear
    private let recurrent: Linear
    private let combine: Linear
    private let read: Linear
    private let local: Linear
    init(data: Data) throws {
        let review = data.prefix(8) == Data("PSTBOOT2".utf8)
        guard review, data.count < 1_000_000, data.count % 4 == 0 else {
            throw LoadFailure.format
        }
        let values = data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            stride(from: 8, to: data.count, by: 4).map {
                Double(Float(bitPattern: UInt32(littleEndian: p.loadUnaligned(fromByteOffset: $0, as: UInt32.self))))
            }
        }
        guard values.allSatisfy(\.isFinite) else { throw LoadFailure.invalidData }
        var offset = 0
        func take(_ count: Int) throws -> [Double] {
            guard offset + count <= values.count else { throw LoadFailure.format }
            defer { offset += count }
            return Array(values[offset..<(offset + count)])
        }
        func linear(_ m: Int, _ n: Int) throws -> Linear { try Linear(w: take(m*n), b: take(n)) }
        func norm(_ n: Int) throws -> Norm { try Norm(w: take(n), b: take(n)) }
        let sign = try take(HeadFeatures.count)
        guard sign.allSatisfy({ $0 == 0 || $0 == 1 }) else { throw LoadFailure.invalidData }
        signed = sign.map { $0 == 1 }
        mean = try take(HeadFeatures.count)
        scale = try take(HeadFeatures.count)
        guard scale.allSatisfy({ $0 > 0 }) else { throw LoadFailure.invalidData }
        first = try linear(HeadFeatures.count,92)
        firstNorm = try norm(92)
        second = try linear(92,56)
        secondNorm = try norm(56)
        input = try linear(56,168)
        recurrent = try linear(56,168)
        combine = try linear(112,56)
        read = try linear(56,41)
        local = try linear(56,1)
        guard offset == values.count else { throw LoadFailure.format }
    }
    private func logistic(_ v: Double) -> Double { 1 / (1 + exp(-v)) }
    private func posterior(_ out: [Double], index: Int, span: Range<Int>) -> Double {
        let top = out[span].max()!
        let weight = out[span].reduce(0) { $0 + exp($1 - top) }
        return exp(out[index] - top) / weight
    }
    /// 新窗口严格晚于上一窗口。迟到、重复与无效输入不能改变记忆。超过 60 秒，或调用方收到长断流标记时重置。
    func observe(_ features: [Float], at t: Double, reset: Bool,
                 memory: inout Memory) -> Scores? {
        guard features.count == HeadFeatures.count, t.isFinite,
              features.allSatisfy(\.isFinite) else { return nil }
        if reset { memory.reset() }
        if let previous = memory.last {
            guard t > previous else { return nil }
            if t - previous > 60 { memory.reset() }
        }
        let values = features.indices.map { i in
            let u = Double(features[i])
            let q = signed[i] ? asinh(4 * u) : log(max(0, u) + 1e-7)
            return min(5.0,max(-5.0,(q - mean[i]) / scale[i]))
        }
        let embedding = secondNorm(second(firstNorm(first(values))))
        let v = input(embedding), u = recurrent(memory.h)
        // 与训练模型一致，GRU 顺序为复位、更新和候选，复位门也作用于候选状态的循环偏置。
        for j in 0..<56 {
            let r = logistic(v[j] + u[j]), z = logistic(v[j+56] + u[j+56])
            let n = tanh(v[j+112] + r * u[j+112])
            memory.h[j] = (1 - z) * n + z * memory.h[j]
        }
        let mixed = combine(embedding + memory.h)
        let out = read(mixed.map { $0 * logistic($0) })
        memory.last = t
        return Scores(upright: logistic(out[0]),
                      nonSeat: 1 - posterior(out,index: 1,span: 1..<4),
                      walking: posterior(out,index: 3,span: 1..<4),
                      descending: posterior(out,index: 5,span: 4..<7),
                      rising: posterior(out,index: 6,span: 4..<7),
                      sitAction: posterior(out,index: 7,span: 7..<41),
                      local: logistic(local(embedding)[0]),
                      still: HeadFeatures.isLowMotion(features))
    }
}
