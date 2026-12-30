# PodsSture

**PodsSture by PodsStats（baikaihao）** · [项目主页](https://github.com/baikaihao/PodsSture) · [BSD-2-Clause](LICENSE)

用 AirPods 的六轴运动数据连续判断**坐着、站立、行走**。在本地完成推断，Swift 包已包含约 2 MB 的模型权重。无需相机、定位、网络请求或手机运动数据。

A Swift package for on-device sitting, standing and walking detection from AirPods motion. The model is bundled. The host app supplies time-ordered, gravity-free acceleration and angular velocity.

## 接入

Swift 6.2，iOS 15.4+ 或 macOS 14.2+。需要能提供耳机运动数据的设备。将以下地址添加到 Xcode 的 Package Dependencies，选择从 `1.0.0` 开始的版本范围，并添加 `PodsSture` 产品。

```text
https://github.com/baikaihao/PodsSture.git
```

也可在 Swift Package Manager 中声明依赖。

```swift
.package(url: "https://github.com/baikaihao/PodsSture.git", from: "1.0.0")
```

宿主负责获取运动权限、判断耳机运动服务是否可用，并从 `CMHeadphoneMotionManager` 接收样本。每一路信号保留一个 `PostureTracker` 实例，按时间顺序在同一个串行上下文内调用。

```swift
import PodsSture
import CoreMotion

struct Session {
    private var tracker: PostureTracker

    init() throws {
        tracker = try PostureTracker()
    }

    mutating func update(_ motion: CMDeviceMotion) -> PostureTracker.Activity {
        let a = motion.userAcceleration
        let r = motion.rotationRate
        let ear: PostureTracker.Ear
        switch motion.sensorLocation {
        case .headphoneLeft: ear = .left
        case .headphoneRight: ear = .right
        default: ear = .unspecified
        }
        return tracker.append(timestamp: motion.timestamp,
                              userAcceleration: SIMD3(a.x, a.y, a.z),
                              rotationRate: SIMD3(r.x, r.y, r.z),
                              ear: ear)
    }

    mutating func disconnected() {
        tracker.interrupt()
    }
}
```

| 参数 | 约定 |
|---|---|
| `timestamp` | 单调递增的传感器时间，秒。手动纠正和查询时长也要使用同一时钟 |
| `userAcceleration` | 耳机坐标系下去除重力的三轴加速度，g |
| `rotationRate` | 耳机坐标系下的三轴角速度，rad/s |
| `ear` | 提供样本的左耳或右耳，不知道时可省略 |

## 状态与边界

- 传入约 25 或 50 Hz 的连续样本。内部重采样为 25 Hz，每秒更新约 5 次。`append` 返回当前状态。
- `.unknown` 表示还没有可靠的初始姿态。判定后输出 `.sitting`、`.standing` 或 `.walking`。`seconds(at:)` 返回当前站坐段计时，行走和站立共用时钟。
- `correct(.sitting, at: timestamp)` 或 `correct(.standing, at: timestamp)` 可手动纠正。手选站姿不会被乘车颠簸规则自动改坐。
- 中断时调用 `interrupt()`。60 秒内恢复可续计，空档不计时。若超过 60 秒，新样本会启动新一轮判断。
- 检测头部转动、振动和步态节律。至少观察 30 秒持续采样后，符合被动颠簸特征的自动站姿可修正为坐姿。站在行驶的车辆里也可能出现相似特征。
- 判断短距离起步时会检查三轴加速度、转动方向和步态分数。处于颠簸背景或仅有单向转头证据时，保留原来的坐姿确认时间。
- 戴上耳机时完全静止，单凭一段头部信号可能无法分辨站坐。下车后只走几步也可能出现延迟或漏判。

## 录制、接管与回放

需要逐帧回放的应用可以直接使用 `ChairMotionTracker`，它和 `PostureTracker` 共用检测器与权重。两者都要在单一串行上下文中使用。权重通过 Swift Package 的资源包加载，调用 `ChairModel.prepare()` 可在后台预热。

```swift
var tracker = ChairMotionTracker(model: try ChairModel.bundled())
tracker.append(frame)  // frame 是包含传感器时间的 ChairMotionFrame
let posture = tracker.state
let isWalking = tracker.activity == .walking
let seconds = tracker.seconds(at: frame.time)
```

- `ChairMotionTracker()` 延迟到首次有效采样时加载。加载失败时会报告 `modelUnavailable`，仍可手动纠正。需要明确报错时使用上面示例中的抛错方法。
- `append` 只在完成推断的帧返回 `ChairPrediction`。读取实时状态用 `activity`，记录变化时用 `decision`。判定时刻以实际确认帧为准。
- 交接时先调用 `interrupt()`，再保存可选的 `handoff`。新跟踪器收到第一帧之前调用 `try tracker.restore(handoff)`。只在同一单调时钟下恢复。
- V2 流的普通帧先写入 `ChairFrameCodec.Code.frame.rawValue`，再用 `ChairFrameCodec.append` 写入帧和断样标记。手动纠正、复位和断流通过 `boundary` 写入。回放用 `read` 按原顺序处理全部记录。

## 评测

在 [XRFv2 Plus](https://github.com/airslab2020/XRFV2) 第 4 版的 853 条 AirPods Pro 序列上按人分四折，每折 10 人训练、2 人验证、4 人留出。这里只统计真实动作标注区间内确认的同方向起坐事件，每个标注最多匹配一次。

| 25 Hz 回放 | 结果 |
|---|---:|
| 起坐事件精确率 | 1,077 / 1,122（95.99%） |
| 起坐事件召回率 | 1,077 / 1,162（92.69%） |
| 起坐事件 F1 | 94.31% |
| 精确率与召回率均达到 95% 的受试者 | 10 / 16 |
| 有前序活动时静止站立的采样点命中 | 925 / 960 |
| 清空历史、直接从静止站立开始 | 15 / 960 |
| 前后各移动 0.5–3 米的走停走，三段均过半命中 | 28 / 32 |
| 连续回放 0.5–3 米短走，3 秒内有行走输出 | 585 / 590 |
| 模拟漏掉起立，短走从坐姿独立开始，3 秒内有行走输出 | 462 / 590 |

与[短距离起步优化前的版本](https://github.com/baikaihao/PodsSture/commit/e8dd50aee429cd65b69738a3790eefc8ecadfc92)比较，连续回放的短走 3 秒检出数持平，走停走多通过 1 组。独立从坐姿开始时，3 秒内检出从 416 段增至 462 段，整段检出从 541 段增至 551 段。另将 5,755 段标为其他活动的片段从坐姿开始，判走从 129 段增至 131 段。新增两段都在接听电话的末尾，距离下一段步行标注不足 0.25 秒。

这些分数来自按人留出的权重。开发时参考过评测结果，随包权重则用全部 16 人重新训练。事件 F1 不能代表每秒姿态准确率。乘车规则还缺少独立、多人、逐段标注的验证。

[模型与数据来源](Sources/PodsSture/Resources/SOURCES.md)列出了数据出处、处理方式、权重标识和已知授权边界。仓库不含个人录制文件、训练集或训练流水线。`Tools/export.py` 只负责把兼容的训练产物转换为模型文件，仅适用于可信的本地输入。

## 署名与分发 · Attribution

代码及本项目有权授权的权重采用 [BSD-2-Clause](LICENSE)。发布源码须保留完整版权声明、许可条件和免责声明。分发二进制或带有本包的应用时，请在关于页、开源声明、随附文档或其他随产品提供的材料中保留同样的完整文本。来源和链接已写入版权声明。

> PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

可直接在应用的开源声明中显示以下接口返回的完整内容。

```swift
let license = try PostureTracker.licenseText()
let sources = try PostureTracker.modelSources()
```

Keep the complete copyright notice, including the attribution and project URL, the license conditions and the disclaimer when redistributing this package. For binary distributions, reproduce them in documentation or other materials provided with the product. See [LICENSE](LICENSE).

AirPods is a trademark of Apple Inc. This is an independent project.
