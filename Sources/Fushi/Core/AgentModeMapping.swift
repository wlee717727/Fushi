import Foundation

/// 指令入口用的模式名稱 ↔ App 內部的清潔模式。
extension CleaningMode {
    init(agentMode: AgentMode) {
        switch agentMode {
        case .screen: self = .screenB
        case .keyboard: self = .deckC(.keyboardAndTrackpad)
        case .keyboardOnly: self = .deckC(.keyboard)
        case .trackpad: self = .deckC(.trackpad)
        case .all: self = .all
        }
    }

    var agentMode: AgentMode {
        switch self {
        case .screenB: return .screen
        case .deckC(.keyboardAndTrackpad): return .keyboard
        case .deckC(.keyboard): return .keyboardOnly
        case .deckC(.trackpad): return .trackpad
        case .all: return .all
        }
    }
}
