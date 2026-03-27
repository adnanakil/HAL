import SwiftUI
import AppKit

// Enhanced terminal view with better rendering and interaction
struct EnhancedTerminalView: NSViewRepresentable {
    @Binding var session: ClaudeSession
    let onSubmit: (String) -> Void
    
    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EnhancedTerminalView
        var textView: NSTextView?
        var claudeProcess: ClaudeProcess?
        var inputBuffer = ""
        
        init(_ parent: EnhancedTerminalView) {
            self.parent = parent
            super.init()
        }
        
        func makeTextView() -> NSScrollView {
            let scrollView = NSScrollView()
            let textView = NSTextView()
            
            // Configure text view
            textView.isEditable = true
            textView.isSelectable = true
            textView.isRichText = false
            textView.importsGraphics = false
            textView.isAutomaticQuoteSubstitutionEnabled = false
            textView.isAutomaticSpellingCorrectionEnabled = false
            textView.isAutomaticDataDetectionEnabled = false
            textView.isAutomaticLinkDetectionEnabled = false
            textView.isAutomaticTextReplacementEnabled = false
            
            // Set terminal appearance
            textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            textView.textColor = NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1.0)
            textView.backgroundColor = NSColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
            textView.insertionPointColor = NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1.0)
            
            // Set up delegate
            textView.delegate = self
            
            // Configure scroll view
            scrollView.documentView = textView
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = false
            scrollView.borderType = .noBorder
            
            self.textView = textView
            
            return scrollView
        }
        
        func startClaude() {
            let sessionID = UUID()
            let workingDir = parent.session.workingDirectory.flatMap { URL(fileURLWithPath: $0) }
            claudeProcess = ClaudeProcess(sessionID: sessionID, workingDirectory: workingDir)
            
            // Subscribe to output
            claudeProcess?.outputPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] output in
                    self?.appendOutput(output)
                }
                .store(in: &cancellables)
            
            parent.session.isRunning = true
        }
        
        func appendOutput(_ text: String) {
            guard let textView = textView else { return }
            
            // Insert at end of text
            let endRange = NSRange(location: textView.string.count, length: 0)
            textView.replaceCharacters(in: endRange, with: text)
            
            // Scroll to bottom
            textView.scrollToEndOfDocument(nil)
            
            // Update cursor position
            let newEnd = textView.string.count
            textView.setSelectedRange(NSRange(location: newEnd, length: 0))
        }
        
        func sendInput(_ text: String) {
            claudeProcess?.sendInput(text)
            inputBuffer = ""
        }
        
        private var cancellables = Set<AnyCancellable>()
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    func makeNSView(context: Context) -> NSView {
        let scrollView = context.coordinator.makeTextView()
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            context.coordinator.startClaude()
        }
        
        return scrollView
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {
        // Handle any updates if needed
    }
}

// Terminal text attributes handling
extension NSMutableAttributedString {
    func applyANSIColors() {
        let colorMap: [Int: NSColor] = [
            30: NSColor.black,
            31: NSColor.systemRed,
            32: NSColor.systemGreen,
            33: NSColor.systemYellow,
            34: NSColor.systemBlue,
            35: NSColor.systemPurple,
            36: NSColor.systemCyan,
            37: NSColor.white,
            90: NSColor.darkGray,
            91: NSColor(red: 1.0, green: 0.5, blue: 0.5, alpha: 1.0),
            92: NSColor(red: 0.5, green: 1.0, blue: 0.5, alpha: 1.0),
            93: NSColor(red: 1.0, green: 1.0, blue: 0.5, alpha: 1.0),
            94: NSColor(red: 0.5, green: 0.5, blue: 1.0, alpha: 1.0),
            95: NSColor(red: 1.0, green: 0.5, blue: 1.0, alpha: 1.0),
            96: NSColor(red: 0.5, green: 1.0, blue: 1.0, alpha: 1.0),
            97: NSColor(red: 0.9, green: 0.9, blue: 0.9, alpha: 1.0)
        ]
        
        // Regular expression to find ANSI escape sequences
        let pattern = "\u{001B}\\[(\\d+(?:;\\d+)*)m"
        let regex = try? NSRegularExpression(pattern: pattern, options: [])
        
        let fullRange = NSRange(location: 0, length: self.length)
        var currentAttributes: [NSAttributedString.Key: Any] = [:]
        
        regex?.enumerateMatches(in: self.string, options: [], range: fullRange) { match, _, _ in
            guard let match = match else { return }
            
            let codeRange = match.range(at: 1)
            if codeRange.location != NSNotFound {
                let codeString = (self.string as NSString).substring(with: codeRange)
                let codes = codeString.split(separator: ";").compactMap { Int($0) }
                
                for code in codes {
                    switch code {
                    case 0: // Reset
                        currentAttributes.removeAll()
                    case 1: // Bold
                        currentAttributes[.font] = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
                    case 3: // Italic
                        if let font = currentAttributes[.font] as? NSFont {
                            currentAttributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                        }
                    case 4: // Underline
                        currentAttributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    case 30...37, 90...97: // Foreground colors
                        if let color = colorMap[code] {
                            currentAttributes[.foregroundColor] = color
                        }
                    case 40...47, 100...107: // Background colors
                        let bgCode = code >= 100 ? code - 60 : code - 10
                        if let color = colorMap[bgCode] {
                            currentAttributes[.backgroundColor] = color
                        }
                    default:
                        break
                    }
                }
                
                // Apply attributes to the range after this escape sequence
                let afterMatch = NSRange(location: match.range.location + match.range.length, 
                                       length: self.length - (match.range.location + match.range.length))
                if afterMatch.length > 0 {
                    self.addAttributes(currentAttributes, range: afterMatch)
                }
            }
        }
        
        // Remove ANSI escape sequences
        regex?.enumerateMatches(in: self.string, options: [], range: fullRange) { match, _, _ in
            guard let match = match else { return }
            self.replaceCharacters(in: match.range, with: "")
        }
    }
}