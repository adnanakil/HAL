import Foundation
import Combine
import Darwin.POSIX
import Darwin.sys.ttycom

enum ProcessState: Equatable {
    case idle
    case processing
    case error(String)
}

class ClaudeProcess: ObservableObject {
    @Published var state: ProcessState = .idle

    let outputPublisher = PassthroughSubject<String, Never>()
    let statePublisher = PassthroughSubject<ProcessState, Never>()

    private var masterFD: Int32 = -1
    private var slaveFD: Int32 = -1
    private var process: Process?
    private let sessionID: UUID
    private let workingDirectory: URL?
    private var outputSource: DispatchSourceRead?
    private var isClaudeReady = false
    private var lastOutput = ""
    private var hasShownWelcome = false
    private var pendingInput: String?
    private var inputTimer: Timer?
    private var incompleteUTF8Buffer = Data()
    private let terminalBuffer = TerminalBuffer(width: 80, height: 24)
    
    init(sessionID: UUID, workingDirectory: URL? = nil) {
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
        print("📋 ClaudeProcess init - Session: \(sessionID), WorkingDir: \(workingDirectory?.path ?? "nil")")
        // Defer process setup to avoid running during StateObject initialization
        // which would cause SwiftUI AttributeGraph crashes
        DispatchQueue.main.async { [weak self] in
            self?.setupProcess()
        }
    }
    
    private func setupPTY() -> Bool {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        
        // Set up terminal size
        var winsize = winsize()
        winsize.ws_row = 24
        winsize.ws_col = 80
        winsize.ws_xpixel = 0
        winsize.ws_ypixel = 0
        
        // Open a pseudo-terminal with size
        let result = openpty(&masterFD, &slaveFD, nil, nil, &winsize)
        if result != 0 {
            print("❌ Failed to open PTY: \(errno)")
            return false
        }
        
        self.masterFD = masterFD
        self.slaveFD = slaveFD
        
        print("✅ PTY opened - master: \(masterFD), slave: \(slaveFD)")
        
        // Make master non-blocking
        let flags = fcntl(masterFD, F_GETFL, 0)
        _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        
        // Set terminal to raw mode for better control
        var termios = termios()
        if tcgetattr(slaveFD, &termios) == 0 {
            // Configure terminal for interactive use
            termios.c_iflag &= ~(tcflag_t(ISTRIP | IXON))
            termios.c_oflag |= tcflag_t(OPOST)
            termios.c_lflag |= tcflag_t(ICANON | ISIG | IEXTEN | ECHO) // Enable echo
            termios.c_cflag |= tcflag_t(CS8)
            termios.c_cc.16 = 1 // VMIN
            termios.c_cc.17 = 0 // VTIME
            tcsetattr(slaveFD, TCSANOW, &termios)
        }
        
        return true
    }
    
    private func findClaudeBinary() -> String? {
        // Only check static paths during init to avoid running the run loop
        // which would cause SwiftUI AttributeGraph crashes during StateObject initialization
        let possiblePaths = [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/usr/bin/claude",
            NSHomeDirectory() + "/.local/bin/claude"
        ]

        for path in possiblePaths {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }

        // Don't use `which claude` here as it requires waitUntilExit()
        // which runs the run loop and crashes during SwiftUI init
        return nil
    }
    
    private func setupProcess() {
        guard setupPTY() else {
            state = .error("Failed to setup PTY")
            return
        }
        
        guard let claudePath = findClaudeBinary() else {
            state = .error("Claude CLI not found. Please install claude-code from npm.")
            outputPublisher.send("❌ Claude CLI not found. Please install it with: npm install -g @anthropic-ai/claude-code")
            return
        }
        
        process = Process()
        
        // Use the claude command directly
        process?.executableURL = URL(fileURLWithPath: claudePath)
        process?.arguments = []
        
        // Use the slave end for the process
        process?.standardInput = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process?.standardOutput = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process?.standardError = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        
        if let workingDirectory = workingDirectory {
            process?.currentDirectoryURL = workingDirectory
        }
        
        // Set up environment
        var environment = ProcessInfo.processInfo.environment
        
        // Ensure proper PATH
        if var path = environment["PATH"] {
            let additionalPaths = ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin"]
            for additionalPath in additionalPaths {
                if !path.contains(additionalPath) {
                    path = "\(additionalPath):\(path)"
                }
            }
            environment["PATH"] = path
        }
        
        if environment["HOME"] == nil {
            environment["HOME"] = NSHomeDirectory()
        }
        
        // Set terminal type and other Claude-specific env vars
        environment["TERM"] = "xterm-256color"
        environment["FORCE_COLOR"] = "1"
        environment["CLAUDE_TERMINAL"] = "1"
        
        // Add TTY environment variable
        if let ttyname = String(cString: ttyname(slaveFD), encoding: .utf8) {
            environment["TTY"] = ttyname
            print("🖥️ TTY name: \(ttyname)")
        }
        
        process?.environment = environment
        
        // Set up output reading
        setupOutputReading()
        
        // Start the process
        do {
            try process?.run()
            print("✅ Process started with PTY at path: \(claudePath)")
            state = .idle
            statePublisher.send(.idle)
        } catch {
            print("❌ Failed to start process: \(error)")
            state = .error(error.localizedDescription)
            statePublisher.send(.error(error.localizedDescription))
            outputPublisher.send("❌ Failed to start Claude: \(error.localizedDescription)")
        }
    }
    
    private func setupOutputReading() {
        let queue = DispatchQueue(label: "com.claudeui.pty.output", qos: .userInteractive)
        
        outputSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        
        outputSource?.setEventHandler { [weak self] in
            guard let self = self else { return }
            
            let bufferSize = 4096
            let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            
            let bytesRead = read(self.masterFD, buffer, bufferSize - 1)
            
            if bytesRead > 0 {
                // Combine with any incomplete UTF-8 from previous read
                var combinedData = self.incompleteUTF8Buffer
                combinedData.append(Data(bytes: buffer, count: bytesRead))
                
                // Try to decode as much as possible
                if let output = String(data: combinedData, encoding: .utf8) {
                    // Successfully decoded everything
                    self.incompleteUTF8Buffer.removeAll()
                    self.handleOutput(output)
                } else {
                    // Try to find valid UTF-8 boundary
                    var validBytes = combinedData.count
                    while validBytes > 0 {
                        if let output = String(data: combinedData.prefix(validBytes), encoding: .utf8) {
                            // Found valid UTF-8 up to this point
                            self.incompleteUTF8Buffer = Data(combinedData.suffix(from: validBytes))
                            self.handleOutput(output)
                            break
                        }
                        validBytes -= 1
                    }
                    
                    if validBytes == 0 {
                        // No valid UTF-8 found, keep buffering
                        self.incompleteUTF8Buffer = combinedData
                    }
                }
            }
        }
        
        outputSource?.setCancelHandler { [weak self] in
            if let fd = self?.masterFD, fd >= 0 {
                close(fd)
            }
        }
        
        outputSource?.resume()
    }
    
    func sendInput(_ text: String) {
        guard masterFD >= 0 else {
            print("❌ PTY not available")
            return
        }
        
        print("\n🎬 === STARTING INPUT SEQUENCE ===")
        print("📝 Input text: '\(text)'")
        print("📊 Current state: \(state)")
        print("🎯 Is Claude ready: \(isClaudeReady)")
        
        // Check if Claude is actually ready
        if !isClaudeReady {
            print("⚠️ Claude is not ready yet, queueing input...")
            pendingInput = text
            return
        }
        
        state = .processing
        statePublisher.send(.processing)
        
        // Just send the text with newline as a single write
        let inputWithNewline = text + "\n"
        print("📤 Sending: '\(inputWithNewline.replacingOccurrences(of: "\n", with: "\\n"))'")
        
        if let data = inputWithNewline.data(using: .utf8) {
            let bytesWritten = data.withUnsafeBytes { bytes in
                write(masterFD, bytes.baseAddress, data.count)
            }
            print("✅ Bytes written: \(bytesWritten)")
            
            // Force flush
            fsync(masterFD)
        }
        
        print("\n🏁 === INPUT SEQUENCE COMPLETE ===")
    }
    
    func sendSpecialKey(_ key: SpecialKey) {
        guard masterFD >= 0 else {
            print("❌ PTY not available")
            return
        }
        
        let sequence: String
        switch key {
        case .up:
            sequence = "\u{1B}[A"  // ESC[A
        case .down:
            sequence = "\u{1B}[B"  // ESC[B
        case .left:
            sequence = "\u{1B}[D"  // ESC[D
        case .right:
            sequence = "\u{1B}[C"  // ESC[C
        case .enter:
            sequence = "\n"
        case .escape:
            sequence = "\u{1B}"    // ESC
        }
        
        print("🔑 Sending special key: \(key)")
        
        if let data = sequence.data(using: .utf8) {
            _ = data.withUnsafeBytes { bytes in
                write(masterFD, bytes.baseAddress, data.count)
            }
            print("✅ Special key sent")
        }
    }
    
    func sendRawInput(_ text: String) {
        guard masterFD >= 0 else {
            print("❌ PTY not available")
            return
        }
        
        print("📝 Sending raw input: '\(text)'")
        
        // Send raw input without newline
        if let data = text.data(using: .utf8) {
            _ = data.withUnsafeBytes { bytes in
                write(masterFD, bytes.baseAddress, data.count)
            }
            print("✅ Raw input sent")
        }
    }
    
    enum SpecialKey {
        case up, down, left, right, enter, escape
    }
    
    private func handleOutput(_ output: String) {
        // Process the output through the terminal buffer
        if let data = output.data(using: .utf8) {
            terminalBuffer.process(data)
        }

        // Get the current screen content
        let screenContent = terminalBuffer.getScreenContent()

        // Send to UI on main thread
        DispatchQueue.main.async { [weak self] in
            self?.outputPublisher.send(screenContent)
        }

        // Check if Claude is ready by looking at the screen content
        if !isClaudeReady {
            // Look for various Claude CLI ready patterns
            let readyPatterns = [
                "> ",           // Basic prompt
                "│ >",          // Box drawing prompt
                "? for shortcuts",
                "for shortcuts",
                "Type a message",
                "$0.00"         // Cost indicator means Claude is running
            ]

            let isReady = readyPatterns.contains { screenContent.contains($0) }

            if isReady {
                print("🎉 Claude is ready for input!")
                print("📺 Screen content preview: \(screenContent.prefix(200))")
                isClaudeReady = true
                state = .idle
                statePublisher.send(.idle)

                // Send any pending input
                if let pending = pendingInput {
                    print("📤 Sending pending input: '\(pending)'")
                    pendingInput = nil
                    // Delay slightly to ensure prompt is fully rendered
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.sendInput(pending)
                    }
                }
            }
        }
    }
    
    func terminate() {
        outputSource?.cancel()
        process?.terminate()
        
        if slaveFD >= 0 {
            close(slaveFD)
        }
    }
    
    deinit {
        terminate()
    }
}

// For backwards compatibility, keep a simple test method
extension ClaudeProcess {
    static func runAnimationFilterDebugTest() {
        print("\n🧪 === TERMINAL EMULATOR TEST ===\n")
        
        let buffer = TerminalBuffer(width: 80, height: 24)
        
        // Test ANSI sequences
        let testData = Data([
            0x1B, 0x5B, 0x32, 0x4A, // ESC[2J - Clear screen
            0x1B, 0x5B, 0x48,       // ESC[H - Home cursor
            0x48, 0x65, 0x6C, 0x6C, 0x6F, // "Hello"
        ])
        
        buffer.process(testData)
        print("Screen after clear and 'Hello':")
        print(buffer.getScreenContent())
        print("\n✅ Terminal emulator test complete")
    }
}