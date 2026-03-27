import SwiftUI

struct TerminalOutputView: View {
    let text: String
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(processedLines, id: \.self) { line in
                    if line.contains("[") && line.contains("m") && line.contains("\u{001B}") {
                        // This line has ANSI formatting, try to parse it as columnar data
                        parseColumnarLine(line)
                    } else {
                        // Regular line
                        Text(line)
                            .font(.system(size: 12, weight: .regular, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }
    
    private var processedLines: [String] {
        text.components(separatedBy: "\n")
    }
    
    @ViewBuilder
    private func parseColumnarLine(_ line: String) -> some View {
        // Remove ANSI escape codes but try to preserve column structure
        let cleanLine = line
            .replacingOccurrences(of: "\u{001B}[", with: "§")
            .split(separator: "§")
            .map { segment -> String in
                if let mIndex = segment.firstIndex(of: "m") {
                    let afterM = segment.index(after: mIndex)
                    if afterM < segment.endIndex {
                        return String(segment[afterM...])
                    }
                }
                return String(segment)
            }
            .joined()
        
        // Split by multiple spaces to detect columns
        let components = cleanLine.split(whereSeparator: { char in
            return char == " "
        }, maxSplits: Int.max, omittingEmptySubsequences: false)
        
        // Group consecutive spaces and text
        var items: [String] = []
        var currentItem = ""
        var spaceCount = 0
        
        for component in components {
            if component.isEmpty {
                spaceCount += 1
            } else {
                if spaceCount > 2 && !currentItem.isEmpty {
                    // Multiple spaces indicate column break
                    items.append(currentItem)
                    currentItem = String(component)
                } else {
                    if !currentItem.isEmpty {
                        currentItem += String(repeating: " ", count: min(spaceCount, 1))
                    }
                    currentItem += String(component)
                }
                spaceCount = 0
            }
        }
        
        if !currentItem.isEmpty {
            items.append(currentItem)
        }
        
        // Display in a grid-like layout
        if items.count > 1 {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 400))], alignment: .leading, spacing: 10) {
                ForEach(items, id: \.self) { item in
                    Text(item.trimmingCharacters(in: .whitespaces))
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            Text(cleanLine)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundColor(.primary)
        }
    }
}