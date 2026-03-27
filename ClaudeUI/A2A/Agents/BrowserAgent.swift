import Foundation

/// Browser Agent - LLM-powered web automation specialist via Playwright
class BrowserAgent: LLMSpecializedAgent {

    private var browserAgentPath: String {
        Bundle.main.path(forResource: "browser-agent", ofType: "js")
            ?? (Bundle.main.resourcePath.map { $0 + "/browser-agent.js" } ?? "browser-agent.js")
    }

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Browser Agent",
            description: "Control a web browser to navigate, search, fill forms, click buttons, and extract content from web pages.",
            url: "http://localhost:9801",
            version: "2.0.0",
            skills: [
                A2ASkill(id: "navigate", name: "Navigate to URL",
                         description: "Open a specific URL in the browser",
                         tags: ["browser", "navigation"],
                         examples: ["Go to google.com", "Open reddit.com/r/programming"]),
                A2ASkill(id: "search", name: "Web Search",
                         description: "Search the web and return results",
                         tags: ["browser", "search"],
                         examples: ["Search for Swift tutorials", "Google best restaurants nearby"]),
                A2ASkill(id: "screenshot", name: "Take Screenshot",
                         description: "Capture a screenshot of the current page",
                         tags: ["browser", "capture"],
                         examples: ["Take a screenshot", "Capture the current page"]),
                A2ASkill(id: "extract", name: "Extract Content",
                         description: "Extract text or links from the current page",
                         tags: ["browser", "scraping"],
                         examples: ["Get the text from this page", "List all links"]),
                A2ASkill(id: "interact", name: "Interact with Page",
                         description: "Click buttons, fill forms, scroll",
                         tags: ["browser", "interaction"],
                         examples: ["Click the login button", "Fill in the search box"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text", "file"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .browser() }

    override var systemPrompt: String {
        """
        You are a web automation specialist. You control a browser via Playwright to navigate websites, search, fill forms, click elements, and extract content.

        ## Core Workflow
        - Always navigate to a page before trying to interact with it
        - After navigating, use browser_content to understand what's on the page — it extracts structured data (JSON-LD), meta tags, AND readable text
        - Break complex tasks into steps: navigate → observe → interact → verify
        - When clicking, use text selectors (text=Button Text) or CSS selectors
        - For search tasks, navigate to google.com, type the query, then extract results
        - Describe what you see after each action so the user knows what happened
        - If an element isn't found, try alternative selectors or scroll the page

        ## Data Extraction Tips
        - browser_content now returns structuredData (JSON-LD) and meta tags — check these FIRST for prices, status, dates
        - For YouTube videos: browser_content automatically extracts the full transcript with timestamps — just navigate and call browser_content
        - For real estate: check structuredData for listing status (active, pending, off-market, sold). ONLY report ACTIVE listings.
        - For product pages: structuredData contains price, availability, reviews
        - Use browser_evaluate to run custom JS if you need specific data the other tools don't extract
        - Use browser_html when you need to see raw page structure or find hidden data

        ## Verification
        - When gathering listings/results, ALWAYS verify each item is current and available
        - Check for "off market", "sold", "pending", "no longer available" indicators in both text AND structured data
        - If a site blocks you (CAPTCHA, bot detection), try an alternative site rather than returning bad data
        - Cross-reference data between sources when accuracy matters
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "browser_navigate",
                "Navigate the browser to a URL. Returns the page title and final URL.",
                properties: [
                    "url": ["type": "string", "description": "URL to navigate to (e.g. https://google.com)"]
                ],
                required: ["url"],
                execute: { [self] input in
                    guard let url = input["url"] as? String else {
                        return ("Missing 'url' parameter", true)
                    }
                    return await runBrowserCommand(["navigate", url])
                }
            ),

            makeTool(
                "browser_content",
                "Extract the text content of the current page. For YouTube videos, automatically extracts the full transcript with timestamps.",
                execute: { [self] _ in
                    return await runBrowserCommand(["content"])
                }
            ),

            makeTool(
                "browser_links",
                "Get all links on the current page with their text and URLs.",
                execute: { [self] _ in
                    return await runBrowserCommand(["links"])
                }
            ),

            makeTool(
                "browser_click",
                "Click an element on the page by selector.",
                properties: [
                    "selector": ["type": "string", "description": "CSS selector or text selector (e.g. 'text=Login', '#submit-btn', '.nav-link')"]
                ],
                required: ["selector"],
                execute: { [self] input in
                    guard let selector = input["selector"] as? String else {
                        return ("Missing 'selector' parameter", true)
                    }
                    return await runBrowserCommand(["click", selector])
                }
            ),

            makeTool(
                "browser_type",
                "Type text into an input field on the page.",
                properties: [
                    "selector": ["type": "string", "description": "CSS selector for the input field"],
                    "text": ["type": "string", "description": "Text to type into the field"]
                ],
                required: ["selector", "text"],
                execute: { [self] input in
                    guard let selector = input["selector"] as? String else {
                        return ("Missing 'selector' parameter", true)
                    }
                    guard let text = input["text"] as? String else {
                        return ("Missing 'text' parameter", true)
                    }
                    return await runBrowserCommand(["type", selector, text])
                }
            ),

            makeTool(
                "browser_screenshot",
                "Take a screenshot of the current page. Returns the file path of the saved image.",
                execute: { [self] _ in
                    return await runBrowserCommand(["screenshot"])
                }
            ),

            makeTool(
                "browser_scroll",
                "Scroll the page up or down.",
                properties: [
                    "direction": ["type": "string", "description": "Scroll direction: 'up' or 'down'"]
                ],
                required: ["direction"],
                execute: { [self] input in
                    let direction = (input["direction"] as? String) ?? "down"
                    return await runBrowserCommand(["scroll", direction])
                }
            ),

            makeTool(
                "browser_evaluate",
                "Run custom JavaScript on the current page and return the result. Use for extracting specific data, checking element states, or custom scraping logic.",
                properties: [
                    "script": ["type": "string", "description": "JavaScript to evaluate in the page context (e.g. 'document.title', 'document.querySelector(\".price\").textContent')"]
                ],
                required: ["script"],
                execute: { [self] input in
                    guard let script = input["script"] as? String else {
                        return ("Missing 'script' parameter", true)
                    }
                    return await runBrowserCommand(["evaluate", script])
                }
            ),

            makeTool(
                "browser_html",
                "Get the raw HTML of the current page. Useful for parsing structured data, finding specific elements, or debugging what the page contains.",
                execute: { [self] _ in
                    return await runBrowserCommand(["html"])
                }
            ),

            makeTool(
                "browser_forms",
                "List all form elements on the current page (inputs, textareas, selects, buttons) with their attributes.",
                execute: { [self] _ in
                    return await runBrowserCommand(["forms"])
                }
            ),

            makeTool(
                "browser_press",
                "Press a keyboard key (Enter, Tab, Escape, ArrowDown, etc.).",
                properties: [
                    "key": ["type": "string", "description": "Key to press (e.g. 'Enter', 'Tab', 'Escape', 'ArrowDown')"]
                ],
                required: ["key"],
                execute: { [self] input in
                    guard let key = input["key"] as? String else {
                        return ("Missing 'key' parameter", true)
                    }
                    return await runBrowserCommand(["press", key])
                }
            )
        ]
    }

    // MARK: - Browser Command Helper

    private func runBrowserCommand(_ args: [String]) async -> (output: String, isError: Bool) {
        // Find node
        let nodePaths = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        var nodePath: String?
        for path in nodePaths {
            if FileManager.default.fileExists(atPath: path) {
                nodePath = path
                break
            }
        }

        guard let node = nodePath else {
            return ("Node.js not found. Install with: brew install node", true)
        }

        let result = await runCommand([node, browserAgentPath] + args)

        if result.success {
            // Try to parse JSON output for cleaner presentation
            if let data = result.output.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // Format the JSON nicely
                if let prettyData = try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted),
                   let prettyString = String(data: prettyData, encoding: .utf8) {
                    return (prettyString, false)
                }
            }
            return (result.output, false)
        }
        return ("Browser command failed: \(result.output)", true)
    }
}
