# SPDX-License-Identifier: BSD-2-Clause
# Copyright (c) 2026, AirPodsPosture by PodsStats（baikaihao） https://github.com/baikaihao/AirPodsPosture

"""把本机训练的六轴权重导出成 App 可直接读取的数值。仅对可信的训练目录运行。"""
import argparse
import hashlib
import pickle
import struct
from pathlib import Path

import torch


def network(path):
    state = torch.load(path, weights_only=True, map_location="cpu")
    for name, tensor in state.items():
        if tensor.ndim != 3:
            continue
        prefix = name.removesuffix("weight")
        if prefix + "bias" in state:
            weight = tensor
            bias = state[prefix + "bias"]
        else:
            # 推断阶段 BatchNorm 的均值和方差固定，合入上一层卷积。
            group, layer = prefix.rstrip(".").rsplit(".", 1)
            bn = f"{group}.{int(layer) + 1}."
            scale = state[bn + "weight"] / torch.sqrt(state[bn + "running_var"] + 1e-5)
            weight = tensor * scale[:, None, None]
            bias = state[bn + "bias"] - state[bn + "running_mean"] * scale
        if not torch.isfinite(weight).all() or not torch.isfinite(bias).all():
            raise ValueError(f"{name} 权重无效")
        # 时间从早到晚，每个时间点的通道连续，兼容 vDSP 矩阵乘法。
        yield struct.pack("<3H", *weight.shape)
        yield weight.permute(0, 2, 1).contiguous().numpy().astype("<f4").tobytes()
        yield bias.numpy().astype("<f4").tobytes()


def forest(path):
    # pickle 只用于读取本地受信的 sklearn 训练产物，App 从不加载 Python 对象。
    with path.open("rb") as f:
        model = pickle.load(f)
    yield struct.pack("<3H", model.n_features_in_, model.n_iter_, model.n_trees_per_iteration_)
    yield model._baseline_prediction.astype("<f8").tobytes()
    for group in model._predictors:
        for tree in group:
            yield struct.pack("<B", len(tree.nodes))
            for node in tree.nodes:
                if node["is_categorical"]:
                    raise ValueError("仅支持连续特征")
                if node["is_leaf"]:
                    yield struct.pack("<HBBd", 65535, 0, 0, node["value"])
                else:
                    yield struct.pack("<HBBd", node["feature_idx"], node["left"],
                                      node["right"], node["num_threshold"])


def export(source, destination):
    data = bytearray(struct.pack("<8sI", b"CHAIR6AX", 1))
    for name in ("cnn", "a", "b", "c", "d", "support"):
        data.extend(b"".join(network(source / (name + ".pt"))))
    for name in ("tree", "walk"):
        data.extend(b"".join(forest(source / (name + ".pkl"))))
    digest = hashlib.sha256(data).digest()
    data.extend(digest)
    destination.write_bytes(data)
    print(destination.name, len(data), digest.hex(), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="本机训练目录，含六个 .pt 和两个提升树模型的 .pkl")
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    export(args.source, args.destination)
