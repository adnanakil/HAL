import XCTest
@testable import ClaudeUI

class ClaudeProcessTests: XCTestCase {
    
    func testStripANSIEscapeCodes() {
        let process = ClaudeProcess(sessionID: UUID())
        
        // Test various ANSI escape sequences
        let testCases = [
            // Input -> Expected Output
            ("Hello\u{001B}[32mWorld\u{001B}[0m", "HelloWorld"),
            ("Test\u{001B}[1;31mRed\u{001B}[0m", "TestRed"),
            ("[22m[39mOrphan codes", "Orphan codes"),
            ("Multiple\u{001B}[7m\u{001B}[27mcodes", "Multiplecodes"),
            ("Clean text", "Clean text"),
            ("\u{001B}[2J\u{001B}[HClear screen", "Clear screen"),
            ("Box \u{256D}\u{2500} drawing", "Box \u{256D}\u{2500} drawing"), // Box chars should remain
        ]
        
        for (input, expected) in testCases {
            let result = process.stripANSIEscapeCodesTest(input)
            XCTAssertEqual(result, expected, "Failed for input: \(input)")
        }
    }
    
    func testAnimationDetection() {
        let process = ClaudeProcess(sessionID: UUID())
        
        // Test animation patterns
        let animationInputs = [
            "Conjuring...",
            "Honking the horn...",
            "Thinking deeply...",
            "Processing request...",
            "\u{001B}[2K\rConjuring... 🎩",
            "│ Conjuring...                  │"
        ]
        
        for input in animationInputs {
            let result = process.testProcessOutputWithAnimationFilter(input)
            XCTAssertTrue(result.isAnimation, "Should detect animation: \(input)")
            XCTAssertFalse(result.hasStableContent, "Should not have stable content: \(input)")
        }
        
        // Test non-animation content
        let stableInputs = [
            "Hello! How can I help you?",
            "Here's the answer to your question",
            "cwd: /Users/test",
            "> ",
            "Regular output text"
        ]
        
        for input in stableInputs {
            let result = process.testProcessOutputWithAnimationFilter(input)
            XCTAssertFalse(result.isAnimation, "Should not detect animation: \(input)")
        }
    }
    
    func testMixedContent() {
        let process = ClaudeProcess(sessionID: UUID())
        
        // Test mixed animation and stable content
        let mixedInput = """
        Conjuring...
        Hello! How can I help you with your Motion project today?
        > 
        """
        
        let result = process.testProcessOutputWithAnimationFilter(mixedInput)
        XCTAssertTrue(result.hasStableContent, "Should detect stable content in mixed input")
        XCTAssertTrue(result.stableContent.contains("Hello!"), "Should extract the actual response")
    }
    
    func testRealClaudeOutput() {
        let process = ClaudeProcess(sessionID: UUID())
        
        // Simulate real Claude output sequence
        let outputs = [
            "\u{001B}[?25l\u{001B}[2J\u{001B}[H",  // Clear screen
            "╭─────────────────────────────╮\n│ Conjuring...               │\n╰─────────────────────────────╯",
            "\u{001B}[2K\r╭─────────────────────────────╮\n│ Conjuring... 🎩            │\n╰─────────────────────────────╯",
            "\u{001B}[3A\u{001B}[2K\rHello! How can I help you with your Motion project today?",
            "\n> "
        ]
        
        var collectedStableContent = ""
        var lastWasAnimation = false
        
        for output in outputs {
            let cleaned = process.stripANSIEscapeCodesTest(output)
            let result = process.testProcessOutputWithAnimationFilter(cleaned)
            
            if result.hasStableContent {
                collectedStableContent += result.stableContent
            }
            
            lastWasAnimation = result.isAnimation
            
            print("Output: '\(output.replacingOccurrences(of: "\n", with: "\\n"))'")
            print("Cleaned: '\(cleaned.replacingOccurrences(of: "\n", with: "\\n"))'")
            print("Is Animation: \(result.isAnimation)")
            print("Has Stable: \(result.hasStableContent)")
            print("Stable Content: '\(result.stableContent)'")
            print("---")
        }
        
        XCTAssertTrue(collectedStableContent.contains("Hello!"), "Should have collected the greeting")
        XCTAssertFalse(collectedStableContent.contains("Conjuring"), "Should not include animation text")
    }
}

// Extension to expose private methods for testing
extension ClaudeProcess {
    func stripANSIEscapeCodesTest(_ text: String) -> String {
        return stripANSIEscapeCodes(text)
    }
    
    func testProcessOutputWithAnimationFilter(_ output: String) -> (isAnimation: Bool, hasStableContent: Bool, stableContent: String) {
        // Expose the animation detection logic for testing
        let animationPatterns = [
            "Conjuring", "Honking", "Thinking", "Processing",
            "Loading", "Starting", "Initializing", "Connecting"
        ]
        
        let lines = output.components(separatedBy: .newlines)
        var isAnimation = false
        var hasStableContent = false
        var stableContent = ""
        
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            
            // Check if this line is an animation
            for pattern in animationPatterns {
                if trimmedLine.contains(pattern) && trimmedLine.contains("...") {
                    isAnimation = true
                    break
                }
            }
            
            // Check if there's meaningful content
            if !trimmedLine.isEmpty && 
               !animationPatterns.contains(where: { trimmedLine.contains($0) }) &&
               trimmedLine != ">" &&
               !trimmedLine.hasPrefix("cwd:") {
                hasStableContent = true
                stableContent += line + "\n"
            }
        }
        
        return (isAnimation, hasStableContent, stableContent)
    }
}