import SwiftUI
import AppKit

struct TerminalTextView: NSViewRepresentable {
    @Binding var text: String
    let font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let textView = NSTextView()
        
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.font = font
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.textColor = NSColor.textColor
        textView.autoresizingMask = [.width, .height]
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
        
        return scrollView
    }
    
    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        
        if textView.string != text {
            let attributedString = parseANSI(text)
            textView.textStorage?.setAttributedString(attributedString)
            
            // Auto-scroll to bottom
            DispatchQueue.main.async {
                textView.scrollToEndOfDocument(nil)
            }
        }
    }
    
    private func parseANSI(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var currentAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.textColor
        ]
        
        // Simple ANSI color parsing
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n", attributes: currentAttributes))
            }
            
            // Remove ANSI codes for now and just display plain text
            let cleanLine = line.replacingOccurrences(of: "\u{001B}[", with: "§")
                .split(separator: "§")
                .compactMap { part -> String? in
                    if let mIndex = part.firstIndex(of: "m") {
                        return String(part[part.index(after: mIndex)...])
                    }
                    return String(part)
                }
                .joined()
            
            result.append(NSAttributedString(string: cleanLine, attributes: currentAttributes))
        }
        
        return result
    }
}