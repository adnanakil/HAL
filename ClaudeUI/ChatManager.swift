import Foundation
import Combine

class ChatManager: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var isProcessing = false
    
    private let session: ClaudeSession
    private var terminalProcess: TerminalProcess?
    private var cancellables = Set<AnyCancellable>()
    
    init(session: ClaudeSession) {
        self.session = session
        print("💬 ChatManager initialized for session: \(session.id)")
        
        // Start terminal process
        print("🚀 Starting terminal for session")
        let workingDirURL = session.workingDirectory.flatMap { URL(fileURLWithPath: $0) }
        terminalProcess = TerminalProcess(workingDirectory: workingDirURL)
        setupTerminalObservers()
    }
    
    func sendMessage(_ text: String) {
        guard !text.isEmpty else { 
            print("⚠️ Empty message, ignoring")
            return 
        }
        
        print("📨 Sending message: \(text)")
        
        let userMessage = ChatMessage(content: text, isUser: true)
        messages.append(userMessage)
        
        // Send to terminal
        terminalProcess?.sendCommand(text)
    }
    
    private func setupTerminalObservers() {
        print("🔗 Setting up terminal observers")
        
        terminalProcess?.outputPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] output in
                guard let self = self else { return }
                
                // Skip empty outputs
                guard !output.isEmpty else { return }
                
                // Terminal output should be shown as-is
                let terminalMessage = ChatMessage(content: output, isUser: false)
                self.messages.append(terminalMessage)
            }
            .store(in: &cancellables)
        
        terminalProcess?.errorPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in
                guard let self = self else { return }
                let errorMsg = ChatMessage(content: "Terminal Error: \(error)", isUser: false)
                self.messages.append(errorMsg)
            }
            .store(in: &cancellables)
    }
    
    func clearMessages() {
        messages.removeAll()
    }
    
    deinit {
        print("♻️ ChatManager deinit")
        terminalProcess?.terminate()
    }
}