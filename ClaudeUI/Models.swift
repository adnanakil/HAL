import Foundation

struct ClaudeSession: Identifiable, Codable {
    let id: UUID
    var title: String
    var lastMessagePreview: String
    var isActive: Bool
    let createdAt: Date
    var workingDirectory: String?
    var isRunning: Bool = false

    init(id: UUID = UUID(), title: String = "New Terminal", workingDirectory: URL? = nil) {
        self.id = id
        self.title = title
        self.lastMessagePreview = "No messages yet"
        self.isActive = false
        self.createdAt = Date()
        self.workingDirectory = workingDirectory?.path
    }
}

struct ChatMessage: Identifiable, Codable {
    let id: UUID
    var content: String
    let isUser: Bool
    let timestamp: Date

    init(id: UUID = UUID(), content: String, isUser: Bool, timestamp: Date = Date()) {
        self.id = id
        self.content = content
        self.isUser = isUser
        self.timestamp = timestamp
    }
}