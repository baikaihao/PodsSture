// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import CryptoKit
import Foundation

/// 可使用包内权重或指定本地文件。权重只读，复制模型时仅在首次写入各自的时序缓存时分配。
public nonisolated struct ChairModel: Sendable {
    // 预热、实时检测和回放共用一次校验；每个跟踪器独立保存运动历史。
    private static let cached = Result {
        var model = try ChairModel(contentsOf: bundledURL())
        let data = try ReviewModels.load("transition", digest: "14bee4be741d1f0b5cc4ed9b310300d09443eb98c011a8deb93ff35ccf5453c7")
        try model.attachTransition(data)
        model.review = try ReviewModels.bundled()
        model.version += "+review2-cad41e53+step1-9bdfd453"
        return model
    }

    // 自定义旧模型仍可独立评测，不能混入其他训练折的复核权重。
    private(set) var review: ReviewModels?
    struct ReviewModels: Sendable {
        let network: CausalPosture
        let stride: StrideMotion

        static func load(_ name: String, digest: String) throws -> Data {
            guard let url = Bundle.module.url(forResource: name, withExtension: "psture") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }

        static func bundled() throws -> Self {
            let network = try load("review", digest: "cad41e53bd67ee36e074eea9a48f3eb5294ca44ff8d24beaac8b322468ad176a")
            let stride = try load("stride", digest: "9bdfd453939afc0e66c987a48825cb5a73ecaee034ed7e096c97544abc5088d3")
            return try Self(network: CausalPosture(data: network), stride: StrideMotion(data: stride))
        }
    }

    static func bundledURL() throws -> URL {
        guard let url = Bundle.module.url(forResource: "ChairModel", withExtension: "bin") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    public static func bundled() throws -> ChairModel { try cached.get() }

    public static func prepare() {
        Task.detached(priority: .utility) { _ = cached }
    }

    public private(set) var version: String
    let actionTree: ChairForest
    let gaitTree: ChairForest
    var networks: ChairNetworks

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// 单独验证时显式传入对应的起坐复核权重，避免把包内的全量训练结果混入留出组。
    public init(contentsOf url: URL, transitionWeights: URL) throws {
        try self.init(contentsOf: url)
        try attachTransition(Data(contentsOf: transitionWeights, options: .mappedIfSafe))
    }

    private mutating func attachTransition(_ data: Data) throws {
        networks.transition = try ChairTransitionNetwork(data: data)
        version += "+transition1-" + SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    init(data: Data) throws {
        // 先校验格式与完整性，再读取固定网络形状。损坏或版本不符时保留手动纠正。
        guard (44...4_000_000).contains(data.count), data.prefix(8).elementsEqual("CHAIR6AX".utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let body = data.dropLast(32)
        let digest = SHA256.hash(data: body)
        guard data.suffix(32).elementsEqual(digest) else { throw CocoaError(.fileReadCorruptFile) }
        version = "airpods-6x25-v1-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        var input = ChairModelReader(data: body, offset: 8)
        guard try input.integer(UInt32.self) == 1 else { throw CocoaError(.fileReadCorruptFile) }
        networks = try ChairNetworks(from: &input)
        actionTree = try ChairForest(from: &input, features: 320, rounds: 115, outputs: 3)
        gaitTree = try ChairForest(from: &input, features: 108, rounds: 95, outputs: 1)
        guard input.offset == body.count else { throw CocoaError(.fileReadCorruptFile) }
    }
}

nonisolated struct ChairModelReader {
    let data: Data
    var offset: Int

    mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        defer { offset += size }
        return data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    mutating func double() throws -> Double {
        let value = Double(bitPattern: try integer(UInt64.self))
        guard value.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    mutating func floats(_ count: Int) throws -> [Float] {
        let size = count * MemoryLayout<Float>.size
        guard offset + size <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        // 卷积参数前有 3 个 UInt16，首地址不一定对齐。
        var result = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { bytes in
            result.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + size)])) }
        }
        offset += size
        guard result.allSatisfy(\.isFinite) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}

/// 叶子值已含学习率。保留训练器的 Double 阈值，避免边界处舍入到另一棵子树。
nonisolated struct ChairForest: Sendable {
    private struct Node: Sendable {
        let value: Double
        let feature: UInt16
        let left: UInt8
        let right: UInt8
    }

    private let bias: [Double]
    private let roots: [Int]
    private let nodes: [Node]

    init(from input: inout ChairModelReader, features: Int, rounds: Int, outputs: Int) throws {
        guard try input.integer(UInt16.self) == features, try input.integer(UInt16.self) == rounds,
              try input.integer(UInt16.self) == outputs else { throw CocoaError(.fileReadCorruptFile) }
        bias = try (0..<outputs).map { _ in try input.double() }
        var starts = [Int]()
        var all = [Node]()
        for _ in 0..<(rounds * outputs) {
            starts.append(all.count)
            let count = Int(try input.integer(UInt8.self))
            guard (1...29).contains(count) else { throw CocoaError(.fileReadCorruptFile) }
            for index in 0..<count {
                let feature = try input.integer(UInt16.self)
                let left = try input.integer(UInt8.self)
                let right = try input.integer(UInt8.self)
                let value = try input.double()
                // 子节点只能向后引用，损坏的模型不能造成越界或循环。
                if feature != .max {
                    guard feature < features, left > index, left < count, right > index, right < count else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                }
                all.append(Node(value: value, feature: feature, left: left, right: right))
            }
        }
        roots = starts
        nodes = all
    }

    func probabilities(_ features: [Float]) -> [Double] {
        var scores = bias
        for (i, start) in roots.enumerated() {
            var node = nodes[start]
            while node.feature != .max {
                let low = Double(features[Int(node.feature)]) <= node.value
                node = nodes[start + Int(low ? node.left : node.right)]
            }
            scores[i % scores.count] += node.value
        }
        if scores.count == 1 { return [1 / (1 + exp(-scores[0]))] }
        let limit = scores.max() ?? 0
        let values = scores.map { exp($0 - limit) }
        let sum = values.reduce(0, +)
        return values.map { $0 / sum }
    }
}

/// 固定容量，索引 0 总是最新样本。初始填充值由模型的各条支路决定。
nonisolated struct ChairWindow<Element: Sendable>: Sendable {
    private var storage: [Element]
    private var cursor = 0

    init(_ count: Int, filling value: Element) {
        storage = Array(repeating: value, count: count)
    }

    mutating func append(_ value: Element) {
        cursor = cursor == 0 ? storage.count - 1 : cursor - 1
        storage[cursor] = value
    }

    subscript(_ age: Int) -> Element {
        let index = cursor + age
        return storage[index < storage.count ? index : index - storage.count]
    }
}
