// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation

/// 首窗步态复核。每次单独读取 60 帧，不接管当前姿势、计时或提醒。
struct StrideMotion: Sendable {
    enum Fault: Error { case invalidWeights }
    private struct Layer: Sendable {
        let weights: [Double]
        let bias: [Double]
        let kernel: Int
        let stride: Int

        // 输入按通道连续排列，权重顺序与训练时的 Conv1d 一致。
        func apply(_ a: [Double], length: Int, activate: Bool = true) -> [Double] {
            let width = (length - kernel) / stride + 1
            let channels = a.count / length
            var out = Array(repeating: 0.0, count: width * bias.count)
            for k in bias.indices {
                for j in 0..<width {
                    var total = bias[k]
                    var w = k * channels * kernel
                    for c in 0..<channels {
                        let start = c * length + j * stride
                        for u in 0..<kernel {
                            total += a[start + u] * weights[w]
                            w += 1
                        }
                    }
                    out[k * width + j] = activate ? total / (1 + exp(-total)) : total
                }
            }
            return out
        }
    }
    private let layers: [Layer]
    init(data: Data) throws {
        let header = Data("PSTSTEP1".utf8)
        guard data.starts(with: header) else { throw Fault.invalidWeights }
        let sizes = [(12, 24, 5, 1), (24, 26, 5, 2), (26, 30, 7, 1), (30, 32, 9, 1),
                     (72, 28, 1, 1), (28, 3, 1, 1)]
        let count = sizes.reduce(0) { $0 + ($1.0 * $1.2 + 1) * $1.1 }
        guard data.count == header.count + 4 * count else { throw Fault.invalidWeights }
        layers = try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = header.count
            func numbers(_ n: Int) throws -> [Double] {
                var values = [Double]()
                values.reserveCapacity(n)
                for _ in 0..<n {
                    let bits = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
                    let number = Double(Float(bitPattern: bits))
                    guard number.isFinite else { throw Fault.invalidWeights }
                    values.append(number)
                    offset += 4
                }
                return values
            }
            return try sizes.map { a, b, k, s in
                try Layer(weights: numbers(a * b * k), bias: numbers(b), kernel: k, stride: s)
            }
        }
    }

    func estimate(acceleration: [SIMD3<Double>], rotation: [SIMD3<Double>]) -> Double? {
        guard acceleration.count == 60, rotation.count == 60 else { return nil }
        var blocks = Array(repeating: 0.0, count: 8)
        var input = Array(repeating: 0.0, count: 12 * 59)
        for (branch, a) in [acceleration, rotation].enumerated() {
            let unit = branch == 0 ? 0.06 : 0.35
            let center = a.reduce(.zero, +) / 60.0
            let x = a.map { $0 - center }
            let d = zip(x.dropFirst(), x).map { $0 - $1 }
            func energy(_ values: ArraySlice<SIMD3<Double>>, _ floor: Double) -> Double {
                let total = values.reduce(0.0) { $0 + ($1 * $1).sum() }
                return sqrt(total / Double(values.count) + floor * floor)
            }
            let level = energy(x[...], 0.03 * unit)
            let delta = energy(d[...], 0.02 * unit)
            let pieces = stride(from: 0, to: 60, by: 12).map { energy(x[$0..<($0 + 12)], 0.03 * unit) }
            blocks[branch] = log(level / unit)
            blocks[branch + 2] = log(delta / level)
            blocks[branch + 4] = pieces.min()! / (pieces.max()! + 0.00001)
            blocks[branch + 6] = log(delta / unit)
            for t in 0..<59 {
                for c in 0..<3 {
                    let i = (3 * branch + c) * 59 + t
                    input[i] = x[t + 1][c] / (level + 0.05 * unit)
                    input[i + 6 * 59] = d[t][c] / (delta + 0.025 * unit)
                }
            }
        }
        guard input.allSatisfy(\.isFinite), blocks.allSatisfy(\.isFinite) else { return nil }
        for (k, n) in [59, 55, 26, 20].enumerated() {
            input = layers[k].apply(input, length: n)
        }
        var head = Array(repeating: 0.0, count: 64)
        for c in 0..<32 {
            let a = input[(c * 12)..<(c * 12 + 12)]
            head[c] = a.reduce(0, +) / 12
            head[c + 32] = a.max()!
        }
        let z = layers[4].apply(head + blocks, length: 1)
        let logits = layers[5].apply(z, length: 1, activate: false)
        let mass = logits.map { exp($0 - logits.max()!) }
        let value = mass[1] / mass.reduce(0, +)
        return value.isFinite ? value : nil
    }
    // 原判给出强烈反对时，专项高分不能抵消这种矛盾。两者都满足要求才补一条步态建议。
    static func additional(_ sample: StartupHint.Evidence, original: Double, auxiliary: Double) -> Bool {
        sample.strongStride && (0...1).contains(original) && (0...1).contains(auxiliary) && original > 0.25 && auxiliary > 0.75
    }
}
