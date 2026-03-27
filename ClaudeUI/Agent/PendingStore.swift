import Foundation

// MARK: - Pending Item Model

enum PendingType: String, Codable {
    case email, text, web, other
}

enum PendingStatus: String, Codable {
    case awaiting, received, expired, cancelled
}

struct PendingItem: Identifiable, Codable {
    let id: UUID
    var type: PendingType
    var recipient: String
    var subject: String
    var channel: String
    var channelDetail: String
    var sentAt: Date
    var context: String
    var expectedResponse: String
    var status: PendingStatus
    var resolvedAt: Date?
    var resolution: String?
}

// MARK: - Pending Store

/// Manages persistent tracking of items HAL is waiting for responses on.
/// Stores to ~/.hal/pending.json (global, not per-project).
class PendingStore {

    private var items: [PendingItem] = []
    private let storageURL: URL

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.storageURL = home.appendingPathComponent(".hal/pending.json")
        load()
    }

    // MARK: - CRUD

    @discardableResult
    func add(
        type: PendingType,
        recipient: String,
        subject: String,
        channel: String,
        channelDetail: String,
        context: String,
        expectedResponse: String
    ) -> PendingItem {
        let item = PendingItem(
            id: UUID(),
            type: type,
            recipient: recipient,
            subject: subject,
            channel: channel,
            channelDetail: channelDetail,
            sentAt: Date(),
            context: context,
            expectedResponse: expectedResponse,
            status: .awaiting,
            resolvedAt: nil,
            resolution: nil
        )
        items.append(item)
        save()
        return item
    }

    func list(activeOnly: Bool = false) -> [PendingItem] {
        if activeOnly {
            return items.filter { $0.status == .awaiting }
        }
        return items
    }

    func resolve(id: UUID, resolution: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        items[index].status = .received
        items[index].resolvedAt = Date()
        items[index].resolution = resolution
        save()
        return true
    }

    func cancel(id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        items[index].status = .cancelled
        items[index].resolvedAt = Date()
        save()
        return true
    }

    // MARK: - System Prompt Summary

    /// Returns a formatted string for injection into the system prompt.
    /// Empty string if nothing is pending.
    func getActiveSummary() -> String {
        let active = items.filter { $0.status == .awaiting }
        guard !active.isEmpty else { return "" }

        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"

        var lines: [String] = []
        lines.append("You are currently waiting for the following responses. When asked to check for responses,")
        lines.append("use the appropriate agent (Email Agent, Texting Agent) to check these specific items.\n")

        for (i, item) in active.enumerated() {
            let typeLabel = item.type.rawValue.uppercased()
            let dateStr = formatter.string(from: item.sentAt)
            lines.append("\(i + 1). **\(typeLabel)** to \(item.recipient) (\(item.channelDetail)) — sent \(dateStr)")
            lines.append("   Subject: \(item.subject)")
            lines.append("   Waiting for: \(item.expectedResponse)")
            lines.append("")
        }

        lines.append("Use the `pending` tool with action \"resolve\" when a response is found.")

        return lines.joined(separator: "\n")
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            items = try decoder.decode([PendingItem].self, from: data)
        } catch {
            print("[PendingStore] Failed to load: \(error)")
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(items)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            print("[PendingStore] Failed to save: \(error)")
        }
    }

    // MARK: - Tool Execution

    func executeTool(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter. Use: add, list, resolve, cancel, check")
        }

        switch action {
        case "add":
            guard let typeStr = input["type"]?.stringValue,
                  let type = PendingType(rawValue: typeStr) else {
                return .error("Missing or invalid 'type'. Use: email, text, web, other")
            }
            let recipient = input["recipient"]?.stringValue ?? "Unknown"
            let subject = input["subject"]?.stringValue ?? "No subject"
            let channelDetail = input["channel_detail"]?.stringValue ?? ""
            let context = input["context"]?.stringValue ?? ""
            let expectedResponse = input["expected_response"]?.stringValue ?? "Any response"

            let channel: String
            switch type {
            case .email: channel = "email"
            case .text: channel = "imessage"
            case .web: channel = "web"
            case .other: channel = "other"
            }

            let item = add(
                type: type,
                recipient: recipient,
                subject: subject,
                channel: channel,
                channelDetail: channelDetail,
                context: context,
                expectedResponse: expectedResponse
            )

            return .success("Pending item added (ID: \(item.id.uuidString)).\nTracking \(type.rawValue) to \(recipient) — \(subject)")

        case "list":
            let activeOnly = input["active_only"]?.boolValue ?? true
            let items = list(activeOnly: activeOnly)
            if items.isEmpty {
                return .success(activeOnly ? "No pending items awaiting response." : "No pending items found.")
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "MMM d, h:mm a"
            var output = "Pending items (\(items.count)):\n\n"
            for item in items {
                let status = item.status.rawValue.uppercased()
                output += "[\(status)] \(item.type.rawValue.uppercased()) to \(item.recipient)\n"
                output += "  Subject: \(item.subject)\n"
                output += "  Channel: \(item.channelDetail)\n"
                output += "  Sent: \(formatter.string(from: item.sentAt))\n"
                output += "  Waiting for: \(item.expectedResponse)\n"
                output += "  ID: \(item.id.uuidString)\n\n"
            }
            return .success(output)

        case "resolve":
            guard let idStr = input["id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                return .error("Missing or invalid 'id' parameter (UUID string)")
            }
            let resolution = input["resolution"]?.stringValue ?? "Response received"
            if resolve(id: id, resolution: resolution) {
                return .success("Pending item resolved: \(resolution)")
            }
            return .error("Pending item not found with ID: \(idStr)")

        case "cancel":
            guard let idStr = input["id"]?.stringValue,
                  let id = UUID(uuidString: idStr) else {
                return .error("Missing or invalid 'id' parameter (UUID string)")
            }
            if cancel(id: id) {
                return .success("Pending item cancelled.")
            }
            return .error("Pending item not found with ID: \(idStr)")

        case "check":
            let summary = getActiveSummary()
            if summary.isEmpty {
                return .success("No pending items awaiting response.")
            }
            return .success(summary)

        default:
            return .error("Unknown action '\(action)'. Use: add, list, resolve, cancel, check")
        }
    }
}
