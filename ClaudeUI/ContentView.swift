import SwiftUI
import Combine
import Network
import UserNotifications
import Contacts

private func smsLog(_ message: String) {
    print("[HAL SMS] \(message)")
    let logFile = URL(fileURLWithPath: "/tmp/hal_debug.log")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[SMS \(timestamp)] \(message)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFile.path) {
            if let handle = try? FileHandle(forWritingTo: logFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: logFile)
        }
    }
}

// MARK: - Simple Daemon Manager (inline for now)

@MainActor
class SimpleDaemonManager: ObservableObject {
    static let shared = SimpleDaemonManager()

    @Published var isRunning = false
    @Published var port: UInt16 = 9999

    private var listener: NWListener?

    // Per-phone-number agents and sessions — each SMS user gets their own agent and sidebar session
    var smsAgents: [String: Agent] = [:]
    var smsSessionIDs: [String: UUID] = [:]
    // Session manager reference for creating SMS sessions in the sidebar
    weak var sessionManager: ClaudeSessionManager?
    // Cache of phone number → contact name lookups
    private var contactNameCache: [String: String] = [:]

    // WDA iMessage bridge
    let wdaBridge = WDAMessageBridge.shared

    // Twilio credentials for sending replies asynchronously
    private let twilioAccountSid = ProcessInfo.processInfo.environment["TWILIO_ACCOUNT_SID"] ?? ""
    private let twilioAuthToken = ProcessInfo.processInfo.environment["TWILIO_AUTH_TOKEN"] ?? ""
    private let twilioFromNumber = ProcessInfo.processInfo.environment["TWILIO_PHONE_NUMBER"] ?? ""

    func start() {
        guard !isRunning else { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)

            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        print("[HAL] Daemon listening on port \(self?.port ?? 0)")
                    case .failed, .cancelled:
                        self?.isRunning = false
                    default: break
                    }
                }
            }

            listener?.newConnectionHandler = { connection in
                self.handleConnection(connection)
            }

            listener?.start(queue: .main)

            // Start WDA iMessage bridge
            wdaBridge.daemonManager = self
            wdaBridge.startPolling()
        } catch {
            print("[HAL] Daemon failed: \(error)")
        }
    }

    func stop() {
        wdaBridge.stopPolling()
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        smsLog("New connection received")
        // Accumulate data until we have the full HTTP request (headers + body)
        var accumulated = Data()
        func readMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, _ in
                if let data = data {
                    accumulated.append(data)
                    smsLog("Read \(data.count) bytes (total: \(accumulated.count), isComplete: \(isComplete))")
                }

                guard let requestSoFar = String(data: accumulated, encoding: .utf8) else {
                    connection.cancel()
                    return
                }

                // Check if we have the full request: headers must be complete and body must match Content-Length
                let headerBodySplit = requestSoFar.range(of: "\r\n\r\n")
                guard let splitRange = headerBodySplit else {
                    // Haven't received all headers yet — keep reading
                    if !isComplete { readMore() } else { connection.cancel() }
                    return
                }

                let headers = String(requestSoFar[requestSoFar.startIndex..<splitRange.lowerBound])
                let bodyStart = requestSoFar[splitRange.upperBound...]
                let bodyBytes = bodyStart.utf8.count

                // Parse Content-Length to know how much body to expect
                var expectedLength = 0
                for line in headers.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        expectedLength = Int(val) ?? 0
                        break
                    }
                }

                if bodyBytes < expectedLength && !isComplete {
                    // Body not fully received yet — keep reading
                    readMore()
                    return
                }

                // Full request received — process it
                let request = requestSoFar
                let firstLine = request.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.components(separatedBy: " ")
                let method = parts.count >= 1 ? parts[0] : ""
                let path = parts.count >= 2 ? parts[1] : ""

                if method == "POST" && path == "/sms" {
                    Task { @MainActor in
                        self.handleIncomingSMS(request: request, connection: connection)
                    }
                    return
                }

                // Default response
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nHAL Daemon Active"
                connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })

                // Post notification with task from POST body
                if request.contains("POST") {
                    let lines = request.components(separatedBy: "\r\n")
                    if let emptyIdx = lines.firstIndex(of: ""), emptyIdx + 1 < lines.count {
                        let body = lines.dropFirst(emptyIdx + 1).joined(separator: "\n")
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: NSNotification.Name("HALQuickAction"), object: body)
                        }
                    }
                }
            }
        }
        readMore()
    }

    // MARK: - SMS Handling

    func handleIncomingSMS(request: String, connection: NWConnection) {
        smsLog("=== Incoming request (\(request.count) chars) ===")
        smsLog("First 200 chars: \(String(request.prefix(200)))")

        // Extract body: everything after the \r\n\r\n header separator
        var body = ""
        if let range = request.range(of: "\r\n\r\n") {
            body = String(request[range.upperBound...])
        }

        smsLog("Extracted body (\(body.count) chars): \(String(body.prefix(300)))")

        let params = Self.parseFormBody(body)
        smsLog("Parsed params: \(params.keys.sorted())")
        guard let from = params["From"] else {
            smsLog("ERROR: No 'From' field found in params!")
            Self.sendTwiMLResponse(connection, message: "Sorry, I couldn't read your message.")
            return
        }

        // Build the full message: Body text + any MMS media URLs
        // iOS splits text+link into separate messages or sends links as MMS media
        var messageParts: [String] = []
        if let textBody = params["Body"], !textBody.isEmpty {
            messageParts.append(textBody)
        }

        // Twilio sends MMS media as MediaUrl0, MediaUrl1, etc.
        for i in 0..<10 {
            if let mediaUrl = params["MediaUrl\(i)"] {
                messageParts.append(mediaUrl)
            }
        }

        let messageBody = messageParts.joined(separator: "\n")
        guard !messageBody.isEmpty else {
            // Empty message (no body and no media) — ack silently
            Self.sendTwiMLResponse(connection, message: "")
            return
        }

        smsLog("Incoming from \(from): \(messageBody)")

        // Respond to Twilio immediately with empty TwiML (prevents timeout/retry)
        Self.sendTwiMLResponse(connection, message: "")

        // Process the message async and reply via Twilio REST API
        Task {
            await self.handleSMS(from: from, message: messageBody)
        }
    }

    private func handleSMS(from phoneNumber: String, message: String) async {
        let agent = getOrCreateAgent(for: phoneNumber)
        let sanitized = phoneNumber.filter { $0.isNumber }

        // Prepend sender identity so HAL knows who texted
        let contactName = lookupContactName(for: phoneNumber)
        let senderName = contactName ?? phoneNumber
        let senderLabel = contactName != nil ? "\(senderName) (\(phoneNumber))" : phoneNumber

        // Ensure SMS session exists in sidebar with sender info
        ensureSMSSession(for: phoneNumber, contactName: contactName)
        let fullMessage = """
            [SMS from \(senderLabel)]
            IMPORTANT: You are responding via SMS. Just reply with your text response directly — the SMS system will deliver it automatically. Do NOT use delegate, text_message, or any messaging tools to reply. Your text output IS the SMS reply. Keep responses SHORT — max 3-4 sentences or a few brief bullet points. No emojis, no markdown headers, no code blocks. Think text message, not essay.

            \(message)
            """

        // Use AsyncStream to bridge Combine events to async/await
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var gotResponse = false

        let cancellable = agent.eventPublisher.sink { event in
            switch event {
            case .response(let text):
                gotResponse = true
                continuation.yield(text)
            case .completed(let result):
                if !gotResponse {
                    continuation.yield(result.response)
                }
                continuation.finish()
            case .error(let err):
                continuation.yield("Sorry, I hit an error: \(err)")
                continuation.finish()
            default:
                break
            }
        }

        // Run agent and collect response in a detached task to avoid main actor contention
        // agent.run() needs main actor for @Published updates; we can't block main actor waiting for the stream
        let smsAgent = agent
        let msg = fullMessage
        let sid = twilioAccountSid
        let token = twilioAuthToken
        let fromNum = twilioFromNumber
        let smsSessionId = smsSessionIDs[sanitized]
        let sm = sessionManager

        Task.detached {
            // Start the agent on main actor
            Task { @MainActor in
                await smsAgent.run(msg)
            }

            // 120-second timeout
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                continuation.yield("Sorry, I took too long to respond. Please try again.")
                continuation.finish()
            }

            var responseText = ""
            for await text in stream {
                responseText = text
                break
            }

            timeoutTask.cancel()
            cancellable.cancel()

            let reply = Self.sanitizeForSMS(responseText)
            smsLog("Sending reply to \(phoneNumber): \(String(reply.prefix(100)))...")

            // Send via Twilio REST API
            let urlString = "https://api.twilio.com/2010-04-01/Accounts/\(sid)/Messages.json"
            guard let url = URL(string: urlString) else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            let credentials = "\(sid):\(token)"
            let base64 = Data(credentials.utf8).base64EncodedString()
            request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let encFrom = fromNum.addingPercentEncoding(withAllowedCharacters: allowed) ?? fromNum
            let encTo = phoneNumber.addingPercentEncoding(withAllowedCharacters: allowed) ?? phoneNumber
            let encBody = reply.addingPercentEncoding(withAllowedCharacters: allowed) ?? reply
            request.httpBody = "From=\(encFrom)&To=\(encTo)&Body=\(encBody)".data(using: .utf8)
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let httpResponse = response as? HTTPURLResponse {
                    if httpResponse.statusCode >= 200 && httpResponse.statusCode < 300 {
                        smsLog("Reply sent successfully to \(phoneNumber)")
                        // Update session preview in sidebar
                        if let sid = smsSessionId, let sm = sm {
                            Task { @MainActor in
                                sm.updateSession(sid, lastMessage: "SMS: \(String(reply.prefix(80)))")
                            }
                        }
                    } else {
                        let body = String(data: data, encoding: .utf8) ?? "unknown"
                        smsLog("Twilio API error \(httpResponse.statusCode): \(body)")
                    }
                }
            } catch {
                smsLog("Failed to send SMS: \(error)")
            }
        }
    }

    /// Get or create an agent for a specific phone number
    func getOrCreateAgent(for phoneNumber: String) -> Agent {
        // Strip non-digit chars for directory name
        let sanitized = phoneNumber.filter { $0.isNumber }
        if let existing = smsAgents[sanitized] { return existing }

        let smsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hal/sms/\(sanitized)")
        try? FileManager.default.createDirectory(at: smsDir, withIntermediateDirectories: true)

        var config = AgentConfig()
        config.maxIterations = 30

        let agent = Agent(workingDirectory: smsDir, config: config)
        agent.selectedProvider = .gemini
        agent.selectedGeminiModel = .pro3
        smsAgents[sanitized] = agent

        smsLog("Created agent for \(phoneNumber) at \(smsDir.path)")
        return agent
    }

    /// Ensure there's a sidebar session for this phone number
    func ensureSMSSession(for phoneNumber: String, contactName: String?) {
        let sanitized = phoneNumber.filter { $0.isNumber }
        guard let sm = sessionManager else { return }
        let smsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hal/sms/\(sanitized)").path

        // Check if session already exists for this phone
        if let existing = sm.sessions.first(where: { $0.workingDirectory == smsPath }) {
            smsSessionIDs[sanitized] = existing.id
            // Update title if we now have a contact name
            let title = contactName ?? phoneNumber
            sm.updateSession(existing.id, title: title)
            return
        }

        // Create a new session
        let session = sm.createSession(workingDirectory: URL(fileURLWithPath: smsPath))
        let title = contactName ?? phoneNumber
        sm.updateSession(session.id, title: title)
        smsSessionIDs[sanitized] = session.id
        smsLog("Created SMS session for \(title): \(session.id)")
    }

    // MARK: - SMS Helpers

    private static func parseFormBody(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in body.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            guard kv.count == 2 else { continue }
            let key = kv[0].removingPercentEncoding ?? kv[0]
            let value = kv[1]
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? kv[1]
            result[key] = value
        }
        return result
    }

    private static func sendTwiMLResponse(_ connection: NWConnection, message: String) {
        let twiml: String
        if message.isEmpty {
            twiml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Response/>"
        } else {
            let escaped = message
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            twiml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Response><Message>\(escaped)</Message></Response>"
        }
        let httpResponse = "HTTP/1.1 200 OK\r\nContent-Type: text/xml\r\nContent-Length: \(twiml.utf8.count)\r\nConnection: close\r\n\r\n\(twiml)"
        connection.send(content: httpResponse.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Look up a contact name from the phone number via macOS Contacts
    func lookupContactName(for phoneNumber: String) -> String? {
        if let cached = contactNameCache[phoneNumber] { return cached.isEmpty ? nil : cached }

        let store = CNContactStore()
        let keysToFetch: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor
        ]

        // Normalize: strip non-digits for matching
        let digits = phoneNumber.filter { $0.isNumber }

        do {
            let request = CNContactFetchRequest(keysToFetch: keysToFetch)
            var foundName: String?
            try store.enumerateContacts(with: request) { contact, stop in
                for phone in contact.phoneNumbers {
                    let contactDigits = phone.value.stringValue.filter { $0.isNumber }
                    // Match last 10 digits (handles country code differences)
                    let matchLength = min(10, min(digits.count, contactDigits.count))
                    if matchLength > 0 && digits.suffix(matchLength) == contactDigits.suffix(matchLength) {
                        let name = contact.nickname.isEmpty
                            ? "\(contact.givenName) \(contact.familyName)".trimmingCharacters(in: .whitespaces)
                            : contact.nickname
                        if !name.isEmpty {
                            foundName = name
                            stop.pointee = true
                        }
                        return
                    }
                }
            }
            contactNameCache[phoneNumber] = foundName ?? ""
            return foundName
        } catch {
            print("[HAL SMS] Contacts lookup failed: \(error)")
            contactNameCache[phoneNumber] = ""
            return nil
        }
    }

    nonisolated private static func sanitizeForSMS(_ text: String) -> String {
        var cleaned = text
        // Strip markdown formatting
        cleaned = cleaned.replacingOccurrences(of: "**", with: "")
        cleaned = cleaned.replacingOccurrences(of: "__", with: "")
        cleaned = cleaned.replacingOccurrences(of: "~~", with: "")
        cleaned = cleaned.replacingOccurrences(of: "### ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "## ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "# ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "```", with: "")
        cleaned = cleaned.replacingOccurrences(of: "`", with: "")
        // Strip bullet markers
        cleaned = cleaned.replacingOccurrences(of: "•", with: "-")

        // Strip emojis — they force UCS-2 encoding (70 chars/segment instead of 160)
        cleaned = cleaned.unicodeScalars.filter { scalar in
            // Keep ASCII, Latin, common punctuation, and basic symbols
            scalar.value < 0x2600 || (scalar.value >= 0xFE00 && scalar.value <= 0xFE0F)
        }.map { String($0) }.joined()

        // Collapse multiple newlines
        while cleaned.contains("\n\n\n") {
            cleaned = cleaned.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }

        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        // Cap at 900 chars (~6 GSM segments) — carriers reject 10+ segments
        if cleaned.count > 900 {
            cleaned = String(cleaned.prefix(897)) + "..."
        }

        return cleaned
    }
}

// Simple Quick Actions
struct SimpleQuickAction: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    let prompt: String
}

let simpleQuickActions = [
    SimpleQuickAction(name: "Unsubscribe All", icon: "envelope.badge.shield.half.filled", prompt: "Find marketing emails from the last week and unsubscribe from them"),
    SimpleQuickAction(name: "Summarize Inbox", icon: "envelope.open", prompt: "Summarize my unread emails from today"),
    SimpleQuickAction(name: "Daily Briefing", icon: "newspaper", prompt: "Give me a morning briefing: weather, calendar events, and top news"),
    SimpleQuickAction(name: "Debug Error", icon: "ladybug", prompt: "Look at my most recent error and help me fix it"),
]

struct ContentView: View {
    @StateObject private var sessionManager = ClaudeSessionManager()
    @State private var showNewSessionDialog = false
    @State private var newSessionPath = ""

    var body: some View {
        NavigationSplitView {
            SessionListView(
                sessionManager: sessionManager,
                showNewSessionDialog: $showNewSessionDialog
            )
        } detail: {
            SessionDetailView(
                sessionManager: sessionManager
            )
        }
        .sheet(isPresented: $showNewSessionDialog) {
            NewSessionDialog(
                path: $newSessionPath,
                isPresented: $showNewSessionDialog,
                onCreate: { path in
                    let url = path.isEmpty ? nil : URL(fileURLWithPath: path)
                    let session = sessionManager.createSession(workingDirectory: url)
                    sessionManager.selectedSessionID = session.id
                }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("HALNewContext"))) { _ in
            quickNewSession()
        }
        .onAppear {
            // Wire up session manager to daemon so SMS sessions appear in sidebar
            SimpleDaemonManager.shared.sessionManager = sessionManager
        }
    }

    private func quickNewSession() {
        let fm = FileManager.default
        let miscDir = NSHomeDirectory() + "/Documents/Projects/Misc"

        // Create Misc/ if it doesn't exist
        try? fm.createDirectory(atPath: miscDir, withIntermediateDirectories: true)

        // Generate dated folder name
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let baseName = formatter.string(from: Date())

        var folderName = baseName
        var counter = 2
        while fm.fileExists(atPath: miscDir + "/" + folderName) {
            folderName = "\(baseName)-\(counter)"
            counter += 1
        }

        let folderPath = miscDir + "/" + folderName
        try? fm.createDirectory(atPath: folderPath, withIntermediateDirectories: true)

        let url = URL(fileURLWithPath: folderPath)
        let session = sessionManager.createSession(workingDirectory: url)
        sessionManager.selectedSessionID = session.id
    }
}

struct SessionListView: View {
    @ObservedObject var sessionManager: ClaudeSessionManager
    @Binding var showNewSessionDialog: Bool
    @State private var showFolderPicker = false
    @State private var showQuickActions = false
    @ObservedObject var daemon = SimpleDaemonManager.shared

    var body: some View {
        List(selection: $sessionManager.selectedSessionID) {
            // Daemon Status Section
            Section("HAL Daemon") {
                HStack {
                    Circle()
                        .fill(daemon.isRunning ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(daemon.isRunning ? "Port \(daemon.port)" : "Stopped")
                        .font(.caption)
                    Spacer()
                    Button(daemon.isRunning ? "Stop" : "Start") {
                        if daemon.isRunning {
                            daemon.stop()
                        } else {
                            daemon.start()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if daemon.isRunning {
                    Text("curl -X POST localhost:\(daemon.port) -d 'task'")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            // iMessage Status
            Section("iMessage") {
                HStack {
                    Circle()
                        .fill(daemon.wdaBridge.isConnected ? Color.blue : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(daemon.wdaBridge.isPolling ? "iMessage Active" : "iMessage Off")
                        .font(.caption)
                    Spacer()
                    Button(daemon.wdaBridge.isPolling ? "Stop" : "Start") {
                        if daemon.wdaBridge.isPolling {
                            daemon.wdaBridge.stopPolling()
                        } else {
                            daemon.wdaBridge.daemonManager = daemon
                            daemon.wdaBridge.startPolling()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let error = daemon.wdaBridge.lastError {
                    Text(error)
                        .font(.system(size: 9))
                        .foregroundColor(.red)
                }
            }

            // Quick Actions Section
            Section("Quick Actions") {
                ForEach(simpleQuickActions) { action in
                    Button {
                        if sessionManager.selectedSessionID != nil {
                            NotificationCenter.default.post(
                                name: NSNotification.Name("HALQuickAction"),
                                object: action.prompt
                            )
                        }
                    } label: {
                        Label(action.name, systemImage: action.icon)
                    }
                    .disabled(sessionManager.selectedSessionID == nil)
                }
            }

            // Sessions Section
            Section("Sessions") {
                ForEach(sessionManager.sessions) { session in
                    SessionRowView(session: session)
                }
                .onDelete(perform: deleteSession)
            }
        }
        .navigationTitle("HAL")
        .onAppear {
            // Auto-start daemon
            if !daemon.isRunning {
                daemon.start()
            }
        }
        .toolbar {
            ToolbarItem {
                Button(action: { showFolderPicker = true }) {
                    Label("Open Folder", systemImage: "folder.badge.plus")
                }
            }
            ToolbarItem {
                Button(action: { showNewSessionDialog = true }) {
                    Label("New Session", systemImage: "plus")
                }
            }
        }
        .fileImporter(
            isPresented: $showFolderPicker,
            allowedContentTypes: [.folder],
            onCompletion: { result in
                if case .success(let url) = result {
                    // Start accessing the security-scoped resource
                    guard url.startAccessingSecurityScopedResource() else { return }
                    defer { url.stopAccessingSecurityScopedResource() }

                    let session = sessionManager.createSession(workingDirectory: url)
                    sessionManager.selectedSessionID = session.id
                }
            }
        )
    }

    private func deleteSession(at offsets: IndexSet) {
        for index in offsets {
            let session = sessionManager.sessions[index]
            sessionManager.removeSession(session.id)
        }
    }
}

struct SessionRowView: View {
    let session: ClaudeSession

    var body: some View {
        NavigationLink(value: session.id) {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.title)
                    .font(.headline)

                Text(session.workingDirectory?.components(separatedBy: "/").last ?? "No directory")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}

struct SessionDetailView: View {
    @ObservedObject var sessionManager: ClaudeSessionManager
    @ObservedObject var daemon = SimpleDaemonManager.shared

    var body: some View {
        if let selectedID = sessionManager.selectedSessionID,
           let session = sessionManager.sessions.first(where: { $0.id == selectedID }) {
            // For SMS sessions, use the live agent so we see real-time updates
            if let phone = daemon.smsSessionIDs.first(where: { $0.value == selectedID })?.key,
               let agent = daemon.smsAgents[phone] {
                AgentChatView(agent: agent)
                    .id(selectedID)
            } else {
                AgentChatView(workingDirectory: session.workingDirectory)
                    .id(selectedID)
            }
        } else {
            VStack(spacing: 16) {
                Image(systemName: "sparkles")
                    .font(.system(size: 60))
                    .foregroundColor(.secondary)

                Text("Select or create a session")
                    .font(.title2)
                    .foregroundColor(.secondary)

                Text("Use the + button to start a new Claude coding session")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

struct NewSessionDialog: View {
    @Binding var path: String
    @Binding var isPresented: Bool
    let onCreate: (String) -> Void
    @State private var showFilePicker = false

    var body: some View {
        VStack(spacing: 20) {
            Text("New Claude Session")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Working Directory")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    TextField("e.g., /Users/username/projects", text: $path)
                        .textFieldStyle(.roundedBorder)

                    Button(action: { showFilePicker = true }) {
                        Image(systemName: "folder")
                    }
                }

                Text("Leave empty to use the default directory")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Divider()

            HStack {
                Button("Cancel") {
                    isPresented = false
                }
                .keyboardShortcut(.escape)

                Spacer()

                Button("Create Session") {
                    onCreate(path)
                    isPresented = false
                    path = ""
                }
                .keyboardShortcut(.return)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(width: 450)
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.folder],
            onCompletion: { result in
                if case .success(let url) = result {
                    path = url.path
                }
            }
        )
    }
}

