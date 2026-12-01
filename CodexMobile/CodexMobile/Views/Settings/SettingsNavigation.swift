// Purpose: Defines settings categories and the searchable controls inside them.

import Foundation

enum SettingsCategory: CaseIterable, Hashable {
    case appearance
    case notifications
    case devices
    case accounts
    case conversation
    case about

    var title: String {
        switch self {
        case .appearance: String(localized: "Appearance & Language")
        case .notifications: String(localized: "Notifications & Voice")
        case .devices: String(localized: "Devices & Bridge")
        case .accounts: String(localized: "Accounts & Usage")
        case .conversation: String(localized: "Chats & Models")
        case .about: String(localized: "About")
        }
    }

    var icon: String {
        switch self {
        case .appearance: "paintbrush"
        case .notifications: "bell"
        case .devices: "desktopcomputer"
        case .accounts: "person.crop.circle"
        case .conversation: "bubble.left.and.bubble.right"
        case .about: "info.circle"
        }
    }
}

enum SettingsSearchAnchor: Hashable {
    case language, font, fontSize, layout, bubble, glass, pet
    case notifications, voice
    case connections, deviceName, keepAwake, bridgeVersion, terminalCommands
    case usage, subscription
    case model, reasoning, speed, access, gitWriter, followUpBehavior, history
    case appVersion, help, support, privacy, terms
}

enum SettingsDestination: Hashable {
    case category(SettingsCategory, focus: SettingsSearchAnchor? = nil)
    case credentials
    case archivedChats
}

struct SettingsSearchEntry: Identifiable {
    let title: String
    let category: SettingsCategory
    let keywords: String
    let destination: SettingsDestination

    var id: String { "\(category)-\(title)" }

    func matches(_ words: [Substring]) -> Bool {
        let text = "\(title) \(keywords)"
        return words.allSatisfy { text.localizedStandardContains(String($0)) }
    }

    static let all: [Self] = [
        .control(String(localized: "Language"), .appearance, .language, "语言 多语言 中文 英语 English Chinese"),
        .control(String(localized: "Font"), .appearance, .font, "字体 字体样式 typeface typography"),
        .control(String(localized: "Font Size"), .appearance, .fontSize, "字号 字体大小 文字大小 大字 font size text size"),
        .control(String(localized: "Conversation Layout"), .appearance, .layout, "聊天布局 会话布局 输入框 大小 composer"),
        .control(String(localized: "Message Bubble"), .appearance, .bubble, "气泡颜色 主题 color"),
        .control(String(localized: "Liquid Glass"), .appearance, .glass, "液态玻璃 透明"),
        .control(String(localized: "Companion Pet"), .appearance, .pet, "宠物 伙伴 pet"),
        .control(String(localized: "Notifications"), .notifications, .notifications, "通知 提醒 推送 权限 alerts push"),
        .control(String(localized: "Voice Transcription"), .notifications, .voice, "语音 转写 听写 麦克风 dictation transcription"),
        .control(String(localized: "Connections"), .devices, .connections, "当前设备 切换设备 配对设备 配对码 扫码 switch pair QR"),
        .control(String(localized: "Edit Device Name"), .devices, .deviceName, "设备名称 电脑名称 重命名 nickname rename"),
        .control(String(localized: "Keep device reachable"), .devices, .keepAwake, "设备可达 保持唤醒 防休眠 awake sleep"),
        .control(String(localized: "Bridge Version"), .devices, .bridgeVersion, "桥接 检查更新 桥接更新 版本 GitHub release upgrade"),
        .control(String(localized: "Terminal Commands"), .devices, .terminalCommands, "命令行 终端 启动 修复 CLI"),
        .control(String(localized: "Remaining Usage"), .accounts, .usage, "额度 用量 余量 限额 重置时间 积分 quota rate limits credits"),
        Self(title: String(localized: "Codex Accounts"), category: .accounts,
             keywords: "凭证 导入 续期 账号管理 auth.json credential import renew", destination: .credentials),
        Self(title: String(localized: "Query Usage via Bridge"), category: .accounts,
             keywords: "额度查询 查询方式 手机直查 服务端 phone query source server", destination: .credentials),
        .control(String(localized: "Subscription"), .accounts, .subscription, "订阅 兑换 subscription redeem"),
        .control(String(localized: "Model"), .conversation, .model, "默认模型 composer defaults"),
        .control(String(localized: "Reasoning"), .conversation, .reasoning, "推理强度 思考深度 effort"),
        .control(String(localized: "Speed"), .conversation, .speed, "速度 快速 服务等级 fast service tier"),
        .control(String(localized: "Access"), .conversation, .access, "访问权限 完全访问 沙箱 permissions sandbox"),
        .control(String(localized: "Git Writer"), .conversation, .gitWriter, "提交信息 文案模型 commit pull request"),
        .control(String(localized: "Follow-up behavior"), .conversation, .followUpBehavior, "排队 引导 queue steer"),
        .control(String(localized: "Load Size"), .conversation, .history, "旧消息 历史消息 历史加载量 分页 older messages history"),
        Self(title: String(localized: "Archived Chats"), category: .conversation,
             keywords: "归档 已归档 本地 archived", destination: .archivedChats),
        .control(String(localized: "App Version"), .about, .appVersion, "软件版本 构建 build"),
        .control(String(localized: "How Remodex Works"), .about, .help, "使用帮助 工作原理 guide help"),
        .control(String(localized: "Chat & Support"), .about, .support, "联系支持 反馈 feedback"),
        .control(String(localized: "Privacy Policy"), .about, .privacy, "隐私"),
        .control(String(localized: "Terms of Use"), .about, .terms, "使用条款")
    ]

    private static func control(
        _ title: String, _ category: SettingsCategory, _ focus: SettingsSearchAnchor, _ keywords: String
    ) -> Self {
        Self(title: title, category: category, keywords: keywords, destination: .category(category, focus: focus))
    }
}
