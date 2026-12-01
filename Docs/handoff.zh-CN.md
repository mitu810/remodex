# Remodex 项目交接

更新于 2026-11-24。当前交付是服务端 v4.0.15 和本地 iOS 构建 182。

## 换会话时先看

1. 在 Remodex 仓库中阅读 [AGENTS.md](../AGENTS.md)，再运行 `git status --short --branch`、`git log -5 --oneline` 和 `git diff --stat`。
2. 当前分支为 `codex/native-host-support`。服务端标签 `v4.0.15` 指向 `aa1990e`。构建 182 的 iOS 改动仍在本地工作区，包含未跟踪的 Swift 文件。从标签单独检出无法复现这个 IPA，交接源码时请一并核对 `git ls-files --others --exclude-standard`。
3. 若新会话的目标是安装或更新，用[服务端指南](server-install.zh-CN.md)和 [iOS 构建说明](../CONTRIBUTING.md#ios-app-setup)。涉及本机路径、签名或设备状态时，以当时的工具检查为准。

可在新会话中直接发这段话。

> 请先读 AGENTS.md 和 Docs/handoff.zh-CN.md，核对当前分支和未提交改动，再从实际运行状态继续。使用命令行，尊重已有配对和用户改动。

## 2026-11-24 · 交付状态

| 交付项 | 已核对 | 接手后待验 |
| --- | --- | --- |
| 服务端 v4.0.15 | 稳定版发布了服务端安装包、Bridge 更新 ZIP、更新脚本及校验清单。本机 Mac 已更新 Bridge，交付时已连上 Relay。本版 Relay 仅同步包版本。[发布页](https://github.com/mitu810/remodex/releases/tag/v4.0.15) | 其他主机的运行版本需在各自设备上查看。 |
| iOS 182 | 已签名，App 和 widget 均为 182。产物位于本工作区的 `build/ios-local/Remodex-182-Personal.ipa`。安装时 iPhone 离线，本次安装未完成。 | 连接目标 iPhone 后先确认安装的构建号。此包描述文件最早于北京时间 2026-11-26 18:56 到期，过期后需重新签名。 |
| 文件附件 | 构建 181 起支持「＋ → 添加文件」多选及仅发送附件。Bridge 4.0.15 会按 512 KiB 分块接收，收齐后返回配对电脑上的附件路径。专项用超过 17 MiB 的文件核对了原始字节，并覆盖空文件、取消及不完整上传。[传输实现](../phodex-bridge/src/attachment-upload.js) · [回归用例](../phodex-bridge/test/attachment-upload.test.js) | 从 iPhone 的「文件」多选两份附件，仅发送附件一次，核对桌面同一会话中的文件名和内容。 |
| 会话输入框 | 构建 182 从进入已有会话起显示完整工具栏，收起键盘后仍保留。新建会话草稿沿用原有布局。[会话入口](../CodexMobile/CodexMobile/Views/Turn/Core/TurnView.swift) | 真机进入已有会话，点入输入框并收起键盘，检查模型、思考深度和附件入口。 |

### 离线设备切回正常设备

**复现。** 准备两台已配对设备 A、B，保持 B 在线，让 A 暂时离线。在手机等待 A 重连时直接选择 B。另一路径是在同一状态下取消 A 的配对，让 App 自动选中 B。旧版可能持续显示离线，退出并重开 App 后 B 才连上。

**原因与修复。** 切换时，若 B 的首次查找或握手遇到可恢复错误，旧逻辑会恢复原设备的连接状态。A 原本就离线，回退后也可能失去重试意图。构建 182 在这条路径保留 B 为目标，结束当前切换，再沿用前台重连流程重试 B。再次点选其他设备时，以最后选择为准。若 A 原本在线，探测 B 失败时仍保留 A 的可用连接。[切换与前台重连](../CodexMobile/CodexMobile/Views/Home/ContentViewModel.swift) · [回归用例](../CodexMobile/CodexMobileTests/ContentViewModelReconnectTests.swift)

**验证边界。** 独立 Swift 验证程序用模拟传输复现了旧逻辑的回退，并验证了手动切换、取消配对后的切换、首次超时后的重试和重试中改选设备。此次未运行 Xcode 测试。真机验收时分别走上述两条路径，全程保持 App 打开，确认两次都能在 B 打开会话、发送消息。若复发，记录两台设备在操作前的状态、所点入口、目标设备的报错和同一分钟的 Bridge/Relay 日志，隐去配对凭证。

## 2026-11-22 · 桌面和手机接续同一条会话

**症状与原因。** 手机能打开旧记录，但看不到桌面的最新回复，发送、压缩或修改思考深度时提示 `active writer` 或 `Could not confirm this task's owner yet`。本次在 Bridge 返回的历史页中找到了手机缺少的回复。问题在于桌面仍通过自己的 `stdio` 子进程写入会话，Bridge 已改连另一个 Codex app-server。旧桌面进程持有该会话的写入锁，手机无法通过新服务订阅并继续这条会话。另一个独立问题是桌面运行时已返回 `high`，Bridge 却把缓存的手机设置 `medium` 覆盖到了响应里。

**复发时按这条路径检查。**

1. 在 Mac 上运行 `codex app-server daemon version`，确认共享服务正在运行并记下 `socketPath`。用 `launchctl getenv CODEX_APP_SERVER_WS_URL` 查看新启动的桌面进程会使用的地址，再核对 Bridge 的 `~/.remodex/daemon-config.json` 中的 `codexEndpoint` 和 `codexEndpointInitialize`。本次两端使用同一个本地 Unix socket，URL 形式为 `ws+unix://localhost<socketPath>:/rpc`，Bridge 的初始化开关为 `true`。
2. 桌面打开故障会话后，用 `lsof -n "$HOME/.codex/thread-writer-locks/<threadId>.lock"` 查持锁 PID，再用 `ps -p <PID> -o pid,ppid,command` 辨认进程。若仍是旧桌面启动的私有 app-server，先等正在执行的任务结束，再完整退出并重开桌面一次，使其读取新配置。重新进入原会话，确认锁已转到共享 daemon。正常使用时，桌面可以一直开着。
3. 若写入已恢复而历史或强度仍有偏差，用同一会话 ID 检查共享服务的 `thread/turns/list` 最新页和 `thread/read` 的 `reasoningEffort`。若历史页已有最新回复，继续检查 iOS 打开会话时的 `thread/resume` 订阅及分页合并。若强度在 Bridge 转发后变旧，检查 `attachToThread` 对运行时数据与缓存更新时间的比较。[iOS 会话打开逻辑](../CodexMobile/CodexMobile/Services/CodexService+Messages.swift) · [Bridge 设置缓存](../phodex-bridge/src/thread-runtime-settings-store.js)

**本次验证。** iPhone 构建 173，Bridge 4.0.14（提交 `8f22a4f`）。桌面重启后，已在原会话确认共享 daemon 持锁，第二个客户端成功执行 `thread/resume`、读到缺少的回复和 `high`。回归时保持桌面打开，在同一会话按「电脑 → 手机 → 电脑」各发一条，核对两端的消息顺序和回复。用户在真机复测后反馈已恢复。

## 2026-11-20 交付记录

| 项目 | 状态 |
| --- | --- |
| iPhone App | 构建 156。个人签名 IPA 放在本机 `~/Documents/Remodex-156-Personal.ipa`，包含文本文件预览页下载按钮。已核对 App 与 widget 构建号、签名、设备授权及 IPA 结构。当前描述文件最早于北京时间 2026-11-26 18:56 到期。 |
| Bridge | `codex/native-host-support` 上的 `babcabe` 对应 [v4.0.6](https://github.com/mitu810/remodex/releases/tag/v4.0.6)。自动更新、手动更新包和全量服务端 ZIP 均取自本 fork。 |
| 本机服务 | 交付时 Mac bridge 已更新到 4.0.6 并连上 relay。常用安装目录是 `~/Documents/remodex-server-kit`，交接时可用 `node phodex-bridge/bin/remodex.js status` 复核。 |
| 发布范围 | GitHub Release 提供服务端 ZIP、bridge 更新 ZIP、更新脚本和 SHA-256 清单。个人签名 IPA 与签名覆盖配置保存在本机。 |

## 近期改动和代码入口

| 功能 | 主要入口 |
| --- | --- |
| 桌面图片和全屏预览 | [history-image.js](../phodex-bridge/src/history-image.js)、[workspace-handler.js](../phodex-bridge/src/workspace-handler.js)、[UserAttachmentViews.swift](../CodexMobile/CodexMobile/Views/Turn/Messages/UserAttachmentViews.swift)、[WorkspaceImagePreview.swift](../CodexMobile/CodexMobile/Views/Turn/Messages/WorkspaceImagePreview.swift) |
| 手机发送普通文件 | [上传与取消](../CodexMobile/CodexMobile/Services/CodexService+AttachmentUploads.swift)、[消息中的文件引用](../CodexMobile/CodexMobile/Models/CodexUserFileEnvelope.swift) |
| 排队、引导与输入建议 | [后续消息设置](../CodexMobile/CodexMobile/Services/CodexService+FollowUpBehavior.swift)读写配对主机的 `desktop.followUpQueueMode`。[建议生成](../CodexMobile/CodexMobile/Services/CodexService+ComposerSuggestion.swift)按设备、会话和已完成的轮次匹配结果。 |
| 手机发送图片 | [TurnAttachmentPipeline.swift](../CodexMobile/CodexMobile/Views/Turn/Composer/TurnAttachmentPipeline.swift)、[CodexImageAttachment.swift](../CodexMobile/CodexMobile/Models/CodexImageAttachment.swift) |
| 连接和设备切换 | [ContentViewModel.swift](../CodexMobile/CodexMobile/Views/Home/ContentViewModel.swift)、[CodexService+Connection.swift](../CodexMobile/CodexMobile/Services/CodexService+Connection.swift) |
| 设置分类、原生搜索和桥接更新 | [SettingsHome.swift](../CodexMobile/CodexMobile/Views/Settings/SettingsHome.swift)、[SettingsNavigation.swift](../CodexMobile/CodexMobile/Views/Settings/SettingsNavigation.swift)、[bridge-release.js](../phodex-bridge/src/bridge-release.js) |
| 实时活动 | [RemodexDisplayIslandCoordinator.swift](../CodexMobile/CodexMobile/Services/RemodexDisplayIslandCoordinator.swift)、[RemodexLockScreenWidget.swift](../CodexMobile/RemodexWidget/RemodexLockScreenWidget.swift) |
| 历史加载和滚动位置 | [CodexService+History.swift](../CodexMobile/CodexMobile/Services/CodexService+History.swift)、[TurnTimelineView.swift](../CodexMobile/CodexMobile/Views/Turn/Timeline/TurnTimelineView.swift) |
| 文本文件原件下载 | [WorkspaceImagePreview.swift](../CodexMobile/CodexMobile/Views/Turn/Messages/WorkspaceImagePreview.swift)、[CodexService+WorkspaceDownloads.swift](../CodexMobile/CodexMobile/Services/CodexService+WorkspaceDownloads.swift)；文本预览页工具栏直接下载到系统「文件」，与普通文件下载页共用操作组件。 |

- 桌面图片按会话和消息识别。原图被替换或不可访问时优先读会话保留的副本。普通文件按工作区或当前会话明确引用的原路径校验。
- 手机端缩略图用于列表。全屏从可用原图或会话副本取图。发送时重新编码照片以剥离定位等元数据。
- 设置搜索使用原生导航栏样式。关闭时保留导航栏位置。实时活动按结果优先，运行中直接展示思考摘要正文或回复片段。
- 历史中同一条输入可能同时有 `response_item` 和原生 `UserMessage`。Bridge 4.0.7（提交 `65eee12`）已将两种记录合并并保留原生消息 ID 与附件。两个不同原生 ID 的输入即使文本相同，也要保留为两条。复核用例在 `phodex-bridge/test/session-jsonl-history.test.js`。
- 加载旧消息要保留当前可见消息的位置。网络变化时应先以保存的设备身份和 relay 地址重连。切换手机查看的设备时，要保留原设备正在进行的会话。

## 本地复核入口

- 验证附件传输时，从仓库根目录运行 `node --test phodex-bridge/test/attachment-upload.test.js`。这项检查使用临时附件目录。
- Windows 和 Linux 的自启动、应用内更新及手机重连需在对应主机复核。先从手机访问该 Relay 的 `/health`，再检查 Bridge 状态，最后打开会话发送消息。各平台命令见[服务端指南](server-install.zh-CN.md)。

交付新版本时更新版本、提交、产物位置和实测结果。保留可用的最新签名 IPA，按包内构建号清理旧包。交接和发布材料中使用示例地址，凭证、证书、配对码和设备标识保存在各自的本地环境。
