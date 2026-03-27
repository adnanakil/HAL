import SwiftUI
import AppKit
import Combine
import Darwin
import Darwin.POSIX

// Professional terminal view that runs a real shell
struct ImprovedTerminalView: View {
    let workingDirectory: String?
    @StateObject private var terminalState: TerminalState
    @FocusState private var isFocused: Bool
    
    init(workingDirectory: String?) {
        self.workingDirectory = workingDirectory
        self._terminalState = StateObject(wrappedValue: TerminalState(workingDirectory: workingDirectory))
    }
    
    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // Terminal output area
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(terminalState.outputText)
                                .font(.custom("SF Mono", size: 13))
                                .foregroundColor(Color(red: 0.9, green: 0.9, blue: 0.9))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                            
                            // Bottom anchor for scrolling
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                        }
                    }
                    .background(Color(red: 0.1, green: 0.1, blue: 0.1))
                    .onTapGesture {
                        isFocused = true
                    }
                    .focusable()
                    .focused($isFocused)
                    .onKeyPress { press in
                        terminalState.handleKeyPress(press.characters)
                        return .handled
                    }
                    .onChange(of: terminalState.outputText) { oldValue, newValue in
                        DispatchQueue.main.async {
                            withAnimation(.easeInOut(duration: 0.1)) {
                                proxy.scrollTo("bottom", anchor: .bottom)
                            }
                        }
                    }
                }
                
                // Status bar
                HStack {
                    Circle()
                        .fill(terminalState.isRunning ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                    
                    Text(terminalState.isRunning ? "Connected" : "Disconnected")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    Spacer()
                    
                    if let dir = workingDirectory {
                        Text(URL(fileURLWithPath: dir).lastPathComponent)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color(NSColor.controlBackgroundColor))
                
                // Virtual keyboard
                ImprovedVirtualKeyboard(terminalState: terminalState)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(NSColor.controlBackgroundColor).opacity(0.9))
            }
        }
        .onAppear {
            terminalState.start()
            isFocused = true
        }
        .onDisappear {
            terminalState.stop()
        }
    }
}

// Terminal State Management
class TerminalState: ObservableObject {
    @Published var outputText = ""
    @Published var isRunning = false
    
    private var shellProcess: Process?
    private var masterFD: Int32 = -1
    private let workingDirectory: String?
    private var outputSource: DispatchSourceRead?
    
    init(workingDirectory: String?) {
        self.workingDirectory = workingDirectory
    }
    
    func start() {
        startShell()
        isRunning = true
    }
    
    func stop() {
        outputSource?.cancel()
        shellProcess?.terminate()
        if masterFD != -1 {
            close(masterFD)
            masterFD = -1
        }
        isRunning = false
    }
    
    func handleKeyPress(_ key: String) {
        sendToShell(key)
    }
    
    func sendSpecialKey(_ key: SpecialKey) {
        switch key {
        case .up:
            sendToShell("\u{001B}[A")
        case .down:
            sendToShell("\u{001B}[B")
        case .left:
            sendToShell("\u{001B}[D")
        case .right:
            sendToShell("\u{001B}[C")
        case .enter:
            sendToShell("\n")
        case .escape:
            sendToShell("\u{001B}")
        case .tab:
            sendToShell("\t")
        }
    }
    
    enum SpecialKey {
        case up, down, left, right, enter, escape, tab
    }
    
    private func startShell() {
        // Set up PTY
        var winsize = winsize()
        winsize.ws_row = 24
        winsize.ws_col = 80
        
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        
        let result = openpty(&masterFD, &slaveFD, nil, nil, &winsize)
        guard result == 0 else {
            outputText = "Failed to open PTY\n"
            return
        }
        
        self.masterFD = masterFD
        
        // Configure master FD for non-blocking I/O
        let flags = fcntl(masterFD, F_GETFL, 0)
        _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        
        // Create shell process
        shellProcess = Process()
        shellProcess?.executableURL = URL(fileURLWithPath: "/bin/bash")
        shellProcess?.arguments = ["-l"]  // Login shell
        
        if let workingDir = workingDirectory {
            shellProcess?.currentDirectoryURL = URL(fileURLWithPath: workingDir)
        }
        
        // Set up environment
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        shellProcess?.environment = env
        
        // Connect to PTY
        let slaveFH = FileHandle(fileDescriptor: slaveFD)
        shellProcess?.standardInput = slaveFH
        shellProcess?.standardOutput = slaveFH
        shellProcess?.standardError = slaveFH
        
        do {
            try shellProcess?.run()
            close(slaveFD)
            
            // Start reading output
            startReadingOutput()
        } catch {
            outputText = "Failed to start shell: \(error)\n"
        }
    }
    
    private func startReadingOutput() {
        outputSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: .main)
        
        outputSource?.setEventHandler { [weak self] in
            self?.readShellOutput()
        }
        
        outputSource?.setCancelHandler { [weak self] in
            if let fd = self?.masterFD, fd != -1 {
                close(fd)
            }
        }
        
        outputSource?.resume()
    }
    
    private func readShellOutput() {
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        
        let bytesRead = read(masterFD, buffer, bufferSize)
        if bytesRead > 0 {
            let data = Data(bytes: buffer, count: bytesRead)
            if let output = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) {
                processShellOutput(output)
            }
        }
    }
    
    private func processShellOutput(_ output: String) {
        // Simple ANSI code stripping for display
        let cleaned = output
            .replacingOccurrences(of: "\u{001B}\\[[0-9;]*[mGKHJ]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{001B}\\][0-9];[^\u{0007}]*\u{0007}", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{001B}[\\(\\)][AB012]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{001B}[=>]", with: "", options: .regularExpression)
        
        outputText += cleaned
        
        // Limit buffer size to prevent memory issues
        if outputText.count > 100000 {
            let start = outputText.index(outputText.endIndex, offsetBy: -50000)
            outputText = String(outputText[start...])
        }
    }
    
    private func sendToShell(_ text: String) {
        guard masterFD != -1 else { return }
        
        if let data = text.data(using: .utf8) {
            data.withUnsafeBytes { bytes in
                _ = write(masterFD, bytes.baseAddress, data.count)
            }
        }
    }
    
    deinit {
        stop()
    }
}

struct ImprovedVirtualKeyboard: View {
    @ObservedObject var terminalState: TerminalState
    
    var body: some View {
        HStack(spacing: 16) {
            // Quick number keys
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { number in
                    Button(String(number)) {
                        terminalState.handleKeyPress(String(number))
                    }
                    .buttonStyle(TerminalKeyButtonStyle())
                }
            }
            
            Divider()
                .frame(height: 20)
            
            // Navigation keys
            HStack(spacing: 4) {
                Button(action: { terminalState.sendSpecialKey(.up) }) {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(TerminalKeyButtonStyle())
                
                Button(action: { terminalState.sendSpecialKey(.down) }) {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(TerminalKeyButtonStyle())
                
                Button(action: { terminalState.sendSpecialKey(.left) }) {
                    Image(systemName: "arrow.left")
                }
                .buttonStyle(TerminalKeyButtonStyle())
                
                Button(action: { terminalState.sendSpecialKey(.right) }) {
                    Image(systemName: "arrow.right")
                }
                .buttonStyle(TerminalKeyButtonStyle())
            }
            
            Divider()
                .frame(height: 20)
            
            // Control keys
            Button("Tab") {
                terminalState.sendSpecialKey(.tab)
            }
            .buttonStyle(TerminalKeyButtonStyle(width: 50))
            
            Button("Esc") {
                terminalState.sendSpecialKey(.escape)
            }
            .buttonStyle(TerminalKeyButtonStyle(width: 50))
            
            Button("Enter") {
                terminalState.sendSpecialKey(.enter)
            }
            .buttonStyle(TerminalKeyButtonStyle(width: 60))
            
            Spacer()
        }
    }
}

struct TerminalKeyButtonStyle: ButtonStyle {
    var width: CGFloat = 32
    
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: width, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? 
                          Color(NSColor.controlAccentColor) : 
                          Color(NSColor.controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
    }
}