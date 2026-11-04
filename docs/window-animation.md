# Finder 窗口动画与 AXEnhancedUserInterface 调查

调查日期：2026-11-04

## 结论

Finder 窗口尺寸、位置错误以及动画回跳的直接触发条件是 Finder 启用了 `AXEnhancedUserInterface`。该模式会让窗口调整产生异步过渡，高频交替写入 `AXSize` 和 `AXPosition` 时，后一次写入会打断前一次，造成中间 frame、尺寸/位置错误和可见抽搐。

现有证据不能证明这是 macOS 26/27 新增的 API 行为。相同机制在 2020、2022 年已有公开记录，因此不应仅根据“macOS 15 正常、macOS 27.2 异常”归因于系统版本回归。

## 外部证据

### Rectangle issue #912（2022）

[Repositionning and resizing windows is super slow for Chrome](https://github.com/rxhanson/Rectangle/issues/912) 的维护者说明：

- `AXEnhancedUserInterface` 是一种可按应用切换的隐藏设置。
- 启用后，窗口移动/缩放会产生动画。
- Rectangle 的连续尺寸/位置写入会提前终止前一次调整，导致错误尺寸和位置。
- 系统自带屏幕键盘、输入法工具及其他辅助软件都可能启用该模式。

这与本项目中 AX 写入返回成功、随后读回仍为中间 frame 的现象一致。

### Rectangle issue #165（2020）

[How to describe Mac OS bug?](https://github.com/rxhanson/Rectangle/issues/165) 是更早的汇总报告，包含以下信息：

- 多款窗口管理工具都会遇到“窗口调整被系统动画打断、最终位置不符合预期”的问题。
- 不同应用和系统配置都可能触发，不能简单归因于某一款窗口管理软件。
- 讨论中再次出现尺寸/位置调整不是即时完成、后续写入需要等待的情况。

它证明这类 AX 行为至少在 macOS 10.15 时期就已经存在。

### Rectangle 的实现与使用说明

Rectangle 当前文档明确建议窗口调整期间处理该模式：

- [TerminalCommands.md：Control Enhanced UI handling](https://github.com/rxhanson/Rectangle/blob/0698b04de4349f806beeb2e27b1ef9ab71b537b2/TerminalCommands.md#control-enhanced-ui-handling) 说明禁用 Enhanced UI 的原因，以及不同恢复策略的风险。
- [AccessibilityElement.swift](https://github.com/rxhanson/Rectangle/blob/0698b04de4349f806beeb2e27b1ef9ab71b537b2/Rectangle/AccessibilityElement.swift) 在窗口调整前读取并关闭 Enhanced UI，随后按原状态恢复。
- [AXExtension.swift](https://github.com/rxhanson/Rectangle/blob/0698b04de4349f806beeb2e27b1ef9ab71b537b2/Rectangle/Utilities/AXExtension.swift) 使用原始属性名 `AXEnhancedUserInterface`；该属性没有出现在当前 SDK 的公开常量头文件中。

本项目采用“调整前读取并临时关闭、完成后恢复原值”的策略，不永久改变 Finder 设置。

## Apple 官方 release notes 的边界

查阅了以下官方文档：

- [macOS Tahoe 26 Release Notes](https://developer.apple.com/documentation/macos-release-notes/macos-26-release-notes)
- [macOS 27 Golden Gate Release Notes](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes)
- [macOS 27.2 Golden Gate Release Notes](https://developer.apple.com/documentation/macos-release-notes/macos-27_2-release-notes)

没有找到 `AXEnhancedUserInterface`、`AXUIElementSetAttributeValue`、`AXSize` 或 `AXPosition` 行为变更的说明。

macOS 26 有一条相关但不等同的记录：SwiftUI 的 animated `Transaction` 改变窗口尺寸时，会同时为窗口 frame 和 hosting view 添加动画（61158194）。它说明系统窗口动画能力仍在演进，但不能直接证明 FinderSnap 遇到的 AX 行为是该版本新增。

## 本机验证

验证环境：macOS 27.2、Finder `AXEnhancedUserInterface = 1`、`settable = true`。

### 开启 Enhanced UI

从 `900×600、(300,400)` 调整到 `1200×800、(120,850.5)`：

- AX 写入多次返回 `AXError.success`，读回仍是中间 frame。
- 单段动画中尺寸曾按 `904×603 → 1140×778 → 904×603` 回跳，位置也回到过 `(299,402)`。
- Dispatch timer 和 CVDisplayLink 都出现回跳，因此不能只靠更换定时器解决。
- `AXFrame` 存在但只读，不能用于原子整框写入。

### 临时关闭 Enhanced UI

使用相同的单段同时插值，连续 4 轮均满足：

- 位置和尺寸同时向目标推进，没有大幅回跳。
- 最终为 `1200×800、(120,851)`，与主屏居中计算的整数化结果一致。
- 每轮结束都将 Enhanced UI 恢复为 `1`。

另一个实现细节：当前 Finder 上设置该属性可能返回 `-25208`，但读回值已经从 `0` 改为 `1` 或从 `1` 改为 `0`。因此验证写入结果时必须读回，不能只依赖返回码。

## 当前实现

相关文件：

- `FinderSnap/FinderSnap/Core/WindowAnimator.swift`
- `FinderSnap/FinderSnap/Extensions/AXUIElement+.swift`

实现策略：

1. 使用单段 dispatch timer 同时插值位置和尺寸，不拆分移动与缩放阶段。
2. 动画和末帧处理期间持有 Enhanced UI 临时禁用会话。
3. 会话按 PID 引用计数；多个窗口同时调整时，只有最后一个会话结束才恢复。
4. 记录每个 PID 的初始状态：初始 `true` 才恢复为 `true`，初始 `false` 保持 `false`。
5. `setSizeAndPosition` 通过完成回调等待全部末帧重试结束后再恢复，不使用固定延时猜测稳定时间。
6. 非动画路径也在公共写入期间持有会话。
7. 不使用 AppleScript，不新增 Automation 权限或第三方依赖。

## 验证结果

正式 App 验证结果：

- 单段同时移动和缩放连续 3 轮，未出现大幅反向跳变，最终均为 `1200×800、(120,851)`。
- 两个窗口同时调整均命中目标，结束后 Enhanced UI 恢复为 `true`。
- 关闭动画的路径最终 frame 正确。
- 后续仅缩放窗口保持原位置。
- 初始 Enhanced UI 为 `false` 时，操作结束仍保持 `false`。
- 所有测试结束后，Finder Enhanced UI 恢复为 `1`。

尚未覆盖：自定义偏移、Active Screen，以及其他辅助软件在动画中途重新启用 Enhanced UI 的场景。若外部软件持续修改该属性，仍可能干扰动画，需要单独评估兼容策略。
