# ClaudeUI Implementation Plan

## Goal
Complete ClaudeUI with full Claude Code functionality including planning mode, execution tracking, and progress visualization against the plan.

---

## Current State Assessment

### What Works
- PTY-based terminal emulation with Claude CLI subprocess
- Multi-session management (tabs, create/delete sessions)
- ANSI escape sequence parsing
- Basic input/output flow
- Real-time streaming output

### What's Missing
- Plan mode detection and visualization
- Task/step progress tracking
- Structured output parsing (tool usage, file changes)
- Plan approval workflow
- Execution state management
- Rich UI for Claude Code features

---

## Implementation Phases

### Phase 1: Data Models (Foundation)

**Files to create/modify:**
- `ClaudeUI/Models/PlanModels.swift` (new)
- `ClaudeUI/Models.swift` (extend)

**New data structures:**

```swift
// Plan representation
struct ExecutionPlan: Identifiable {
    let id = UUID()
    var title: String
    var steps: [PlanStep]
    var status: PlanStatus
    var createdAt: Date
    var approvedAt: Date?
}

enum PlanStatus {
    case draft
    case awaitingApproval
    case approved
    case executing
    case completed
    case failed(String)
}

struct PlanStep: Identifiable {
    let id = UUID()
    var number: Int
    var description: String
    var status: StepStatus
    var subSteps: [String]?
    var filesAffected: [String]?
}

enum StepStatus {
    case pending
    case inProgress
    case completed
    case skipped
    case failed(String)
}

// Tool usage tracking
struct ToolExecution: Identifiable {
    let id = UUID()
    let toolName: String
    let parameters: [String: String]
    let timestamp: Date
    var result: ToolResult?
}

enum ToolResult {
    case success(String)
    case failure(String)
    case pending
}

// File change tracking
struct FileChange: Identifiable {
    let id = UUID()
    let filePath: String
    let changeType: FileChangeType
    let timestamp: Date
}

enum FileChangeType {
    case created
    case modified
    case deleted
    case read
}
```

---

### Phase 2: Output Parser (Intelligence Layer)

**Files to create:**
- `ClaudeUI/Services/OutputParser.swift` (new)
- `ClaudeUI/Services/PlanDetector.swift` (new)

**Responsibilities:**

1. **Plan Detection**
   - Detect when Claude enters plan mode (look for plan mode indicators)
   - Parse plan content from terminal output
   - Extract numbered steps and descriptions

2. **Tool Usage Detection**
   - Detect tool invocations (Read, Write, Edit, Bash, etc.)
   - Parse tool parameters
   - Capture tool results

3. **Progress Detection**
   - Detect step completion markers
   - Track "in progress" indicators (spinners, status text)
   - Identify task list updates

4. **Pattern Matching**
   ```swift
   class OutputParser {
       // Patterns to detect
       static let planModePattern = /Plan mode|Planning:|## Plan/
       static let stepPattern = /^(\d+)\.\s+(.+)$/
       static let toolPattern = /Using tool:\s+(\w+)/
       static let completedPattern = /\[✓\]|\[completed\]|✅/
       static let inProgressPattern = /\[→\]|\[in_progress\]|⏳/

       func parse(_ output: String) -> ParsedOutput
   }
   ```

---

### Phase 3: State Management (Controller Layer)

**Files to create/modify:**
- `ClaudeUI/Services/ExecutionStateManager.swift` (new)
- `ClaudeUI/ClaudeSessionManager.swift` (extend)

**ExecutionStateManager:**

```swift
class ExecutionStateManager: ObservableObject {
    @Published var mode: ExecutionMode = .interactive
    @Published var currentPlan: ExecutionPlan?
    @Published var currentStep: Int = 0
    @Published var toolHistory: [ToolExecution] = []
    @Published var fileChanges: [FileChange] = []
    @Published var taskList: [TaskItem] = []

    enum ExecutionMode {
        case interactive    // Normal chat
        case planning       // Building a plan
        case awaitingApproval  // Plan ready for approval
        case executing      // Running the plan
        case paused         // User paused execution
    }

    func processOutput(_ output: String)
    func approvePlan()
    func rejectPlan()
    func pauseExecution()
    func resumeExecution()
}
```

**Extend ClaudeSession:**
```swift
struct ClaudeSession: Identifiable {
    // ... existing properties
    var executionState: ExecutionStateManager?
    var currentPlan: ExecutionPlan?
}
```

---

### Phase 4: Plan View UI (Presentation Layer)

**Files to create:**
- `ClaudeUI/Views/PlanView.swift` (new)
- `ClaudeUI/Views/PlanStepRow.swift` (new)
- `ClaudeUI/Views/PlanApprovalBar.swift` (new)

**PlanView Structure:**
```
┌─────────────────────────────────────────────┐
│ 📋 Execution Plan                    [Hide] │
├─────────────────────────────────────────────┤
│ ✅ 1. Explore codebase structure            │
│ ✅ 2. Read existing Models.swift            │
│ → 3. Create PlanModels.swift                │ ← Current
│   4. Update ClaudeSessionManager            │
│   5. Create ExecutionStateManager           │
│   6. Build PlanView UI                      │
├─────────────────────────────────────────────┤
│ Progress: 2/6 steps (33%)                   │
│ [███████░░░░░░░░░░░░░░]                     │
├─────────────────────────────────────────────┤
│ [Pause] [Cancel Plan]                       │
└─────────────────────────────────────────────┘
```

**Plan Approval Bar (shown when awaiting approval):**
```
┌─────────────────────────────────────────────┐
│ ⚠️ Plan Ready for Review                     │
│                                             │
│ Claude has created a plan with 6 steps.     │
│ Review the steps above and approve to       │
│ begin execution.                            │
│                                             │
│ [Reject & Modify]  [Approve Plan ✓]         │
└─────────────────────────────────────────────┘
```

---

### Phase 5: Progress Tracking UI

**Files to create:**
- `ClaudeUI/Views/ProgressPanel.swift` (new)
- `ClaudeUI/Views/ToolActivityView.swift` (new)
- `ClaudeUI/Views/FileChangesView.swift` (new)

**ProgressPanel (collapsible sidebar or panel):**
```
┌─────────────────────────────┐
│ 🔧 Current Activity          │
├─────────────────────────────┤
│ Tool: Edit                   │
│ File: Models.swift           │
│ Status: Writing changes...   │
├─────────────────────────────┤
│ 📁 Files Changed (3)         │
│ ├─ Models.swift (modified)   │
│ ├─ PlanView.swift (created)  │
│ └─ ContentView.swift (mod)   │
├─────────────────────────────┤
│ 📋 Task List                 │
│ ✅ Create data models        │
│ → Build parser logic         │
│ ○ Implement UI views         │
└─────────────────────────────┘
```

---

### Phase 6: Enhanced Terminal Integration

**Files to modify:**
- `ClaudeUI/ClaudeProcess.swift`
- `ClaudeUI/TerminalView.swift`
- `ClaudeUI/ContentView.swift`

**Changes:**

1. **ClaudeProcess** - Add output parsing pipeline
   ```swift
   private func handleOutput(_ output: String) {
       // Existing terminal buffer processing
       terminalBuffer.process(data)

       // NEW: Parse for structured content
       let parsed = outputParser.parse(output)
       executionStateManager.processOutput(parsed)

       // Send to UI
       outputPublisher.send(screenContent)
   }
   ```

2. **TerminalView** - Split view with plan panel
   ```swift
   var body: some View {
       HSplitView {
           // Terminal output (existing)
           terminalContent

           // Plan/Progress panel (new, collapsible)
           if showPlanPanel {
               PlanProgressPanel(state: executionState)
                   .frame(minWidth: 250, maxWidth: 350)
           }
       }
   }
   ```

3. **ContentView** - Add toolbar controls
   ```swift
   .toolbar {
       ToolbarItem {
           Toggle(isOn: $showPlanPanel) {
               Label("Plan", systemImage: "list.bullet.clipboard")
           }
       }
       ToolbarItem {
           ExecutionModeIndicator(mode: executionState.mode)
       }
   }
   ```

---

### Phase 7: Interactive Controls

**Files to create:**
- `ClaudeUI/Views/ExecutionControls.swift` (new)

**Features:**
- Enter Plan Mode button (sends `/plan` command)
- Approve/Reject plan buttons
- Pause/Resume execution
- Cancel current operation
- Manual step completion override

---

### Phase 8: Persistence & History

**Files to create:**
- `ClaudeUI/Services/PlanHistory.swift` (new)

**Features:**
- Save completed plans for reference
- Store execution logs
- Enable plan replay/review
- Export plan as markdown

---

## File Structure (Final)

```
ClaudeUI/
├── ClaudeUIApp.swift
├── ContentView.swift (modified)
├── Models/
│   ├── Models.swift (existing, extended)
│   └── PlanModels.swift (new)
├── Services/
│   ├── ClaudeProcess.swift (existing, modified)
│   ├── ClaudeSessionManager.swift (existing, modified)
│   ├── OutputParser.swift (new)
│   ├── PlanDetector.swift (new)
│   ├── ExecutionStateManager.swift (new)
│   └── PlanHistory.swift (new)
├── Views/
│   ├── TerminalView.swift (existing, modified)
│   ├── PlanView.swift (new)
│   ├── PlanStepRow.swift (new)
│   ├── PlanApprovalBar.swift (new)
│   ├── ProgressPanel.swift (new)
│   ├── ToolActivityView.swift (new)
│   ├── FileChangesView.swift (new)
│   └── ExecutionControls.swift (new)
└── Assets/
```

---

## Implementation Order

| Priority | Task | Depends On | Estimated Files |
|----------|------|------------|-----------------|
| 1 | Create PlanModels.swift | - | 1 |
| 2 | Create OutputParser.swift | PlanModels | 1 |
| 3 | Create ExecutionStateManager.swift | OutputParser | 1 |
| 4 | Create PlanView.swift + PlanStepRow.swift | PlanModels | 2 |
| 5 | Create ProgressPanel.swift | ExecutionState | 1 |
| 6 | Modify ClaudeProcess.swift | OutputParser | 0 (edit) |
| 7 | Modify TerminalView.swift | PlanView, Progress | 0 (edit) |
| 8 | Create ExecutionControls.swift | ExecutionState | 1 |
| 9 | Modify ContentView.swift | All Views | 0 (edit) |
| 10 | Create PlanHistory.swift | PlanModels | 1 |

**Total new files: 8**
**Files to modify: 4**

---

## Testing Strategy

1. **Unit Tests**
   - OutputParser pattern matching
   - ExecutionStateManager state transitions
   - PlanStep status updates

2. **Integration Tests**
   - End-to-end plan detection from real Claude output
   - PTY integration with new parsing pipeline

3. **Manual Testing**
   - Run actual Claude Code commands
   - Verify plan mode detection
   - Test approval workflow
   - Validate progress tracking accuracy

---

## Success Criteria

1. When Claude enters plan mode, the plan appears in a structured view
2. Each step shows status (pending/in-progress/completed)
3. Progress bar updates as steps complete
4. User can approve/reject plans before execution
5. Tool usage is logged and displayed
6. File changes are tracked and shown
7. User can pause/resume execution
8. Plan history is preserved for the session

---

## Notes

- The output parsing will need refinement based on actual Claude Code output patterns
- Consider adding user preferences for panel visibility defaults
- Plan detection may need multiple strategies (regex, heuristics, keyword matching)
- Keep terminal view as primary - plan panel is supplementary
