import Foundation

// ANSI color codes
struct ANSIColor {
    let foreground: Int?
    let background: Int?
    let bold: Bool
    let italic: Bool
    let underline: Bool
    
    static let `default` = ANSIColor(foreground: nil, background: nil, bold: false, italic: false, underline: false)
}

// A single character with its attributes
struct TerminalCharacter {
    let char: Character
    let color: ANSIColor
    
    init(char: Character = " ", color: ANSIColor = .default) {
        self.char = char
        self.color = color
    }
}

// Terminal buffer that maintains screen state
class TerminalBuffer {
    private var width: Int
    private var height: Int
    private var buffer: [[TerminalCharacter]]
    private var cursorX: Int = 0
    private var cursorY: Int = 0
    private var savedCursorX: Int = 0
    private var savedCursorY: Int = 0
    private var currentColor: ANSIColor = .default
    private var scrollTop: Int = 0
    private var scrollBottom: Int
    
    // Modes
    private var cursorVisible = true
    private var wrapMode = true
    private var insertMode = false
    
    init(width: Int = 80, height: Int = 24) {
        self.width = width
        self.height = height
        self.scrollBottom = height - 1
        self.buffer = Array(repeating: Array(repeating: TerminalCharacter(), count: width), count: height)
    }
    
    // Get the current screen content as a string
    func getScreenContent() -> String {
        var result = ""
        for row in buffer {
            for char in row {
                result.append(char.char)
            }
            result.append("\n")
        }
        return result.trimmingCharacters(in: .newlines)
    }
    
    // Process input data
    func process(_ data: Data) {
        let string = String(data: data, encoding: .utf8) ?? ""
        var index = string.startIndex
        
        while index < string.endIndex {
            let char = string[index]
            
            if char == "\u{1B}" { // ESC
                index = processEscapeSequence(string, from: string.index(after: index))
            } else {
                processCharacter(char)
                index = string.index(after: index)
            }
        }
    }
    
    private func processCharacter(_ char: Character) {
        switch char {
        case "\r": // Carriage return
            cursorX = 0
        case "\n": // Line feed
            newLine()
        case "\u{08}", "\u{7F}": // Backspace/Delete
            if cursorX > 0 {
                cursorX -= 1
                buffer[cursorY][cursorX] = TerminalCharacter()
            }
        case "\t": // Tab
            cursorX = min((cursorX / 8 + 1) * 8, width - 1)
        default:
            // Normal character
            if cursorX < width {
                buffer[cursorY][cursorX] = TerminalCharacter(char: char, color: currentColor)
                cursorX += 1
                
                if cursorX >= width && wrapMode {
                    cursorX = 0
                    newLine()
                }
            }
        }
    }
    
    private func newLine() {
        cursorY += 1
        if cursorY > scrollBottom {
            scrollUp()
            cursorY = scrollBottom
        }
    }
    
    private func scrollUp() {
        // Move all lines up by one in the scroll region
        for y in scrollTop..<scrollBottom {
            buffer[y] = buffer[y + 1]
        }
        // Clear the bottom line
        buffer[scrollBottom] = Array(repeating: TerminalCharacter(), count: width)
    }
    
    private func processEscapeSequence(_ string: String, from index: String.Index) -> String.Index {
        guard index < string.endIndex else { return index }
        
        let char = string[index]
        
        switch char {
        case "[": // CSI sequence
            return processCSI(string, from: string.index(after: index))
        case "7": // Save cursor
            savedCursorX = cursorX
            savedCursorY = cursorY
            return string.index(after: index)
        case "8": // Restore cursor
            cursorX = savedCursorX
            cursorY = savedCursorY
            return string.index(after: index)
        case "M": // Reverse line feed
            if cursorY > scrollTop {
                cursorY -= 1
            }
            return string.index(after: index)
        default:
            return string.index(after: index)
        }
    }
    
    private func processCSI(_ string: String, from startIndex: String.Index) -> String.Index {
        var index = startIndex
        var params: [Int] = []
        var currentParam = ""
        
        // Parse parameters
        while index < string.endIndex {
            let char = string[index]
            
            if char >= "0" && char <= "9" {
                currentParam.append(char)
            } else if char == ";" {
                params.append(Int(currentParam) ?? 0)
                currentParam = ""
            } else {
                // Command character
                if !currentParam.isEmpty {
                    params.append(Int(currentParam) ?? 0)
                }
                
                executeCSI(command: char, params: params)
                return string.index(after: index)
            }
            
            index = string.index(after: index)
        }
        
        return index
    }
    
    private func executeCSI(command: Character, params: [Int]) {
        switch command {
        case "A": // Cursor up
            let n = params.first ?? 1
            cursorY = max(0, cursorY - n)
            
        case "B": // Cursor down
            let n = params.first ?? 1
            cursorY = min(height - 1, cursorY + n)
            
        case "C": // Cursor forward
            let n = params.first ?? 1
            cursorX = min(width - 1, cursorX + n)
            
        case "D": // Cursor back
            let n = params.first ?? 1
            cursorX = max(0, cursorX - n)
            
        case "H", "f": // Cursor position
            cursorY = max(0, min(height - 1, (params.first ?? 1) - 1))
            cursorX = max(0, min(width - 1, (params.count > 1 ? params[1] : 1) - 1))
            
        case "J": // Erase display
            let mode = params.first ?? 0
            switch mode {
            case 0: // Clear from cursor to end
                clearFromCursor()
            case 1: // Clear from start to cursor
                clearToCursor()
            case 2: // Clear entire screen
                clearScreen()
            default:
                break
            }
            
        case "K": // Erase line
            let mode = params.first ?? 0
            switch mode {
            case 0: // Clear from cursor to end of line
                for x in cursorX..<width {
                    buffer[cursorY][x] = TerminalCharacter()
                }
            case 1: // Clear from start to cursor
                for x in 0...cursorX {
                    buffer[cursorY][x] = TerminalCharacter()
                }
            case 2: // Clear entire line
                buffer[cursorY] = Array(repeating: TerminalCharacter(), count: width)
            default:
                break
            }
            
        case "m": // Set graphics mode (colors)
            processColorCodes(params)
            
        case "G": // Cursor horizontal absolute
            cursorX = max(0, min(width - 1, (params.first ?? 1) - 1))
            
        case "r": // Set scroll region
            if params.count >= 2 {
                scrollTop = max(0, params[0] - 1)
                scrollBottom = min(height - 1, params[1] - 1)
            } else {
                scrollTop = 0
                scrollBottom = height - 1
            }
            
        case "h": // Set mode
            processSetMode(params)
            
        case "l": // Reset mode
            processResetMode(params)
            
        default:
            // Ignore unknown commands
            break
        }
    }
    
    private func processColorCodes(_ params: [Int]) {
        var i = 0
        while i < params.count {
            let code = params[i]
            
            switch code {
            case 0: // Reset
                currentColor = .default
            case 1: // Bold
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: currentColor.background,
                    bold: true,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            case 3: // Italic
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: currentColor.background,
                    bold: currentColor.bold,
                    italic: true,
                    underline: currentColor.underline
                )
            case 4: // Underline
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: currentColor.background,
                    bold: currentColor.bold,
                    italic: currentColor.italic,
                    underline: true
                )
            case 22: // Not bold
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: currentColor.background,
                    bold: false,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            case 23: // Not italic
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: currentColor.background,
                    bold: currentColor.bold,
                    italic: false,
                    underline: currentColor.underline
                )
            case 30...37: // Foreground color
                currentColor = ANSIColor(
                    foreground: code - 30,
                    background: currentColor.background,
                    bold: currentColor.bold,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            case 38: // Extended foreground color
                if i + 2 < params.count && params[i + 1] == 5 {
                    currentColor = ANSIColor(
                        foreground: params[i + 2],
                        background: currentColor.background,
                        bold: currentColor.bold,
                        italic: currentColor.italic,
                        underline: currentColor.underline
                    )
                    i += 2
                }
            case 39: // Default foreground
                currentColor = ANSIColor(
                    foreground: nil,
                    background: currentColor.background,
                    bold: currentColor.bold,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            case 40...47: // Background color
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: code - 40,
                    bold: currentColor.bold,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            case 48: // Extended background color
                if i + 2 < params.count && params[i + 1] == 5 {
                    currentColor = ANSIColor(
                        foreground: currentColor.foreground,
                        background: params[i + 2],
                        bold: currentColor.bold,
                        italic: currentColor.italic,
                        underline: currentColor.underline
                    )
                    i += 2
                }
            case 49: // Default background
                currentColor = ANSIColor(
                    foreground: currentColor.foreground,
                    background: nil,
                    bold: currentColor.bold,
                    italic: currentColor.italic,
                    underline: currentColor.underline
                )
            default:
                break
            }
            
            i += 1
        }
    }
    
    private func processSetMode(_ params: [Int]) {
        for param in params {
            switch param {
            case 4: // Insert mode
                insertMode = true
            case 7: // Wrap mode
                wrapMode = true
            case 25: // Show cursor
                cursorVisible = true
            case 2004: // Bracketed paste mode
                // Just track it, don't need to do anything special
                break
            default:
                break
            }
        }
    }
    
    private func processResetMode(_ params: [Int]) {
        for param in params {
            switch param {
            case 4: // Replace mode
                insertMode = false
            case 7: // No wrap mode
                wrapMode = false
            case 25: // Hide cursor
                cursorVisible = false
            case 2004: // Bracketed paste mode off
                // Just track it
                break
            default:
                break
            }
        }
    }
    
    private func clearScreen() {
        buffer = Array(repeating: Array(repeating: TerminalCharacter(), count: width), count: height)
        cursorX = 0
        cursorY = 0
    }
    
    private func clearFromCursor() {
        // Clear rest of current line
        for x in cursorX..<width {
            buffer[cursorY][x] = TerminalCharacter()
        }
        // Clear all lines below
        for y in (cursorY + 1)..<height {
            buffer[y] = Array(repeating: TerminalCharacter(), count: width)
        }
    }
    
    private func clearToCursor() {
        // Clear start of current line to cursor
        for x in 0...cursorX {
            buffer[cursorY][x] = TerminalCharacter()
        }
        // Clear all lines above
        for y in 0..<cursorY {
            buffer[y] = Array(repeating: TerminalCharacter(), count: width)
        }
    }
    
    // Get cursor position
    func getCursorPosition() -> (x: Int, y: Int) {
        return (cursorX, cursorY)
    }
    
    // Check if cursor is visible
    func isCursorVisible() -> Bool {
        return cursorVisible
    }
}