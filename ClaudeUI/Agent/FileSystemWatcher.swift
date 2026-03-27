import Foundation
import Combine

// MARK: - File System Watcher for Proactive Assistance
// Watches for file changes and offers contextual help

@MainActor
class FileSystemWatcher: ObservableObject {
    static let shared = FileSystemWatcher()

    @Published var isWatching = false
    @Published var recentEvents: [FileEvent] = []
    @Published var suggestions: [WatcherSuggestion] = []

    private var watchedPaths: [String: DispatchSourceFileSystemObject] = [:]
    private var dirMonitors: [String: DispatchSourceFileSystemObject] = [:]

    struct FileEvent: Identifiable {
        let id = UUID()
        let timestamp: Date
        let path: String
        let type: EventType
        let content: String?

        enum EventType: String {
            case created, modified, deleted, error
        }
    }

    struct WatcherSuggestion: Identifiable {
        let id = UUID()
        let title: String
        let description: String
        let action: String
        let priority: Int
    }

    private init() {}

    // MARK: - Watch Common Locations

    func startWatchingCommonLocations() {
        let locations = [
            ("~/Downloads", "new_downloads"),
            ("~/Desktop", "desktop_changes"),
            ("~/.hal/inbox", "task_inbox"),
        ]

        for (path, context) in locations {
            let expandedPath = NSString(string: path).expandingTildeInPath
            watchDirectory(expandedPath, context: context)
        }

        isWatching = true
        print("[HAL FileWatcher] Started watching common locations")
    }

    func stopWatching() {
        for (_, source) in watchedPaths {
            source.cancel()
        }
        for (_, source) in dirMonitors {
            source.cancel()
        }
        watchedPaths.removeAll()
        dirMonitors.removeAll()
        isWatching = false
    }

    // MARK: - Directory Watching

    private func watchDirectory(_ path: String, context: String) {
        let fileDescriptor = open(path, O_EVTONLY)
        guard fileDescriptor >= 0 else {
            print("[HAL FileWatcher] Cannot open \(path)")
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .extend, .attrib, .link, .rename, .revoke],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            self?.handleDirectoryChange(path: path, context: context)
        }

        source.setCancelHandler {
            close(fileDescriptor)
        }

        source.resume()
        dirMonitors[path] = source
    }

    private func handleDirectoryChange(path: String, context: String) {
        // Scan for new files
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }

        for file in contents {
            let fullPath = (path as NSString).appendingPathComponent(file)

            // Skip if we've already processed this
            if recentEvents.contains(where: { $0.path == fullPath }) { continue }

            // Get file attributes
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fullPath),
                  let modDate = attrs[.modificationDate] as? Date else { continue }

            // Only process files modified in last 5 seconds
            if Date().timeIntervalSince(modDate) > 5 { continue }

            let event = FileEvent(
                timestamp: Date(),
                path: fullPath,
                type: .created,
                content: nil
            )

            recentEvents.append(event)
            analyzeFileAndSuggest(event, context: context)

            // Keep only recent events
            if recentEvents.count > 50 {
                recentEvents.removeFirst()
            }
        }
    }

    // MARK: - Analysis and Suggestions

    private func analyzeFileAndSuggest(_ event: FileEvent, context: String) {
        let filename = (event.path as NSString).lastPathComponent
        let ext = (filename as NSString).pathExtension.lowercased()

        switch context {
        case "new_downloads":
            analyzeDownload(filename: filename, ext: ext, path: event.path)

        case "desktop_changes":
            analyzeDesktopFile(filename: filename, ext: ext, path: event.path)

        case "task_inbox":
            // Task inbox is handled by TaskInboxWatcher
            break

        default:
            break
        }
    }

    private func analyzeDownload(filename: String, ext: String, path: String) {
        switch ext {
        case "dmg", "pkg":
            suggestions.append(WatcherSuggestion(
                title: "New Installer Downloaded",
                description: "'\(filename)' - Want me to install it?",
                action: "install_app:\(path)",
                priority: 2
            ))

        case "zip", "tar", "gz", "rar":
            suggestions.append(WatcherSuggestion(
                title: "Archive Downloaded",
                description: "'\(filename)' - Want me to extract it?",
                action: "extract_archive:\(path)",
                priority: 3
            ))

        case "pdf":
            suggestions.append(WatcherSuggestion(
                title: "PDF Downloaded",
                description: "'\(filename)' - Want me to summarize it?",
                action: "summarize_pdf:\(path)",
                priority: 3
            ))

        case "csv", "xlsx", "xls":
            suggestions.append(WatcherSuggestion(
                title: "Spreadsheet Downloaded",
                description: "'\(filename)' - Want me to analyze it?",
                action: "analyze_spreadsheet:\(path)",
                priority: 3
            ))

        case "py", "js", "ts", "swift", "rs", "go":
            suggestions.append(WatcherSuggestion(
                title: "Code File Downloaded",
                description: "'\(filename)' - Want me to review it?",
                action: "review_code:\(path)",
                priority: 3
            ))

        default:
            break
        }

        // Notify for large files
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size > 100_000_000 { // 100MB
            suggestions.append(WatcherSuggestion(
                title: "Large File Downloaded",
                description: "'\(filename)' is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))",
                action: "info",
                priority: 4
            ))
        }
    }

    private func analyzeDesktopFile(filename: String, ext: String, path: String) {
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp":
            // Check if it looks like a screenshot
            if filename.lowercased().contains("screenshot") || filename.lowercased().contains("screen shot") {
                suggestions.append(WatcherSuggestion(
                    title: "Screenshot Saved",
                    description: "Want me to analyze what's in the screenshot?",
                    action: "analyze_screenshot:\(path)",
                    priority: 2
                ))
            }

        case "txt", "md":
            suggestions.append(WatcherSuggestion(
                title: "Note Created",
                description: "'\(filename)' - Want me to organize or expand on it?",
                action: "process_note:\(path)",
                priority: 4
            ))

        default:
            break
        }
    }

    // MARK: - Error Log Watching

    func watchForErrors(in logPath: String) {
        let fileDescriptor = open(logPath, O_EVTONLY | O_RDONLY)
        guard fileDescriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .extend],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            self?.checkLogForErrors(logPath)
        }

        source.setCancelHandler {
            close(fileDescriptor)
        }

        source.resume()
        watchedPaths[logPath] = source
    }

    private func checkLogForErrors(_ path: String) {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return }

        // Get last 20 lines
        let lines = content.components(separatedBy: .newlines).suffix(20)

        for line in lines {
            let lower = line.lowercased()
            if lower.contains("error") || lower.contains("exception") || lower.contains("failed") || lower.contains("fatal") {
                suggestions.append(WatcherSuggestion(
                    title: "Error Detected",
                    description: String(line.prefix(100)),
                    action: "debug_error:\(line)",
                    priority: 1
                ))
                break
            }
        }
    }

    // MARK: - Clear Suggestions

    func dismissSuggestion(_ suggestion: WatcherSuggestion) {
        suggestions.removeAll { $0.id == suggestion.id }
    }

    func clearAllSuggestions() {
        suggestions.removeAll()
    }
}

// MARK: - Terminal Output Watcher

@MainActor
class TerminalOutputWatcher: ObservableObject {
    static let shared = TerminalOutputWatcher()

    @Published var lastError: String?
    @Published var errorSuggestion: String?

    private var outputBuffer: [String] = []

    private init() {}

    func appendOutput(_ text: String) {
        outputBuffer.append(text)

        // Keep buffer limited
        if outputBuffer.count > 100 {
            outputBuffer.removeFirst(50)
        }

        // Check for errors
        detectErrors(in: text)
    }

    private func detectErrors(in text: String) {
        let errorPatterns: [(pattern: String, suggestion: String)] = [
            ("command not found", "The command doesn't exist. Want me to find an alternative or install it?"),
            ("permission denied", "Permission issue detected. Try with sudo or check file permissions?"),
            ("no such file or directory", "File not found. Want me to search for it or create it?"),
            ("connection refused", "Network connection failed. Check if the service is running?"),
            ("npm ERR!", "NPM error detected. Want me to help fix the dependency issue?"),
            ("SyntaxError", "Syntax error in code. Want me to review and fix it?"),
            ("TypeError", "Type error detected. Want me to analyze the code?"),
            ("ModuleNotFoundError", "Missing Python module. Want me to install it?"),
            ("ENOENT", "File system error. The path might not exist."),
            ("EACCES", "Access denied. Check permissions or try sudo."),
            ("fatal:", "Git error. Want me to help resolve it?"),
            ("Build failed", "Build failed. Want me to analyze the errors?"),
            ("test.*failed", "Tests failing. Want me to investigate?"),
        ]

        let lower = text.lowercased()
        for (pattern, suggestion) in errorPatterns {
            if lower.contains(pattern.lowercased()) || text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                lastError = text
                errorSuggestion = suggestion
                return
            }
        }
    }

    func clearError() {
        lastError = nil
        errorSuggestion = nil
    }
}
