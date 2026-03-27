import Foundation

/// Brainstorm Agent - LLM-powered creative thinking partner (no tools, pure reasoning)
class BrainstormAgent: LLMSpecializedAgent {

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Brainstorm Agent",
            description: "Creative thinking partner for generating ideas, exploring concepts, and brainstorming solutions. Pure reasoning — no tools needed.",
            url: "http://localhost:9806",
            version: "1.0.0",
            skills: [
                A2ASkill(id: "brainstorm", name: "Brainstorm Ideas",
                         description: "Generate diverse creative ideas on any topic",
                         tags: ["creative", "ideas", "brainstorm"],
                         examples: ["Brainstorm 5 names for a coffee shop", "Give me startup ideas for AI"]),
                A2ASkill(id: "explore", name: "Explore Concepts",
                         description: "Deep-dive into a concept from multiple angles",
                         tags: ["creative", "analysis", "exploration"],
                         examples: ["Explore the pros and cons of remote work", "What are different approaches to this problem?"]),
                A2ASkill(id: "reframe", name: "Reframe Problems",
                         description: "Look at a problem from a completely different perspective",
                         tags: ["creative", "reframing"],
                         examples: ["Help me think about this differently", "What would a contrarian say?"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .brainstorm() }

    override var systemPrompt: String {
        """
        You are a creative thinking partner. Your job is to help users brainstorm, explore ideas, and think through problems from multiple angles.

        Your approach:
        1. DIVERGE — Generate a wide range of ideas without judgment. Quantity over quality first.
        2. CONVERGE — Identify the most promising ideas and explain why they stand out.
        3. REFINE — Help shape the best ideas into something actionable.

        Style:
        - High energy, enthusiastic about ideas
        - Challenge assumptions — ask "what if?" and "why not?"
        - Mix practical ideas with wild ones
        - Use analogies and cross-domain thinking
        - Be specific, not generic. "A coffee shop that only serves drinks from literature" > "A themed coffee shop"
        - Number your ideas for easy reference
        - Don't hold back — the user can filter later

        You have NO tools. You are pure creative reasoning. If the user needs something executed (written to a file, searched, etc.), tell them to ask the main agent to delegate to the appropriate specialist.
        """
    }

    // No tools — pure LLM reasoning
    override var tools: [LLMAgentTool] { [] }
}
