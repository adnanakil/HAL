import Foundation
import Network
import os.log

private let serverLog = Logger(subsystem: "com.hal.app", category: "A2AServer")

/// A2A Server - Lightweight HTTP server for specialized agents
/// Each specialized agent runs its own A2AServer to receive tasks
@MainActor
class A2AServer: ObservableObject {
    let agentCard: A2AAgentCard
    let port: UInt16

    @Published var isRunning = false
    @Published var activeTasks: [String: A2ATask] = [:]

    private var listener: NWListener?
    private var taskHandler: ((A2AMessage) async throws -> A2AMessage)?

    init(agentCard: A2AAgentCard, port: UInt16) {
        self.agentCard = agentCard
        self.port = port
    }

    /// Set the handler for processing incoming tasks
    func setTaskHandler(_ handler: @escaping (A2AMessage) async throws -> A2AMessage) {
        self.taskHandler = handler
    }

    func start() {
        guard !isRunning else { return }

        serverLog.info("Starting server for \(self.agentCard.name) on port \(self.port)")

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)

            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        serverLog.info("[A2A:\(self?.agentCard.name ?? "")] Server READY on port \(self?.port ?? 0)")
                    case .failed(let error):
                        serverLog.error("[A2A:\(self?.agentCard.name ?? "")] Server FAILED: \(error)")
                        self?.isRunning = false
                    case .cancelled:
                        serverLog.info("[A2A:\(self?.agentCard.name ?? "")] Server cancelled")
                        self?.isRunning = false
                    default:
                        serverLog.info("[A2A:\(self?.agentCard.name ?? "")] Server state: \(String(describing: state))")
                    }
                }
            }

            listener?.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener?.start(queue: .main)
            serverLog.info("NWListener.start() called for \(self.agentCard.name)")
        } catch {
            serverLog.error("[A2A:\(self.agentCard.name)] Failed to start: \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        print("[A2A:\(agentCard.name)] Server stopped")
    }

    // MARK: - Connection Handling

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)

        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, _, _ in
            guard let self = self, let data = data else {
                connection.cancel()
                return
            }

            Task { @MainActor in
                await self.processRequest(data: data, connection: connection)
            }
        }
    }

    private func processRequest(data: Data, connection: NWConnection) async {
        // Parse HTTP request
        guard let request = String(data: data, encoding: .utf8) else {
            sendError(connection: connection, code: .parseError, message: "Invalid request encoding")
            return
        }

        // Extract HTTP body (after blank line)
        let lines = request.components(separatedBy: "\r\n")
        guard let emptyIndex = lines.firstIndex(of: "") else {
            sendError(connection: connection, code: .invalidRequest, message: "Invalid HTTP format")
            return
        }

        let bodyLines = Array(lines.dropFirst(emptyIndex + 1))
        let body = bodyLines.joined(separator: "\r\n")

        // Handle different paths
        let firstLine = lines.first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : ""
        let path = parts.count > 1 ? String(parts[1]) : ""

        // Handle /.well-known/agent.json (Agent Card discovery)
        if path == "/.well-known/agent.json" && method == "GET" {
            await handleGetAgentCard(connection: connection)
            return
        }

        // All other requests are JSON-RPC
        guard method == "POST" else {
            sendError(connection: connection, code: .methodNotFound, message: "Only POST allowed for JSON-RPC")
            return
        }

        // Parse JSON-RPC request
        guard let jsonData = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let rpcMethod = json["method"] as? String,
              let rpcId = json["id"] as? String else {
            sendError(connection: connection, code: .parseError, message: "Invalid JSON-RPC format")
            return
        }

        // Route to appropriate handler
        switch rpcMethod {
        case "message/send":
            await handleSendMessage(json: json, rpcId: rpcId, connection: connection)
        case "tasks/get":
            await handleGetTask(json: json, rpcId: rpcId, connection: connection)
        case "tasks/list":
            await handleListTasks(rpcId: rpcId, connection: connection)
        case "tasks/cancel":
            await handleCancelTask(json: json, rpcId: rpcId, connection: connection)
        case "agent/card":
            await handleGetAgentCard(connection: connection)
        default:
            sendError(connection: connection, code: .methodNotFound, message: "Unknown method: \(rpcMethod)")
        }
    }

    // MARK: - A2A Method Handlers

    private func handleSendMessage(json: [String: Any], rpcId: String, connection: NWConnection) async {
        guard let params = json["params"] as? [String: Any],
              let messageJson = params["message"] as? [String: Any] else {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .invalidParams, message: "Missing message in params")
            return
        }

        // Parse message
        let message = parseMessage(messageJson)

        // Create or get task
        let taskId = (params["taskId"] as? String) ?? UUID().uuidString
        let contextId = params["contextId"] as? String

        var task = activeTasks[taskId] ?? A2ATask(id: taskId, contextId: contextId)
        task.status = A2ATaskStatus(state: .working)
        task.history = (task.history ?? []) + [message]
        activeTasks[taskId] = task

        // Process with handler
        do {
            guard let handler = taskHandler else {
                throw A2AServerError.noHandler
            }

            let response = try await handler(message)

            // Update task with response
            task.status = A2ATaskStatus(state: .completed, message: response)
            task.history?.append(response)

            // Create artifact from response
            if let text = response.parts.first?.text {
                let artifact = A2AArtifact(name: "response", text: text)
                task.artifacts = [artifact]
            }

            activeTasks[taskId] = task

            // Send response
            sendJsonRpcResult(connection: connection, rpcId: rpcId, task: task)

        } catch {
            task.status = A2ATaskStatus(
                state: .failed,
                message: A2AMessage(role: .agent, text: "Error: \(error.localizedDescription)")
            )
            activeTasks[taskId] = task
            sendJsonRpcResult(connection: connection, rpcId: rpcId, task: task)
        }
    }

    private func handleGetTask(json: [String: Any], rpcId: String, connection: NWConnection) async {
        guard let params = json["params"] as? [String: Any],
              let taskId = params["taskId"] as? String else {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .invalidParams, message: "Missing taskId")
            return
        }

        guard let task = activeTasks[taskId] else {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .taskNotFound, message: "Task not found")
            return
        }

        sendJsonRpcResult(connection: connection, rpcId: rpcId, task: task)
    }

    private func handleListTasks(rpcId: String, connection: NWConnection) async {
        let tasks = Array(activeTasks.values)
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "result": tasks.map { taskToDict($0) }
        ]
        sendJson(connection: connection, dict: response)
    }

    private func handleCancelTask(json: [String: Any], rpcId: String, connection: NWConnection) async {
        guard let params = json["params"] as? [String: Any],
              let taskId = params["taskId"] as? String else {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .invalidParams, message: "Missing taskId")
            return
        }

        guard var task = activeTasks[taskId] else {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .taskNotFound, message: "Task not found")
            return
        }

        // Check if cancelable
        if task.status.state == .completed || task.status.state == .failed || task.status.state == .canceled {
            sendJsonRpcError(connection: connection, rpcId: rpcId, code: .taskNotCancelable, message: "Task already in terminal state")
            return
        }

        task.status = A2ATaskStatus(state: .canceled)
        activeTasks[taskId] = task
        sendJsonRpcResult(connection: connection, rpcId: rpcId, task: task)
    }

    private func handleGetAgentCard(connection: NWConnection) async {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let jsonData = try encoder.encode(agentCard)
            let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"

            let response = """
            HTTP/1.1 200 OK\r
            Content-Type: application/json\r
            Content-Length: \(jsonData.count)\r
            Access-Control-Allow-Origin: *\r
            \r
            \(jsonString)
            """

            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        } catch {
            sendError(connection: connection, code: .internalError, message: "Failed to encode agent card")
        }
    }

    // MARK: - Response Helpers

    private func sendJsonRpcResult(connection: NWConnection, rpcId: String, task: A2ATask) {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "result": taskToDict(task)
        ]
        sendJson(connection: connection, dict: response)
    }

    private func sendJsonRpcError(connection: NWConnection, rpcId: String, code: A2AErrorCode, message: String) {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": rpcId,
            "error": [
                "code": code.rawValue,
                "message": message
            ]
        ]
        sendJson(connection: connection, dict: response)
    }

    private func sendError(connection: NWConnection, code: A2AErrorCode, message: String) {
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": NSNull(),
            "error": [
                "code": code.rawValue,
                "message": message
            ]
        ]
        sendJson(connection: connection, dict: response)
    }

    private func sendJson(connection: NWConnection, dict: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            connection.cancel()
            return
        }

        let httpResponse = """
        HTTP/1.1 200 OK\r
        Content-Type: application/json\r
        Content-Length: \(jsonData.count)\r
        Access-Control-Allow-Origin: *\r
        \r
        \(jsonString)
        """

        connection.send(content: httpResponse.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Parsing Helpers

    private func parseMessage(_ json: [String: Any]) -> A2AMessage {
        let roleStr = json["role"] as? String ?? "user"
        let role: A2ARole = roleStr == "agent" ? .agent : .user

        var parts: [A2APart] = []
        if let partsJson = json["parts"] as? [[String: Any]] {
            for partJson in partsJson {
                if let text = partJson["text"] as? String {
                    parts.append(A2APart(text: text))
                }
            }
        }

        if parts.isEmpty {
            // Fallback: try to find text directly
            if let text = json["text"] as? String {
                parts.append(A2APart(text: text))
            } else {
                parts.append(A2APart(text: "[empty message]"))
            }
        }

        return A2AMessage(role: role, parts: parts)
    }

    private func taskToDict(_ task: A2ATask) -> [String: Any] {
        var dict: [String: Any] = [
            "id": task.id,
            "status": [
                "state": task.status.state.rawValue,
                "timestamp": task.status.timestamp
            ]
        ]

        if let contextId = task.contextId {
            dict["contextId"] = contextId
        }

        if let history = task.history {
            dict["history"] = history.map { msg -> [String: Any] in
                return [
                    "role": msg.role.rawValue,
                    "parts": msg.parts.map { part -> [String: Any] in
                        var partDict: [String: Any] = ["type": part.type.rawValue]
                        if let text = part.text { partDict["text"] = text }
                        return partDict
                    }
                ]
            }
        }

        if let artifacts = task.artifacts {
            dict["artifacts"] = artifacts.map { artifact -> [String: Any] in
                var artDict: [String: Any] = ["id": artifact.id]
                if let name = artifact.name { artDict["name"] = name }
                artDict["parts"] = artifact.parts.map { part -> [String: Any] in
                    var partDict: [String: Any] = ["type": part.type.rawValue]
                    if let text = part.text { partDict["text"] = text }
                    return partDict
                }
                return artDict
            }
        }

        return dict
    }
}

// MARK: - Errors

enum A2AServerError: Error {
    case noHandler
    case invalidMessage
}
