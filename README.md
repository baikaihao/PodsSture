# PodsSture

**用 AirPods 识别坐姿、站立和行走，持续计算坐姿与站立时长。**

On-device sitting, standing and walking detection from AirPods motion, written in Swift.

Swift 6.2 · iOS 15.4+ · macOS 14.2+ · [BSD-2-Clause](LICENSE)

[快速接入](#快速接入) · [状态与计时](#状态与计时) · [评测结果](#评测结果) · [录制与回放](#录制与回放) · [署名与分发](#署名与分发)

PodsSture 是 PodsStats 用于实时识别和离线回放的 Swift 包。基础检测使用耳机的三轴去重力加速度和三轴角速度，约 50 Hz 的连续复核还使用耳机重力方向和接收时刻。约 2.55 MB 的模型随包分发，推断完全在本地完成，无需摄像头、定位或手机运动数据。

**走路和站立分别显示，共用一段计时。** 例如，起身去书架找书，途中停下又继续走，直到坐回椅子上，连续站立时间才结束。

| 示例 | 起身 | 走到书架 | 停下找书 | 走回来 | 坐下 |
|---|---|---|---|---|---|
| 当前活动 | 站立 | 行走 | 站立 | 行走 | 坐姿 |
| 连续时长 | 站立 0 秒 | 站立 5 秒 | 站立 12 秒 | 站立 20 秒 | 坐姿 0 秒 |

> [!IMPORTANT]
> **为每路数据保留同一个跟踪器。** 刚戴上耳机时，如果人已经静止，头部信号可能不足以区分坐姿和站姿。此时会返回 `.unknown`。读取 `preview` 可展示暂定坐姿或可能在走动。请将计时和提醒留给确认后的 `activity`。

## 快速接入

在 Xcode 的 **Package Dependencies** 中添加以下地址，选择 `1.0.3`，将 `PodsSture` 产品加入应用 target。

```text
https://github.com/baikaihao/PodsSture.git
```

<details>
<summary>使用 Package.swift</summary>

在包的 `dependencies` 中添加依赖，在使用它的 target 中添加产品。

```swift
// Package 的 dependencies
.package(url: "https://github.com/baikaihao/PodsSture.git", from: "1.0.3")

// target 的 dependencies
.product(name: "PodsSture", package: "PodsSture")
```

</details>

### 接收耳机运动数据

在应用的 `Info.plist` 中用 `NSMotionUsageDescription` 说明运动数据的用途。连接支持耳机运动数据的 AirPods 后，由应用启动 Core Motion 采集。下面的示例在活动变化时打印新状态和当前连续时长。

```swift
import CoreMotion
import PodsSture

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
            let a = motion.userAcceleration
            let r = motion.rotationRate
            let ear: PostureTracker.Ear = switch motion.sensorLocation {
            case .headphoneLeft: .left
            case .headphoneRight: .right
            default: .unspecified
            }

            let previousPreview = self.tracker.preview
            let previous = self.tracker.activity
            let activity = self.tracker.append(
                timestamp: motion.timestamp,
                received: ProcessInfo.processInfo.systemUptime,
                userAcceleration: SIMD3(a.x, a.y, a.z),
                rotationRate: SIMD3(r.x, r.y, r.z),
                gravity: SIMD3(motion.gravity.x, motion.gravity.y, motion.gravity.z),
                ear: ear
            )
            if previousPreview != self.tracker.preview { print(self.tracker.preview as Any) }
            if activity != previous {
                print(activity, self.tracker.seconds(at: motion.timestamp), "秒")
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        tracker.interrupt()
    }
}
```

在 `@MainActor` 下用 `try PostureSession()` 创建并持有 `session`，调用 `session.start()` 开始采集，结束时调用 `session.stop()`。示例使用主队列。如果改用专用串行队列，请将跟踪器的所有操作放在同一队列上。

### 已有采集代码

直接把每帧传给 [`PostureTracker.append`](Sources/PodsSture/PostureTracker.swift)。保留耳机坐标系和原始单位。

| 参数 | Core Motion 来源 | 输入约定 |
|---|---|---|
| `timestamp` | `motion.timestamp` | 单调递增的秒数，重复或倒序帧会被忽略 |
| `userAcceleration` | `motion.userAcceleration` | 去重力加速度，三轴，g |
| `rotationRate` | `motion.rotationRate` | 角速度，三轴，rad/s |
| `ear` | `motion.sensorLocation` | `.left`、`.right`，未知时可省略 |

按约 25 或 50 Hz 传入样本。内部重采样到 25 Hz，约每秒推断 5 次。每次 `append` 都返回当前活动，无需自行降采样。

## 开场与持续复核

从第一个有效样本开始，约 2.5 秒后得到第一窗。首包、系统调度以及界面刷新另需时间。只有信号合格且仍未定姿时才展示 `preview`。明确的步态证据给出 `.likelyWalking`，其余为 `.tentativeSitting`。当前没有建议时返回 nil。暂定值不产生站坐事件、不补写时长，也不触发提醒。

全新检测时，约 50 Hz 的信号先等待首窗复核。只有基础检测和首窗相互支持，才允许用初始步态启动站立计时。若刚开始就站定，可能暂显坐姿。走动很短或信号不充分时，确认可能延后。已有姿势、手动选择以及明确的起坐动作无需等待首窗。

连续检测约每半秒结合重力方向、振动、过去动作和时序网络复核一次。静止本身不确认初始坐姿。复核改变姿势时从确认帧开始计时，`motionReviewSeat` 和 `motionReviewStand` 不伪造起坐动作。手动选择优先，新的明确动作仍能改变姿势。每帧以跟踪器的 `activity` 为准，底层 `append` 返回的可选预测仅供评估基础动作网络。

旧签名仍支持只输入六轴。完整复核需要约 50 Hz 的原始采样、有效的左右耳、重力向量及与采样同一时基的接收秒数。25 Hz 或缺少这些字段时仍可通过基础模型识别。自定义单一权重文件只运行该文件的基础算法。下文评测使用六轴基础模型和起坐复核权重，未启用依赖重力和原始接收时间的复核。

## 状态与计时

`tracker.activity` 表示当前活动。用 `tracker.seconds(at:)` 读取当前连续坐姿或站姿的整秒数。查询时长和手动纠正都要沿用传感器时钟，不能混入 Unix 时间戳。

| 活动 | 计时方式 |
|---|---|
| `.unknown` | 还没有足够证据确定初始姿态，返回 0 秒 |
| `.sitting` | 累计本次坐姿时长 |
| `.standing` | 累计本次站立时长 |
| `.walking` | 沿用站立计时，停步后继续累计 |

**手动纠正。** 用户选定姿态时，调用 `tracker.correct(.sitting, at: timestamp)` 或 `tracker.correct(.standing, at: timestamp)`。纠正会清除尚未确认的动作。确认同一姿态会保留已累计的时间，后续明确的起坐动作仍能改变状态。

**断连与换耳。** 采集中断时调用 `tracker.interrupt()`，恢复时继续使用同一个实例。

- 相邻帧相隔超过 **150 毫秒**，或采样从一侧耳机切换到另一侧时，重新积累运动信号，避免将两段波形拼成一个动作。
- 距上一有效帧 **不超过 60 秒**，可以接续站坐计时，断开的时间不计入。超过 60 秒，下一帧将重新开始识别。换耳或更换耳机也遵循同一计时规则。

**坐着活动与走后落座。** 已经坐着时，若信号里有反复的急促抖动，起步需要动作网络连续支持。被拦下的步态和随后的停步不会被当作新的站立证据。从靠坐改为坐直时，如果步态证据较弱，检测器会结合最近三次复核结果和当前姿态判断。两路综合仍支持坐姿、起立和直立证据都不足时，检测器会撤销这次起立，保留下一次真正起身的识别机会。

最后几步和坐下动作重叠时，[动作检测器](Sources/PodsSture/ChairActionDetector.swift)会把多路模型同时支持的落座信号最多保留 3 秒。步态和加速度减弱后从确认时刻开始计时。期间恢复明显走动、发生大幅转身或采样中断，都会取消这次候选。

**起坐复核。** 独立的六轴网络复核起坐信号偏弱或相互错开的动作。它对照动作前后的姿态，排除取物、躺下和起床等竞争动作。处于乘车坐姿时不补判。复核沿用同一套动作间隔和确认时间，不能把开始采样前的动作补写进历史。

**短距离走动与乘车。** [步态检测器](Sources/PodsSture/ChairGaitDetector.swift)结合加速度、头部转动和步伐节律判断起步。短走不必等到出现多个完整周期。持续观测至少 30 秒后，如果信号符合被动颠簸特征，算法可以把自动推断的站姿改为坐姿。手动确认的站姿受保护。

乘车复核仍有局限。站在行驶的车里也可能出现类似颠簸，下车后只走几步可能延迟判走或漏判。目前缺少多人、逐段标注的乘车数据来量化这两类错误。

## 评测结果

### 起立和坐下

以下结果对应当前源码。在 [XRFv2 Plus 第 4 版](https://github.com/airslab2020/XRFV2) 的 853 条 AirPods Pro 序列上，以 25 Hz 回放。预测必须在标注区间内确认，且动作方向相同。每个标注最多匹配一次，不额外放宽时间窗口。

| 动作 | 命中 / 输出 / 标注 | 精确率 | 召回率 | F1 |
|---|---:|---:|---:|---:|
| 坐下 | 572 / 599 / 615 | 95.49% | 93.01% | 94.23% |
| 起立 | 520 / 535 / 547 | 97.20% | 95.06% | 96.12% |
| **合计** | **1,092 / 1,134 / 1,162** | **96.30%** | **93.98%** | **95.12%** |

加入起坐复核后，命中数从 1,078 增至 1,092，未匹配输出从 45 降至 42。16 人中，起坐精确率和召回率同时达到 95% 的人数从 10 人增加到 12 人。**95.12% 是全体起坐事件的 F1**，不能据此推算每秒的姿态准确率或单个用户的表现。

部分耳机信号和视频标注有秒级错位，还有一些开场动作可能发生在首帧之前。上表沿用原标注，保留所有动作，不按估算的时间差修分。

### 静止站立和短距离走停

对同一批 28 段静止站立，保留之前的动作时，960 个采样点中有 **925** 个判为站立。从静止处重新初始化，只有 **15** 个判为站立，其余 **945** 个均为未判定。这也是持续保留跟踪器实例的原因。

| 测试条件 | 判定标准 | 通过 / 总数 |
|---|---|---:|
| 连续回放，短走 0.5–3 米 | 3 秒内出现行走状态 | 585 / 590 段 |
| 模拟漏掉起立，每段短走都从坐姿开始 | 3 秒内出现行走状态 | 462 / 590 段 |
| 走几步、停下、再走几步，前后各 0.5–3 米 | 三段各有过半时间分别判为行走、站立、行走 | 28 / 32 组 |

<details>
<summary>评测方法与短距离起步优化前后的对比</summary>

- 按人分四折，每折留出 4 人。基础模型使用其余 10 人训练、2 人验证，起坐复核模型使用剩余全部 12 人训练。开发时参考过留出结果，不能视为独立盲测。随包权重使用全部 16 人重新训练。
- 静止站立每 200 毫秒计一个点，每段去掉首尾各 1 秒，未判定也计入分母。短走距离取估算的水平净位移，实际路线可能更长。
- 对比[优化前的版本](https://github.com/baikaihao/PodsSture/commit/e8dd50aee429cd65b69738a3790eefc8ecadfc92)，连续回放的 3 秒检出数持平，走停走多通过 1 组。独立从坐姿开始时，3 秒内检出从 416 段增至 462 段，整段检出从 541 段增至 551 段。
- 另将 5,755 段其他活动分别从坐姿开始回放。出现行走状态的片段从 `1.0.1` 的 131 段降至 126 段。减少的 5 段涉及擦桌子、拿水果、洗手和浇花。活动标签没有标出其中的每一步，不能直接当作误报率。

</details>

## 录制与回放

需要保存原始帧、查看判定原因或在前后台交接时，使用 [`ChairMotionTracker`](Sources/PodsSture/ChairTracking.swift)。它和 `PostureTracker` 共用模型和识别逻辑。应用只需选择一个入口。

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

交接时使用同一传感器时钟，在新实例接收第一帧前完成恢复。下一帧到达后，跟踪器按 60 秒规则决定能否续计。

| 任务 | 接口与注意事项 |
|---|---|
| 加载模型 | `try ChairModel.bundled()` 加载失败时抛错。`ChairModel.prepare()` 可提前预热。使用 `ChairMotionTracker()` 延迟加载时，失败会通过 `evidence` 报告 `modelUnavailable`，仍可手动纠正 |
| 读取状态 | 每帧调用 `tracker.append(frame)`，再读 `activity` 或 `state`。前者区分站立与行走，后者只区分站坐，未判定时为 `nil` |
| 记录事件 | `append` 仅在完成推断时返回 `ChairPrediction`。用 `decision` 查看本帧的判定原因，按确认时间 `sensor` 记录事件，`peak` 仅供诊断 |
| 写入 V2 帧流 | 先写 `ChairFrameCodec.Code.frame.rawValue`，再用 `ChairFrameCodec.append` 写入帧和断样标记。手动纠正、复位和断流用 `boundary` 写入 |
| 还原记录 | 用 `ChairFrameCodec.read` 按原顺序处理每个样本和边界。核对历史结果时同时保留代码版本和模型版本 |

可以从[双入口一致性与交接测试](Tests/PodsStureTests/RecordingTests.swift)和[帧编码、断连与计时测试](Tests/PodsStureTests/ChairMotionTests.swift)查看完整示例。在 macOS 上从仓库根目录运行 `swift test` 即可执行回归测试，无需连接耳机。

## 模型与数据

训练使用了 XRFv2 Plus、Multi-Gait 和 FlexiWear BodyNet 的耳机数据。仓库包含推断代码和训练好的权重，不含个人运动记录、原始训练集或训练流水线。[模型来源说明](Sources/PodsSture/Resources/SOURCES.md)列出了数据出处、处理方法、权重标识和文件校验值。

[导出脚本](Tools/export.py)只将兼容的训练产物转换成模型文件。请仅使用可信的本地输入。评测单独的基础模型时可用 `try PostureTracker(weightsURL: url)`。同时评测起坐复核时，可用 `try ChairModel(contentsOf: baseURL, transitionWeights: transitionURL)` 加载同一训练折的两份权重，再传给 `ChairMotionTracker(model:)`。

## 署名与分发

> PodsSture by PodsStats（baikaihao） · <https://github.com/baikaihao/PodsSture>

按 [BSD-2-Clause](LICENSE) 分发源码时，须保留完整版权声明（含上述署名和链接）、许可条件与免责声明。分发应用或其他二进制文件时，请在关于页、开源声明、随附文档或其他随产品提供的材料中保留相同的完整文本。

应用可直接读取包内的许可全文和模型来源说明。

```swift
let license = try PostureTracker.licenseText()
let sources = try PostureTracker.modelSources()
```

许可仅覆盖项目作者有权授权的代码和权重。第三方数据集保留各自的许可条件。XRFv2 Plus 第 4 版和 FlexiWear BodyNet 对训练参数再分发的单独授权尚未核实，详见[模型来源说明](Sources/PodsSture/Resources/SOURCES.md)。

**Attribution.** Retain the full copyright notice, including the credit and project URL, the license conditions and the disclaimer. For binary distributions, include them in the documentation or other materials supplied with the product. See [LICENSE](LICENSE).

AirPods is a trademark of Apple Inc. This is an independent project.
