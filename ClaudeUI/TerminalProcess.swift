import Foundation
import Combine
import Darwin.POSIX
import Darwin.sys.ttycom

class TerminalProcess: ObservableObject {
    @Published var isRunning = false
    
    let outputPublisher = PassthroughSubject<String, Never>()
    let errorPublisher = PassthroughSubject<String, Never>()
    
    private var masterFD: Int32 = -1
    private var slaveFD: Int32 = -1
    private var process: Process?
    private var outputSource: DispatchSourceRead?
    private var workingDirectory: URL?
    private var isInitialized = false
    
    init() {
        self.workingDirectory = nil
        setupTerminal()
    }
    
    init(workingDirectory: URL?) {
        self.workingDirectory = workingDirectory
        setupTerminal()
    }
    
    private func setupPTY() -> Bool {
        var masterFD: Int32 = 0
        var slaveFD: Int32 = 0
        
        // Set up terminal size with wider columns for better ls output
        var winsize = winsize()
        winsize.ws_row = 40
        winsize.ws_col = 120
        winsize.ws_xpixel = 0
        winsize.ws_ypixel = 0
        
        // Open a pseudo-terminal
        let result = openpty(&masterFD, &slaveFD, nil, nil, &winsize)
        if result != 0 {
            return false
        }
        
        self.masterFD = masterFD
        self.slaveFD = slaveFD
        
        // Make master non-blocking
        let flags = fcntl(masterFD, F_GETFL, 0)
        fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        
        return true
    }
    
    private func setupTerminal() {
        guard setupPTY() else {
            errorPublisher.send("Failed to setup terminal")
            return
        }
        
        process = Process()
        
        // Use bash with simple options
        process?.executableURL = URL(fileURLWithPath: "/bin/bash")
        process?.arguments = ["--norc", "--noprofile"] // Skip initialization files
        
        // Connect to PTY
        process?.standardInput = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process?.standardOutput = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        process?.standardError = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        
        if let workingDirectory = workingDirectory {
            process?.currentDirectoryURL = workingDirectory
        }
        
        // Simple environment
        var environment = [String: String]()
        environment["TERM"] = "dumb" // Simple terminal to avoid ANSI codes
        environment["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        environment["HOME"] = NSHomeDirectory()
        environment["USER"] = NSUserName()
        environment["COLUMNS"] = "120"
        environment["LINES"] = "40"
        
        process?.environment = environment
        
        // Set up output reading
        setupOutputReading()
        
        // Start the shell
        do {
            try process?.run()
            isRunning = true
            
            // Wait a moment for shell to initialize
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.isInitialized = true
                // Send initial setup commands
                self?.sendCommand("PS1='$ '", silent: true)
                self?.sendCommand("alias ls='ls -C'", silent: true)
                self?.sendCommand("export CLICOLOR=0", silent: true)
                self?.sendCommand("clear", silent: true)
            }
        } catch {
            errorPublisher.send("Failed to start shell: \(error.localizedDescription)")
        }
    }
    
    private func setupOutputReading() {
        let queue = DispatchQueue(label: "terminal.output")
        
        outputSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        
        outputSource?.setEventHandler { [weak self] in
            guard let self = self else { return }
            
            let bufferSize = 1024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            
            let bytesRead = read(self.masterFD, buffer, bufferSize)
            if bytesRead > 0 {
                let data = Data(bytes: buffer, count: bytesRead)
                if let output = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) {
                    // Only send output after initialization
                    if self.isInitialized {
                        DispatchQueue.main.async {
                            self.outputPublisher.send(output)
                        }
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
    
    func sendCommand(_ command: String, silent: Bool = false) {
        guard masterFD >= 0 else { return }
        
        let input = command + "\n"
        if let data = input.data(using: .utf8) {
            _ = data.withUnsafeBytes { bytes in
                write(masterFD, bytes.baseAddress, data.count)
            }
        }
    }
    
    func updateTerminalSize(columns: Int, rows: Int) {
        guard masterFD >= 0 else { return }
        
        var winsize = winsize()
        winsize.ws_row = UInt16(rows)
        winsize.ws_col = UInt16(columns)
        winsize.ws_xpixel = 0
        winsize.ws_ypixel = 0
        
        _ = ioctl(masterFD, TIOCSWINSZ, &winsize)
    }
    
    func terminate() {
        outputSource?.cancel()
        process?.terminate()
        
        if slaveFD >= 0 {
            close(slaveFD)
        }
        
        isRunning = false
    }
    
    deinit {
        terminate()
    }
}