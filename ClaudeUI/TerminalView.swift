import SwiftUI
import Combine

class TerminalViewModel: ObservableObject {
    @Published var outputText = ""

    private let claudeProcess: ClaudeProcess
    private var cancellables = Set<AnyCancellable>()

    init(workingDirectory: URL? = nil) {
        self.claudeProcess = ClaudeProcess(sessionID: UUID(), workingDirectory: workingDirectory)
        setupObservers()
    }

    func sendCommand(_ command: String) {
        claudeProcess.sendInput(command)
    }

    func sendSpecialKey(_ key: ClaudeProcess.SpecialKey) {
        claudeProcess.sendSpecialKey(key)
    }

    func sendRawInput(_ text: String) {
        claudeProcess.sendRawInput(text)
    }

    private func setupObservers() {
        claudeProcess.outputPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] output in
                self?.outputText = output
            }
            .store(in: &cancellables)

        claudeProcess.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                if case .error(let message) = state {
                    self?.outputText += "\nError: \(message)\n"
                }
            }
            .store(in: &cancellables)
    }
}

struct TerminalView: View {
    let workingDirectory: String?
    @StateObject private var viewModel: TerminalViewModel
    @State private var inputText = ""
    @FocusState private var isInputFocused: Bool

    init(workingDirectory: String? = nil) {
        self.workingDirectory = workingDirectory
        let workingDirURL = workingDirectory.flatMap { URL(fileURLWithPath: $0) }
        self._viewModel = StateObject(wrappedValue: TerminalViewModel(workingDirectory: workingDirURL))
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                // Terminal output area
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(viewModel.outputText)
                                .font(.custom("SF Mono", size: 13).monospaced())
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .lineSpacing(2)
                                .padding(4)
                                .id("terminalOutput")

                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                        }
                        .padding()
                    }
                    .background(Color(NSColor.controlBackgroundColor).opacity(0.95))
                    .onChange(of: viewModel.outputText) { _, _ in
                        withAnimation(.easeInOut(duration: 0.1)) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }

                Divider()

                // Input area
                HStack {
                    TextField("Type a message...", text: $inputText)
                        .font(.custom("SF Mono", size: 13).monospaced())
                        .textFieldStyle(.plain)
                        .focused($isInputFocused)
                        .onSubmit {
                            if !inputText.isEmpty {
                                viewModel.sendCommand(inputText)
                                inputText = ""
                            }
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal)
                }
                .background(Color(NSColor.controlBackgroundColor))

                // Virtual Keyboard
                TerminalVirtualKeyboard(viewModel: viewModel)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color(NSColor.controlBackgroundColor))
            }
            .onAppear {
                isInputFocused = true
            }
        }
    }
}

struct TerminalVirtualKeyboard: View {
    let viewModel: TerminalViewModel

    var body: some View {
        HStack(spacing: 20) {
            // Number keys 1-5
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { number in
                    Button(action: { viewModel.sendRawInput(String(number)) }) {
                        Text("\(number)")
                            .frame(width: 30, height: 30)
                    }
                }
            }

            Spacer()

            // Arrow keys
            VStack(spacing: 4) {
                Button(action: { viewModel.sendSpecialKey(.up) }) {
                    Image(systemName: "arrow.up")
                        .frame(width: 30, height: 30)
                }

                HStack(spacing: 4) {
                    Button(action: { viewModel.sendSpecialKey(.left) }) {
                        Image(systemName: "arrow.left")
                            .frame(width: 30, height: 30)
                    }

                    Button(action: { viewModel.sendSpecialKey(.down) }) {
                        Image(systemName: "arrow.down")
                            .frame(width: 30, height: 30)
                    }

                    Button(action: { viewModel.sendSpecialKey(.right) }) {
                        Image(systemName: "arrow.right")
                            .frame(width: 30, height: 30)
                    }
                }
            }

            Spacer()

            // Enter and Escape keys
            VStack(spacing: 8) {
                Button(action: { viewModel.sendSpecialKey(.enter) }) {
                    Text("Enter")
                        .frame(width: 80, height: 30)
                }
                .buttonStyle(.borderedProminent)

                Button(action: { viewModel.sendSpecialKey(.escape) }) {
                    Text("Esc")
                        .frame(width: 80, height: 30)
                }
            }
        }
    }
}
