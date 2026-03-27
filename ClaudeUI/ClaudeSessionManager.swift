import Foundation
import Combine

class ClaudeSessionManager: ObservableObject {
    @Published var sessions: [ClaudeSession] = []
    @Published var selectedSessionID: UUID?

    private let sessionsFileURL: URL

    init() {
        // Set up persistence location
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let claudeUIDir = appSupport.appendingPathComponent("ClaudeUI")
        try? FileManager.default.createDirectory(at: claudeUIDir, withIntermediateDirectories: true)
        self.sessionsFileURL = claudeUIDir.appendingPathComponent("sessions.json")

        // Load saved sessions
        loadSessions()

        // Ensure known projects are always available
        ensureKnownProjects()

        // If no sessions, create default ones for known projects
        if sessions.isEmpty {
            let knownProjects = [
                "/Documents/Projects/ShoppingAI",
                "/Documents/Projects/ClaudeUI"
            ]

            for projectPath in knownProjects {
                let fullPath = NSHomeDirectory() + projectPath
                let url = URL(fileURLWithPath: fullPath)
                if FileManager.default.fileExists(atPath: fullPath) {
                    _ = createSession(workingDirectory: url)
                }
            }

            // If still no sessions (no known projects exist), create a generic one
            if sessions.isEmpty {
                _ = createSession()
            }
        }
    }

    @discardableResult
    func createSession(workingDirectory: URL? = nil) -> ClaudeSession {
        let title = workingDirectory?.lastPathComponent ?? "Terminal \(sessions.count + 1)"
        let session = ClaudeSession(title: title, workingDirectory: workingDirectory)
        sessions.insert(session, at: 0)
        saveSessions()
        return session
    }

    func removeSession(_ id: UUID) {
        sessions.removeAll { $0.id == id }

        // If we removed the selected session, clear selection
        if selectedSessionID == id {
            selectedSessionID = nil
        }

        // If no sessions left, create a new one
        if sessions.isEmpty {
            let newSession = createSession()
            selectedSessionID = newSession.id
        }

        saveSessions()
    }

    private func ensureKnownProjects() {
        let knownProjects = [
            "/Documents/Projects/ShoppingAI",
            "/Documents/Projects/ClaudeUI"
        ]

        for projectPath in knownProjects {
            let fullPath = NSHomeDirectory() + projectPath
            let url = URL(fileURLWithPath: fullPath)

            // Check if this project already has a session
            let alreadyExists = sessions.contains { $0.workingDirectory == fullPath }

            if !alreadyExists && FileManager.default.fileExists(atPath: fullPath) {
                _ = createSession(workingDirectory: url)
            }
        }
    }

    func updateSession(_ id: UUID, title: String? = nil, lastMessage: String? = nil, isActive: Bool? = nil) {
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            if let title = title {
                sessions[index].title = title
            }
            if let lastMessage = lastMessage {
                sessions[index].lastMessagePreview = lastMessage
            }
            if let isActive = isActive {
                sessions[index].isActive = isActive
            }
            saveSessions()
        }
    }

    // MARK: - Persistence

    private func saveSessions() {
        do {
            let data = try JSONEncoder().encode(sessions)
            try data.write(to: sessionsFileURL)
        } catch {
            print("Failed to save sessions: \(error)")
        }
    }

    private func loadSessions() {
        guard FileManager.default.fileExists(atPath: sessionsFileURL.path) else { return }
        do {
            let data = try Data(contentsOf: sessionsFileURL)
            sessions = try JSONDecoder().decode([ClaudeSession].self, from: data)
        } catch {
            print("Failed to load sessions: \(error)")
        }
    }
}