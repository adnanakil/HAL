import Foundation

/// A2A Client - Calls specialized agents using the A2A protocol
class A2AClient {

    /// Discover an agent by fetching its Agent Card
    static func discoverAgent(url: String) async throws -> A2AAgentCard {
        let cardUrl = url.hasSuffix("/") ? "\(url).well-known/agent.json" : "\(url)/.well-known/agent.json"

        guard let url = URL(string: cardUrl) else {
            throw A2AClientError.invalidUrl
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw A2AClientError.discoveryFailed
        }

        return try JSONDecoder().decode(A2AAgentCard.self, from: data)
    }

    /// Send a message to an agent and wait for the response
    static func sendMessage(
        to agentUrl: String,
        message: String,
        taskId: String? = nil,
        contextId: String? = nil,
        blocking: Bool = true
    ) async throws -> A2ATask {
        guard let url = URL(string: agentUrl) else {
            throw A2AClientError.invalidUrl
        }

        // Build JSON-RPC request
        let rpcId = UUID().uuidString
        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "method": "message/send",
            "params": [
                "message": [
                    "role": "user",
                    "parts": [["type": "text", "text": message]]
                ],
                "taskId": taskId ?? UUID().uuidString,
                "contextId": contextId as Any,
                "configuration": [
                    "blocking": blocking
                ]
            ].compactMapValues { $0 }
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: request)

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = jsonData
        httpRequest.timeoutInterval = 300  // 5 minute timeout for long tasks

        let (responseData, response) = try await URLSession.shared.data(for: httpRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw A2AClientError.requestFailed(statusCode: statusCode)
        }

        // Parse JSON-RPC response
        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw A2AClientError.invalidResponse
        }

        // Check for error
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            throw A2AClientError.agentError(message: message)
        }

        // Parse result as task
        guard let result = json["result"] as? [String: Any] else {
            throw A2AClientError.invalidResponse
        }

        return try parseTask(result)
    }

    /// Get the current state of a task
    static func getTask(from agentUrl: String, taskId: String, historyLength: Int? = nil) async throws -> A2ATask {
        guard let url = URL(string: agentUrl) else {
            throw A2AClientError.invalidUrl
        }

        let rpcId = UUID().uuidString
        var params: [String: Any] = ["taskId": taskId]
        if let historyLength = historyLength {
            params["historyLength"] = historyLength
        }

        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "method": "tasks/get",
            "params": params
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: request)

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = jsonData

        let (responseData, response) = try await URLSession.shared.data(for: httpRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw A2AClientError.requestFailed(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let result = json["result"] as? [String: Any] else {
            throw A2AClientError.invalidResponse
        }

        return try parseTask(result)
    }

    /// List all tasks from an agent
    static func listTasks(from agentUrl: String) async throws -> [A2ATask] {
        guard let url = URL(string: agentUrl) else {
            throw A2AClientError.invalidUrl
        }

        let rpcId = UUID().uuidString
        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "method": "tasks/list",
            "params": [:]
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: request)

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = jsonData

        let (responseData, response) = try await URLSession.shared.data(for: httpRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw A2AClientError.requestFailed(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let results = json["result"] as? [[String: Any]] else {
            throw A2AClientError.invalidResponse
        }

        return try results.map { try parseTask($0) }
    }

    /// Cancel a running task
    static func cancelTask(at agentUrl: String, taskId: String) async throws -> A2ATask {
        guard let url = URL(string: agentUrl) else {
            throw A2AClientError.invalidUrl
        }

        let rpcId = UUID().uuidString
        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "method": "tasks/cancel",
            "params": ["taskId": taskId]
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: request)

        var httpRequest = URLRequest(url: url)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpRequest.httpBody = jsonData

        let (responseData, response) = try await URLSession.shared.data(for: httpRequest)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw A2AClientError.requestFailed(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }

        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let result = json["result"] as? [String: Any] else {
            throw A2AClientError.invalidResponse
        }

        return try parseTask(result)
    }

    // MARK: - Parsing

    private static func parseTask(_ dict: [String: Any]) throws -> A2ATask {
        guard let id = dict["id"] as? String else {
            throw A2AClientError.invalidResponse
        }

        var task = A2ATask(id: id, contextId: dict["contextId"] as? String)

        // Parse status
        if let statusDict = dict["status"] as? [String: Any],
           let stateStr = statusDict["state"] as? String,
           let state = A2ATaskState(rawValue: stateStr) {
            task.status = A2ATaskStatus(state: state)
            task.status.timestamp = statusDict["timestamp"] as? String ?? ISO8601DateFormatter().string(from: Date())
        }

        // Parse history
        if let historyArray = dict["history"] as? [[String: Any]] {
            task.history = historyArray.compactMap { msgDict -> A2AMessage? in
                guard let roleStr = msgDict["role"] as? String,
                      let role = A2ARole(rawValue: roleStr) else { return nil }

                var parts: [A2APart] = []
                if let partsArray = msgDict["parts"] as? [[String: Any]] {
                    for partDict in partsArray {
                        if let text = partDict["text"] as? String {
                            parts.append(A2APart(text: text))
                        }
                    }
                }

                return A2AMessage(role: role, parts: parts.isEmpty ? [A2APart(text: "")] : parts)
            }
        }

        // Parse artifacts
        if let artifactsArray = dict["artifacts"] as? [[String: Any]] {
            task.artifacts = artifactsArray.compactMap { artDict -> A2AArtifact? in
                guard let artId = artDict["id"] as? String else { return nil }

                var parts: [A2APart] = []
                if let partsArray = artDict["parts"] as? [[String: Any]] {
                    for partDict in partsArray {
                        if let text = partDict["text"] as? String {
                            parts.append(A2APart(text: text))
                        }
                    }
                }

                return A2AArtifact(id: artId, name: artDict["name"] as? String, text: parts.first?.text ?? "")
            }
        }

        return task
    }
}

// MARK: - Errors

enum A2AClientError: Error, LocalizedError {
    case invalidUrl
    case discoveryFailed
    case requestFailed(statusCode: Int)
    case invalidResponse
    case agentError(message: String)
    case taskNotFound

    var errorDescription: String? {
        switch self {
        case .invalidUrl:
            return "Invalid agent URL"
        case .discoveryFailed:
            return "Failed to discover agent"
        case .requestFailed(let code):
            return "Request failed with status code \(code)"
        case .invalidResponse:
            return "Invalid response from agent"
        case .agentError(let message):
            return "Agent error: \(message)"
        case .taskNotFound:
            return "Task not found"
        }
    }
}
