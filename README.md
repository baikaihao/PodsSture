<p align="center">
  <img src="Docs/mark.png" width="92" height="92" alt="PodsSture">
</p>

<h1 align="center">PodsSture</h1>

<p align="center">
  用 AirPods 识别坐姿、站立和行走，记录每次坐了多久、站了多久。
</p>

<p align="center">
  <a href="https://github.com/baikaihao/PodsSture/releases/tag/1.0.5"><img alt="Swift Package 1.0.5" src="https://img.shields.io/badge/SwiftPM-1.0.5-087F83?style=flat"></a>
  <a href="Package.swift"><img alt="Swift 6.2" src="https://img.shields.io/badge/Swift-6.2-E45A32?style=flat"></a>
  <a href="LICENSE"><img alt="BSD-2-Clause" src="https://img.shields.io/badge/License-BSD--2--Clause-52678D?style=flat"></a>
</p>

<p align="center">
  <a href="#工作方式">工作方式</a>　·　<a href="#快速接入">快速接入</a>　·　<a href="#状态与计时">状态与计时</a>　·　<a href="#评测">评测</a>　·　<a href="#录制与回放">录制与回放</a>
</p>

PodsSture 是 <a href="https://apps.apple.com/cn/app/podsstats/id6834255787"><img src="Docs/podsstats.png" width="22" height="22" align="absmiddle" alt=""> <strong>PodsStats</strong></a> 使用的 Swift 姿态识别库。它直接处理 AirPods 的运动数据，无需定位、摄像头或手机运动传感器。约 2.55 MB 的模型随包分发，在设备上完成推断。

支持 **iOS 15.4+** 和 **macOS 14.2+**，需要能提供头部运动数据的耳机。

## 工作方式

**走路和站立，算同一段站立时间。** 比如你从椅子上起身，走到书架前停下找书，再走回座位。界面可以显示每次活动变化，站立计时只在坐下时结束。

| 示例时刻 | 你在做什么 | 当前活动 | 连续计时 |
| :--- | :--- | :--- | :--- |
| 09:30:00 | 从椅子上起身 | `.standing` | 站立 0 秒 |
| 09:30:03 | 走向书架 | `.walking` | 站立 3 秒 |
| 09:30:09 | 停下来找书 | `.standing` | 站立 9 秒 |
| 09:30:24 | 拿着书走回来 | `.walking` | 站立 24 秒 |
| 09:30:31 | 坐回椅子 | `.sitting` | 坐姿 0 秒 |

上表用假设的确认时刻演示计时规则。实际检测从动作被确认的那一帧开始计时。

**1.0.5 更新**　修复开始监测时已在步行却长时间提示暂定坐姿，以及连续落脚冲击导致走路中途被改判为坐姿的问题。[查看步态识别与回放记录](Docs/GaitDetection.md)

## 快速接入

### 安装 Swift 包

在 Xcode 的 **Package Dependencies** 中添加以下地址，选择 `1.0.5`，将 `PodsSture` 加到应用目标。

```text
https://github.com/baikaihao/PodsSture.git
```

<details>
<summary>使用 Package.swift</summary>

在包的 `dependencies` 中添加依赖，在使用它的 target 中添加产品。

```swift
// Package 的 dependencies
.package(url: "https://github.com/baikaihao/PodsSture.git", from: "1.0.5")

// target 的 dependencies
.product(name: "PodsSture", package: "PodsSture")
```

</details>

### 接收 Core Motion 数据

用 [`try PostureTracker()`](Sources/PodsSture/PostureTracker.swift) 创建跟踪器。每路耳机数据复用一个实例，在同一串行队列上逐帧调用。

```swift
import CoreMotion
import Foundation
import PodsSture

func update(_ motion: CMDeviceMotion, tracker: inout PostureTracker) {
    let a = motion.userAcceleration
    let r = motion.rotationRate
    let g = motion.gravity
    let ear: PostureTracker.Ear = switch motion.sensorLocation {
    case .headphoneLeft: .left
    case .headphoneRight: .right
    default: .unspecified
    }

    let previous = tracker.activity
    let activity = tracker.append(
        timestamp: motion.timestamp,
        received: ProcessInfo.processInfo.systemUptime,
        userAcceleration: SIMD3(a.x, a.y, a.z),
        rotationRate: SIMD3(r.x, r.y, r.z),
        gravity: SIMD3(g.x, g.y, g.z),
        ear: ear
    )
    if activity != previous {
        print(activity, tracker.seconds(at: motion.timestamp), "秒")
    }
}
```

<details>
<summary>从零开始采集 · 权限、启动和停止</summary>

在应用的 `Info.plist` 中添加 `NSMotionUsageDescription`，向用户说明需要耳机运动数据的原因。连接支持头部跟踪的 AirPods，再将下面的代码接在 `update` 函数后面。

```swift
@MainActor
final class PostureSession {
    private let manager = CMHeadphoneMotionManager()
    private var tracker: PostureTracker

    init() throws {
        tracker = try PostureTracker()
    }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            guard let self else { return }
            guard let motion, error == nil else {
                self.tracker.interrupt()
                return
            }
            update(motion, tracker: &self.tracker)
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        tracker.interrupt()
    }
}
```

在主线程上用 `try PostureSession()` 创建并持有实例，调用 `start()` 开始采集，用 `stop()` 停止。上面的示例只在活动变化时打印一次。界面需要实时计时时，按最新的 `motion.timestamp` 读取 `seconds(at:)`。

</details>

<details>
<summary>输入单位、采样率与六轴简化接口</summary>

| 输入 | 约定 |
| --- | --- |
| `timestamp` | 采样时刻，单位为秒。忽略重复或倒序帧 |
| `received` | 收到回调时的系统运行秒数，与采样时钟同源 |
| `userAcceleration` | 耳机坐标系下的三轴去重力加速度，单位为 g |
| `rotationRate` | 三轴角速度，单位为 rad/s |
| `gravity`、`ear` | 耳机重力向量与采样侧。无法确定左右耳时用 `.unspecified` |

直接传入约 25 或 50 Hz 的原始样本。库内统一到 25 Hz，每 5 帧推断一次。约 50 Hz 的有效原始帧配合重力向量、左右耳和接收时刻，可启用开场判断与持续复核。

只有六轴数据时，使用 `append(timestamp:userAcceleration:rotationRate:ear:)`。这个接口仍能识别起坐与步态，但无法提供依赖重力和接收时间的复核。

</details>

## 状态与计时

| `tracker.activity` | 当前活动 | `seconds(at:)` |
| --- | --- | --- |
| `.unknown` | 等待确认 | 0 秒 |
| `.sitting` | 坐着 | 连续坐姿时长 |
| `.standing` | 站立 | 连续站立时长 |
| `.walking` | 行走 | 沿用站立计时，停步后继续累计 |

> [!TIP]
> **刚戴上耳机就站着不动？** 此时头部运动可能不足以区分坐姿和站姿。约 2.5 秒有效采样后，`preview` 可能给出 `.tentativeSitting` 或 `.likelyWalking`。暂定结果只用于界面提示，计时和提醒以 `activity` 为准。

- **手动纠正**　用 `tracker.correct(.sitting, at: timestamp)` 确认坐姿，确认站姿时传入 `.standing`。确认当前姿态会保留累计时间，后续明确的起坐动作仍能切换状态。
- **短暂断连**　中断时调用 `tracker.interrupt()`，重连后复用原实例。与上一有效帧相隔不超过 60 秒可续计，断开期间不计时。超过 60 秒则重新识别。
- **换耳或掉帧**　切换采样侧或相邻帧间隔超过 150 毫秒时，跟踪器会重新积累动作信号。计时仍遵守上面的 60 秒规则。

### 容易混淆的动作

**坐直**　从靠坐改为坐直也可能产生起立峰。步态证据弱时，[动作检测器](Sources/PodsSture/ChairActionDetector.swift)结合最近三次复核和当前姿态判断。若仍支持坐姿且起立证据不足，就撤销候选，同时恢复原有动作方向和冷却时间，让紧接着的真实起身仍可被识别。

**持续步行**　起步时，上一段坐姿可能让跟踪器暂时忽略步态。若随后连续 5 次推断都支持有节律的步行，没有检测到乘车，且最近的六轴复核也支持持续步行，跟踪器会从确认时刻开始计时。这个补判只适用于自动判断的坐姿。

**走后落座**　最后几步与坐下动作重叠时，检测器最多保留 3 秒的落座候选。步态和加速度减弱后才开始坐姿计时。明显走动、大幅转身或采样中断会取消候选。

**乘车颠簸**　[步态检测器](Sources/PodsSture/ChairGaitDetector.swift)结合加速度、头部转动和步伐节律判断起步。持续观察至少 30 秒后，符合被动颠簸特征的自动站姿可能改判为坐姿。手动确认的站姿受保护。站在行驶的车内和下车后只走几步仍是容易出错的场景。

## 评测

**1.0.4**　·　16 人　·　853 条 AirPods Pro 序列　·　25 Hz

### 起立和坐下

按人分四折回放。动作方向一致、确认时间落在标注区间内才算命中，每个标注最多匹配一次。

| 动作 | 命中 / 输出 / 标注 | 精确率 | 召回率 | F1 |
| --- | ---: | ---: | ---: | ---: |
| 坐下 | 572 / 599 / 615 | 95.49% | 93.01% | 94.23% |
| 起立 | 520 / 535 / 547 | 97.20% | 95.06% | 96.12% |
| **合计** | **1,092 / 1,134 / 1,162** | **96.30%** | **93.98%** | **95.12%** |

16 人中有 **12 人**的起坐精确率和召回率都达到 95%。表中 F1 衡量起坐事件的识别表现，不能用来推算每秒的姿态准确率。

### 只走几步，能多快识别？

在 590 段净位移为 0.5–3 米的短走中，连续跟踪检出了 587 段。从标注起点到首次判走，检出片段的中位时间为 **0.96 秒**，第 90 百分位为 **2.16 秒**。

| 回放场景 | 判定标准 | 结果 |
| --- | --- | ---: |
| 连续跟踪 | 短走开始后 3 秒内判走 | 585 / 590 |
| 模拟漏掉起立，每段从坐姿开始 | 同样在 3 秒内判走 | 462 / 590 |
| 走几步、停下、再走几步 | 三段各有过半时间判为行走、站立、行走 | 28 / 32 |

### 为什么要保留同一个跟踪器？

同样的 28 段静止站立，能否看到之前的动作，结果差别很大。下表每 200 毫秒取一个点。

| 回放方式 | 判为站立 | 未判定 | 判为坐姿 |
| --- | ---: | ---: | ---: |
| 从之前的活动连续跟踪 | 925 | 35 | 0 |
| 从已经站定的时刻重新启动 | 15 | 945 | 0 |

因此，切换页面时应保留跟踪器。如果一开始就站着不动，可以由用户确认站姿，避免把等待确认的时间误记为坐姿。

<details>
<summary>采样率、掉帧压力测试与评测边界</summary>

| 输入 | 起坐 F1 | 短走 3 秒内检出 | 短距离走停走通过 |
| --- | ---: | ---: | ---: |
| 原始 25 Hz | 95.12% | 585 / 590 | 28 / 32 |
| 插值到 50 Hz | 94.68% | 579 / 590 | 27 / 32 |
| 插值到 50 Hz，加抖动和掉帧 | 94.59% | 577 / 590 | 26 / 32 |

- 50 Hz 两行用同一批 25 Hz 序列模拟。最后一行额外加入振幅 3 毫秒的时间抖动，每 251 帧丢弃 1 帧。三组都使用六轴基础模型和起坐复核，未启用依赖真实重力与接收时刻的开场判断和持续复核。1.0.4 的持续步行补判依赖这项复核，另用原生耳机实录与合成信号验证。
- 每折留出 4 人，基础模型用 10 人训练、2 人验证，起坐复核模型用其余 12 人训练。开发时参考过留出结果，评测不属于独立盲测。随包权重使用全部 16 人重新训练。
- 使用[原始评测标注](https://github.com/airslab2020/XRFV2)，未按推测的时间偏移修分。短走按水平净位移筛选，实际路程可能更长。走停走测试要求前后两段都符合短走条件。
- 静止站立来自 5 人，每段去掉首尾各 1 秒，每 200 毫秒计一个点，未判定也计入分母。

</details>

## 录制与回放

日常接入使用 `PostureTracker` 即可。需要保存原始帧、查看判定原因或交接前后台状态时，改用 [`ChairMotionTracker`](Sources/PodsSture/ChairTracking.swift)。两个入口共用识别逻辑，每路数据只需运行一个跟踪器。

| 任务 | 接口 |
| --- | --- |
| 读取结果 | 调用 `append(frame)` 后读取 `activity`。只关心站坐时读取 `state`，未判定时为 `nil` |
| 定位事件 | `decision` 给出判定依据。按确认时刻 `sensor` 记录事件，`peak` 仅用于诊断 |
| 保存与回放 | [`ChairFrameCodec`](Sources/PodsSture/ChairMotionFrame.swift) 编解码原始帧、手动纠正、重置和断流标记 |
| 交接会话 | 旧实例调用 `interrupt()` 后读取 `handoff`，新实例收到首帧前调用 `restore(_:)` |

<details>
<summary>示例一 · 将前台的计时交给后台</summary>

```swift
import PodsSture

func resume(from previous: inout ChairMotionTracker) throws -> ChairMotionTracker {
    previous.interrupt()
    var next = ChairMotionTracker(model: try ChairModel.bundled())
    if let handoff = previous.handoff {
        try next.restore(handoff)
    }
    return next
}
```

交接前后要使用同一个传感器时钟。恢复会话只需要保存 `handoff`，下一帧到达时再判断间隔是否超过 60 秒。

</details>

<details>
<summary>示例二 · 保存原始帧，回放时保留或跳过手动纠正</summary>

下面的函数读写 V2 二进制帧流。要复现界面当时显示的结果，保留所有手动纠正。要单独检查自动识别效果，传入 `includeCorrections: false`。两次回放都保留断流和重置标记。

```swift
import Foundation
import PodsSture

func record(_ frame: ChairMotionFrame, gap: Bool, into data: inout Data) {
    data.append(ChairFrameCodec.Code.frame.rawValue)
    ChairFrameCodec.append(frame, gap: gap, to: &data)
}

func replay(_ data: Data, handoff: ChairHandoff? = nil,
            includeCorrections: Bool = true) throws -> ChairMotionTracker {
    let model = try ChairModel.bundled()
    var tracker = ChairMotionTracker(model: model)
    if let handoff { try tracker.restore(handoff) }

    try ChairFrameCodec.read(data) { code, time, frame in
        switch code {
        case .frame:
            guard let frame else { throw CocoaError(.fileReadCorruptFile) }
            tracker.append(frame)
            if let event = tracker.decision {
                print(event.sensor, event.evidence, tracker.activity)
            }
        case .sitting, .standing:
            if includeCorrections {
                tracker.correct(code == .sitting ? .sitting : .standing, at: time)
            }
        case .sampleGap:
            tracker.interrupt()
        case .reset:
            tracker = ChairMotionTracker(model: model)
        }
    }
    return tracker
}
```

录制时用 `ChairFrameCodec.boundary(_:time:to:)` 写入手动坐下、手动站立、断流和重置事件。请在首帧前另存初始交接状态，记录代码与模型版本。如果起始状态已经包含手动选择，跳过后续纠正仍会保留这次选择。

</details>

## 开发与验证

在 macOS 上克隆仓库并运行回归测试，无需连接耳机。

```sh
git clone https://github.com/baikaihao/PodsSture.git
cd PodsSture
swift test
```

| 想验证什么 | 从哪里开始 |
| --- | --- |
| 坐直后紧接着真正起身 | [起坐复核测试](Tests/PodsStureTests/TransitionConfirmationTests.swift) |
| 走几步就停下、颠簸后起步 | [短走与步态测试](Tests/PodsStureTests/ShortStepTests.swift) |
| 换耳、断连、60 秒续计边界 | [连续计时测试](Tests/PodsStureTests/ChairMotionTests.swift) |
| 两个入口的输出是否一致 | [帧记录与交接测试](Tests/PodsStureTests/RecordingTests.swift) |

`swift test` 运行仓库内的回归用例。上方的多人评测需要额外的标注序列和各折权重。

## 许可与署名

**[PodsSture](https://github.com/baikaihao/PodsSture) by [PodsStats](https://podsstats.top/)（baikaihao）** · [BSD-2-Clause](LICENSE)

分发源码或二进制产品时，请保留含署名与项目链接的完整版权声明、许可条件及免责声明。应用可通过 `try PostureTracker.licenseText()` 读取全文，放在关于页、开源声明或随附文档中。

许可仅覆盖作者有权授权的代码和权重。第三方数据集保留各自的许可条件，部分训练参数的再分发授权尚未单独核实，详见[第三方声明](Sources/PodsSture/Resources/SOURCES.md)。

AirPods is a trademark of Apple Inc. This is an independent project.
