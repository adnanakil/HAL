import Foundation

/// Manages session persistence to disk for crash recovery
@MainActor
class SessionPersistence {

    // MARK: - Types

    struct PersistedSession: Codable {
        let sessionId: UUID
        let workingDirectory: String
        var messages: [PersistedMessage]
        var metadata: SessionMetadata
        let createdAt: Date
        var lastUpdatedAt: Date

        struct SessionMetadata: Codable {
            var totalCost: Double
            var messageCount: Int
            var lastCompactionAt: Date?
            var compactionCount: Int
        }
    }

    struct PersistedMessage: Codable {
        let role: String
        let content: MessageContent
        let timestamp: Date

        enum MessageContent: Codable {
            case text(String)
            case blocks([ContentBlock])

            struct ContentBlock: Codable {
                let type: String
                let text: String?
                let id: String?
                let name: String?
                let input: [String: AnyCodable]?
                let toolUseId: String?
                let content: String?
                let isError: Bool?
            }
        }
    }

    // MARK: - Properties

    private let sessionId: UUID
    private let storageDir: URL
    private let sessionFile: URL
    private let transcriptFile: URL

    private var writeQueue = DispatchQueue(label: "session.persistence", qos: .utility)
    private var pendingWrites: [PersistedMessage] = []
    private var writeTimer: Timer?

    // MARK: - Initialization

    init(sessionId: UUID, workingDirectory: URL) {
        self.sessionId = sessionId

        // Store in .claude directory within working directory
        self.storageDir = workingDirectory.appendingPathComponent(".claude/sessions")
        self.sessionFile = storageDir.appendingPathComponent("\(sessionId.uuidString).json")
        self.transcriptFile = storageDir.appendingPathComponent("\(sessionId.uuidString).jsonl")

        // Ensure directory exists
        try? FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
    }

    // MARK: - Session Management

    /// Load existing session from disk
    func loadSession() -> PersistedSession? {
        guard FileManager.default.fileExists(atPath: sessionFile.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: sessionFile)
            let session = try JSONDecoder().decode(PersistedSession.self, from: data)
            return session
        } catch {
            print("Failed to load session: \(error)")
            return nil
        }
    }

    /// Create a new session
    func createSession(workingDirectory: URL) -> PersistedSession {
        let session = PersistedSession(
            sessionId: sessionId,
            workingDirectory: workingDirectory.path,
            messages: [],
            metadata: PersistedSession.SessionMetadata(
                totalCost: 0,
                messageCount: 0,
                lastCompactionAt: nil,
                compactionCount: 0
            ),
            createdAt: Date(),
            lastUpdatedAt: Date()
        )
        saveSession(session)
        return session
    }

    /// Save full session state
    func saveSession(_ session: PersistedSession) {
        writeQueue.async { [sessionFile] in
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(session)
                try data.write(to: sessionFile, options: .atomic)
            } catch {
                print("Failed to save session: \(error)")
            }
        }
    }

    // MARK: - Message Persistence (JSONL Transcript)

    /// Append a message to the transcript (JSONL format for streaming recovery)
    func appendMessage(_ message: [[String: Any]], role: String) {
        let persistedMessage = convertToPersistedMessage(message, role: role)

        // Write immediately to transcript
        writeQueue.async { [transcriptFile] in
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(persistedMessage)
                guard var jsonString = String(data: data, encoding: .utf8) else { return }
                jsonString += "\n"

                if FileManager.default.fileExists(atPath: transcriptFile.path) {
                    let handle = try FileHandle(forWritingTo: transcriptFile)
                    handle.seekToEndOfFile()
                    handle.write(jsonString.data(using: .utf8)!)
                    handle.closeFile()
                } else {
                    try jsonString.write(to: transcriptFile, atomically: true, encoding: .utf8)
                }
            } catch {
                print("Failed to append message: \(error)")
            }
        }
    }

    /// Load transcript from JSONL file
    func loadTranscript() -> [PersistedMessage] {
        guard FileManager.default.fileExists(atPath: transcriptFile.path) else {
            return []
        }

        do {
            let content = try String(contentsOf: transcriptFile, encoding: .utf8)
            let lines = content.components(separatedBy: "\n").filter { !$0.isEmpty }

            let messages = lines.compactMap { line -> PersistedMessage? in
                guard let data = line.data(using: .utf8) else { return nil }

                // Try new format first
                if let message = try? JSONDecoder().decode(PersistedMessage.self, from: data) {
                    return message
                }

                // Try legacy format: {"role":"user","content":{"blocks":{"_0":[{"text":"...","type":"text"}]}}}
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let role = json["role"] as? String {
                    var text = ""

                    // Handle legacy nested blocks format
                    if let contentObj = json["content"] as? [String: Any],
                       let blocks = contentObj["blocks"] as? [String: Any],
                       let blockArray = blocks["_0"] as? [[String: Any]] {
                        text = blockArray.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    }
                    // Handle simple text content
                    else if let contentStr = json["content"] as? String {
                        text = contentStr
                    }

                    if !text.isEmpty {
                        return PersistedMessage(
                            role: role,
                            content: .text(text),
                            timestamp: Date()
                        )
                    }
                }

                return nil
            }
            return messages
        } catch {
            print("Failed to load transcript: \(error)")
            return []
        }
    }

    /// Convert API message format to persisted format
    private func convertToPersistedMessage(_ content: [[String: Any]], role: String) -> PersistedMessage {
        let blocks = content.map { block -> PersistedMessage.MessageContent.ContentBlock in
            PersistedMessage.MessageContent.ContentBlock(
                type: block["type"] as? String ?? "unknown",
                text: block["text"] as? String,
                id: block["id"] as? String,
                name: block["name"] as? String,
                input: (block["input"] as? [String: Any])?.mapValues { AnyCodable($0) },
                toolUseId: block["tool_use_id"] as? String,
                content: block["content"] as? String,
                isError: block["is_error"] as? Bool
            )
        }

        return PersistedMessage(
            role: role,
            content: .blocks(blocks),
            timestamp: Date()
        )
    }

    // MARK: - Recovery

    /// Convert persisted messages back to API format
    func convertToAPIFormat(_ messages: [PersistedMessage]) -> [[String: Any]] {
        return messages.map { message -> [String: Any] in
            var result: [String: Any] = ["role": message.role]

            switch message.content {
            case .text(let text):
                result["content"] = text
            case .blocks(let blocks):
                let apiBlocks = blocks.map { block -> [String: Any] in
                    var apiBlock: [String: Any] = ["type": block.type]
                    if let text = block.text { apiBlock["text"] = text }
                    if let id = block.id { apiBlock["id"] = id }
                    if let name = block.name { apiBlock["name"] = name }
                    if let input = block.input {
                        apiBlock["input"] = input.mapValues { $0.value }
                    }
                    if let toolUseId = block.toolUseId { apiBlock["tool_use_id"] = toolUseId }
                    if let content = block.content { apiBlock["content"] = content }
                    if let isError = block.isError { apiBlock["is_error"] = isError }
                    return apiBlock
                }
                result["content"] = apiBlocks
            }

            return result
        }
    }

    // MARK: - Cleanup

    /// Delete session files
    func deleteSession() {
        try? FileManager.default.removeItem(at: sessionFile)
        try? FileManager.default.removeItem(at: transcriptFile)
    }

    /// List all session IDs in the storage directory
    static func listSessions(in workingDirectory: URL) -> [UUID] {
        let storageDir = workingDirectory.appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: storageDir.path) else {
            return []
        }

        return files.compactMap { filename -> UUID? in
            guard filename.hasSuffix(".json") else { return nil }
            let uuidString = String(filename.dropLast(5)) // Remove .json
            return UUID(uuidString: uuidString)
        }
    }

    /// Find the most recent session for a working directory
    static func findLatestSession(in workingDirectory: URL) -> UUID? {
        let storageDir = workingDirectory.appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: storageDir.path) else {
            return nil
        }

        // Find all session files (.json or .jsonl) and sort by modification date
        let sessionFiles = files.compactMap { filename -> (UUID, Date)? in
            // Accept both .json (metadata) and .jsonl (transcript) files
            let uuidString: String
            if filename.hasSuffix(".json") {
                uuidString = String(filename.dropLast(5)) // Remove .json
            } else if filename.hasSuffix(".jsonl") {
                uuidString = String(filename.dropLast(6)) // Remove .jsonl
            } else {
                return nil
            }

            guard let uuid = UUID(uuidString: uuidString) else { return nil }

            let filePath = storageDir.appendingPathComponent(filename)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath.path),
                  let modDate = attrs[.modificationDate] as? Date else {
                return nil
            }
            return (uuid, modDate)
        }

        // Deduplicate (same UUID might have both .json and .jsonl) and return most recent
        var uniqueSessions: [UUID: Date] = [:]
        for (uuid, date) in sessionFiles {
            if let existing = uniqueSessions[uuid] {
                uniqueSessions[uuid] = max(existing, date)
            } else {
                uniqueSessions[uuid] = date
            }
        }

        // Return the most recently modified session
        return uniqueSessions.sorted { $0.value > $1.value }.first?.key
    }

    /// Create persistence for an existing or new session
    static func forWorkingDirectory(_ workingDirectory: URL) -> (SessionPersistence, UUID, Bool) {
        if let existingId = findLatestSession(in: workingDirectory) {
            let persistence = SessionPersistence(sessionId: existingId, workingDirectory: workingDirectory)
            return (persistence, existingId, true) // true = restored existing
        } else {
            let newId = UUID()
            let persistence = SessionPersistence(sessionId: newId, workingDirectory: workingDirectory)
            return (persistence, newId, false) // false = new session
        }
    }
}

// MARK: - AnyCodable Helper

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            value = string
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case let string as String:
            try container.encode(string)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let bool as Bool:
            try container.encode(bool)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }
}
