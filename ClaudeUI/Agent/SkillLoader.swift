import Foundation

/// Loads and manages skills (domain expertise) for the agent
class SkillLoader {
    private var loadedSkills: [String: Skill] = [:]
    private var availableSkills: [String: Skill] = [:]
    private let skillsDirectory: URL

    init(workingDirectory: URL) {
        self.skillsDirectory = workingDirectory.appendingPathComponent(".claude/skills")
        loadAvailableSkills()
        registerBuiltinSkills()
    }

    // MARK: - Skill Management

    func load(_ skillId: String) -> Skill? {
        if let skill = loadedSkills[skillId] {
            return skill
        }

        if let skill = availableSkills[skillId] {
            loadedSkills[skillId] = skill
            return skill
        }

        return nil
    }

    func unload(_ skillId: String) {
        loadedSkills.removeValue(forKey: skillId)
    }

    func isLoaded(_ skillId: String) -> Bool {
        loadedSkills[skillId] != nil
    }

    func listAvailable() -> [Skill] {
        Array(availableSkills.values)
    }

    func listLoaded() -> [Skill] {
        Array(loadedSkills.values)
    }

    // MARK: - Skill Context

    func getLoadedSkillsContext() -> String {
        guard !loadedSkills.isEmpty else { return "" }

        var context = "## Active Skills\n\n"
        for skill in loadedSkills.values {
            context += "### \(skill.name)\n"
            context += skill.systemPrompt
            context += "\n\n"
        }
        return context
    }

    // MARK: - Custom Skill Registration

    func registerSkill(_ skill: Skill) {
        availableSkills[skill.id] = skill
        saveCustomSkills()
    }

    func removeSkill(_ skillId: String) {
        availableSkills.removeValue(forKey: skillId)
        loadedSkills.removeValue(forKey: skillId)
        saveCustomSkills()
    }

    // MARK: - Built-in Skills

    private func registerBuiltinSkills() {
        // Code Review Skill
        availableSkills["code-review"] = Skill(
            id: "code-review",
            name: "Code Review",
            description: "Systematic code review methodology",
            systemPrompt: """
            When reviewing code, follow this systematic approach:

            1. **Security Check**: Look for injection vulnerabilities, authentication issues, data exposure
            2. **Error Handling**: Verify proper error handling and edge cases
            3. **Performance**: Identify potential bottlenecks, N+1 queries, unnecessary allocations
            4. **Maintainability**: Check naming, structure, documentation, complexity
            5. **Testing**: Verify test coverage and test quality

            Format your review as:
            - 🔴 Critical: Must fix before merge
            - 🟡 Warning: Should fix but not blocking
            - 🟢 Suggestion: Nice to have improvements
            - ✅ Good: Positive observations
            """,
            tools: nil,
            examples: nil
        )

        // Refactoring Skill
        availableSkills["refactor"] = Skill(
            id: "refactor",
            name: "Refactoring",
            description: "Safe refactoring patterns and techniques",
            systemPrompt: """
            When refactoring code:

            1. **Understand First**: Read and understand the existing code completely
            2. **Test Coverage**: Ensure tests exist before refactoring
            3. **Small Steps**: Make small, incremental changes
            4. **Preserve Behavior**: Don't change functionality while refactoring
            5. **Common Patterns**:
               - Extract Method: Pull out reusable code blocks
               - Extract Variable: Name complex expressions
               - Inline: Remove unnecessary indirection
               - Rename: Improve naming for clarity
               - Move: Relocate code to better locations

            Always run tests after each refactoring step.
            """,
            tools: nil,
            examples: nil
        )

        // Debugging Skill
        availableSkills["debug"] = Skill(
            id: "debug",
            name: "Debugging",
            description: "Systematic debugging approach",
            systemPrompt: """
            When debugging issues:

            1. **Reproduce**: Confirm you can reproduce the issue
            2. **Isolate**: Narrow down where the problem occurs
            3. **Hypothesize**: Form theories about the cause
            4. **Test**: Verify each hypothesis systematically
            5. **Fix**: Make minimal changes to fix the root cause
            6. **Verify**: Confirm the fix works and doesn't break other things

            Debugging tools to use:
            - Add strategic print/log statements
            - Use grep to find related code
            - Read error messages carefully
            - Check recent changes (git log, git diff)
            """,
            tools: nil,
            examples: nil
        )

        // Swift/iOS Skill
        availableSkills["swift-ios"] = Skill(
            id: "swift-ios",
            name: "Swift & iOS Development",
            description: "Best practices for Swift and iOS development",
            systemPrompt: """
            Swift & iOS Development Guidelines:

            **Swift Style**:
            - Use `let` over `var` when possible
            - Prefer value types (structs) over reference types (classes)
            - Use optionals safely with `guard let`, `if let`, or `??`
            - Follow Swift naming conventions (camelCase, descriptive names)

            **SwiftUI**:
            - Keep views small and composable
            - Use @State for local state, @Binding for child views
            - Use @StateObject for owned ObservableObjects
            - Use @ObservedObject for injected ObservableObjects
            - Avoid heavy computation in view body

            **Architecture**:
            - Separate UI from business logic
            - Use dependency injection
            - Handle errors gracefully
            - Test business logic independently

            **Performance**:
            - Avoid force unwrapping in production code
            - Use lazy loading for expensive operations
            - Profile with Instruments for bottlenecks
            """,
            tools: nil,
            examples: nil
        )

        // Git Skill
        availableSkills["git"] = Skill(
            id: "git",
            name: "Git Operations",
            description: "Git best practices and workflows",
            systemPrompt: """
            Git Guidelines:

            **Commits**:
            - Write clear, descriptive commit messages
            - Use present tense ("Add feature" not "Added feature")
            - Keep commits focused on single changes
            - Never commit secrets or credentials

            **Branches**:
            - Use feature branches for new work
            - Keep main/master always deployable
            - Delete branches after merging

            **Common Operations**:
            - `git status` - Check current state
            - `git diff` - See unstaged changes
            - `git log --oneline -10` - Recent history
            - `git stash` - Temporarily save changes
            - `git reset --soft HEAD~1` - Undo last commit (keep changes)

            **Safety**:
            - Never force push to shared branches
            - Always pull before pushing
            - Use `git add -p` for partial staging
            """,
            tools: nil,
            examples: nil
        )
    }

    // MARK: - Persistence

    private func loadAvailableSkills() {
        let customSkillsFile = skillsDirectory.appendingPathComponent("custom.json")
        guard FileManager.default.fileExists(atPath: customSkillsFile.path) else { return }

        do {
            let data = try Data(contentsOf: customSkillsFile)
            let skills = try JSONDecoder().decode([Skill].self, from: data)
            for skill in skills {
                availableSkills[skill.id] = skill
            }
        } catch {
            print("Failed to load custom skills: \(error)")
        }
    }

    private func saveCustomSkills() {
        let customSkills = availableSkills.values.filter { skill in
            // Filter out builtin skills
            !["code-review", "refactor", "debug", "swift-ios", "git"].contains(skill.id)
        }

        guard !customSkills.isEmpty else { return }

        do {
            try FileManager.default.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Array(customSkills))
            try data.write(to: skillsDirectory.appendingPathComponent("custom.json"))
        } catch {
            print("Failed to save custom skills: \(error)")
        }
    }
}

// MARK: - Skill Tool Integration

extension SkillLoader {
    struct SkillToolInput: Codable {
        let action: SkillAction
        let skillId: String?
        let skill: Skill?

        enum SkillAction: String, Codable {
            case load
            case unload
            case list
            case create
        }
    }

    func handleSkillTool(_ input: SkillToolInput) -> ToolExecutionResult {
        switch input.action {
        case .load:
            guard let skillId = input.skillId else {
                return .error("Missing skillId for load action")
            }
            if let skill = load(skillId) {
                return .success("Loaded skill: \(skill.name)\n\n\(skill.systemPrompt.prefix(200))...")
            } else {
                return .error("Skill not found: \(skillId). Available: \(listAvailable().map { $0.id }.joined(separator: ", "))")
            }

        case .unload:
            guard let skillId = input.skillId else {
                return .error("Missing skillId for unload action")
            }
            unload(skillId)
            return .success("Unloaded skill: \(skillId)")

        case .list:
            let available = listAvailable()
            let loaded = listLoaded()
            var result = "Available skills:\n"
            for skill in available {
                let status = loaded.contains(where: { $0.id == skill.id }) ? "✅" : "⬜"
                result += "\(status) \(skill.id): \(skill.description)\n"
            }
            return .success(result)

        case .create:
            guard let skill = input.skill else {
                return .error("Missing skill definition for create action")
            }
            registerSkill(skill)
            return .success("Created skill: \(skill.name)")
        }
    }
}
