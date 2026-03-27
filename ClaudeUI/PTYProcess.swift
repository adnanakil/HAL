import Foundation

class PTYProcess {
    private var masterFileDescriptor: Int32 = -1
    private var process: Process?
    private let outputHandler: (String) -> Void
    
    init(outputHandler: @escaping (String) -> Void) {
        self.outputHandler = outputHandler
    }
    
    func start(executable: String, arguments: [String], workingDirectory: URL?) throws {
        // Create a pseudo-terminal
        var slave: Int32 = 0
        masterFileDescriptor = posix_openpt(O_RDWR)
        
        guard masterFileDescriptor >= 0 else {
            throw NSError(domain: "PTY", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open PTY"])
        }
        
        // Configure the PTY
        guard grantpt(masterFileDescriptor) == 0,
              unlockpt(masterFileDescriptor) == 0,
              let slaveName = ptsname(masterFileDescriptor) else {
            close(masterFileDescriptor)
            throw NSError(domain: "PTY", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to configure PTY"])
        }
        
        // Open slave side
        slave = open(slaveName, O_RDWR)
        guard slave >= 0 else {
            close(masterFileDescriptor)
            throw NSError(domain: "PTY", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to open slave PTY"])
        }
        
        // Create process
        process = Process()
        process?.executableURL = URL(fileURLWithPath: executable)
        process?.arguments = arguments
        process?.currentDirectoryURL = workingDirectory
        
        // Set up file handles
        let slaveInput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        let slaveOutput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        let slaveError = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        
        process?.standardInput = slaveInput
        process?.standardOutput = slaveOutput
        process?.standardError = slaveError
        
        // Start reading from master
        let masterHandle = FileHandle(fileDescriptor: masterFileDescriptor, closeOnDealloc: false)
        masterHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if let output = String(data: data, encoding: .utf8), !output.isEmpty {
                self?.outputHandler(output)
            }
        }
        
        // Start the process
        try process?.run()
        
        // Close slave side in parent process
        close(slave)
    }
    
    func sendInput(_ text: String) {
        guard masterFileDescriptor >= 0 else { return }
        
        let input = text + "\n"
        if let data = input.data(using: .utf8) {
            data.withUnsafeBytes { bytes in
                _ = write(masterFileDescriptor, bytes.baseAddress, data.count)
            }
        }
    }
    
    func terminate() {
        process?.terminate()
        if masterFileDescriptor >= 0 {
            close(masterFileDescriptor)
            masterFileDescriptor = -1
        }
    }
    
    deinit {
        terminate()
    }
}