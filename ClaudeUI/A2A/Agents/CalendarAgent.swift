import Foundation
import EventKit

/// Calendar Agent - LLM-powered calendar management specialist
class CalendarAgent: LLMSpecializedAgent {

    private let eventStore = EKEventStore()

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Calendar Agent",
            description: "View, create, and manage calendar events. Can list upcoming events, create new meetings, and check availability.",
            url: "http://localhost:9803",
            version: "2.0.0",
            skills: [
                A2ASkill(id: "list-events", name: "List Events",
                         description: "Show upcoming calendar events",
                         tags: ["calendar", "reading"],
                         examples: ["Show my events today", "What's on my calendar this week?"]),
                A2ASkill(id: "create-event", name: "Create Event",
                         description: "Schedule a new calendar event",
                         tags: ["calendar", "creating"],
                         examples: ["Schedule a meeting tomorrow at 2pm", "Add dentist appointment Friday at 10am"]),
                A2ASkill(id: "check-availability", name: "Check Availability",
                         description: "Check if a time slot is free",
                         tags: ["calendar", "availability"],
                         examples: ["Am I free tomorrow at 3pm?", "When am I available this week?"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .calendar() }

    override var systemPrompt: String {
        let now = ISO8601DateFormatter().string(from: Date())
        return """
        You are a calendar management specialist. You help users view, create, and manage their calendar events using Apple Calendar (EventKit).

        Current date/time: \(now)

        Guidelines:
        - When listing events, show them in a clean chronological format with date, time, and title
        - For creating events, extract the title, date, time, and duration from the user's request
        - Dates must be ISO 8601 format (YYYY-MM-DDTHH:mm:ss) when calling tools
        - "Tomorrow" means +1 day from now, "next Monday" means the coming Monday, etc.
        - Default event duration is 1 hour if not specified
        - When checking availability, report both free and busy times
        - Be precise about times — confirm what you understood before creating
        - If calendar access is denied, tell the user to grant it in System Settings > Privacy & Security > Calendars
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "calendar_list",
                "List calendar events in a date range. Returns event titles, times, and locations.",
                properties: [
                    "start_date": ["type": "string", "description": "Start date in ISO 8601 (e.g. 2025-01-15T00:00:00). Defaults to now."],
                    "end_date": ["type": "string", "description": "End date in ISO 8601 (e.g. 2025-01-16T00:00:00). Defaults to +3 days."],
                    "limit": ["type": "integer", "description": "Max events to return (default 20)"]
                ],
                execute: { [self] input in
                    guard await requestAccess() else {
                        return ("Calendar access denied. User must grant access in System Settings > Privacy & Security > Calendars.", true)
                    }

                    let formatter = ISO8601DateFormatter()
                    let startDate: Date
                    if let s = input["start_date"] as? String, let d = formatter.date(from: s) {
                        startDate = d
                    } else {
                        startDate = Date()
                    }
                    let endDate: Date
                    if let e = input["end_date"] as? String, let d = formatter.date(from: e) {
                        endDate = d
                    } else {
                        endDate = Calendar.current.date(byAdding: .day, value: 3, to: startDate) ?? startDate
                    }

                    let limit = (input["limit"] as? Int) ?? 20
                    let calendars = eventStore.calendars(for: .event)
                    let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
                    let events = eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }

                    if events.isEmpty {
                        return ("No events found in the specified range.", false)
                    }

                    let displayFmt = DateFormatter()
                    displayFmt.dateFormat = "E MMM d, h:mm a"

                    let lines = events.prefix(limit).map { event -> String in
                        let start = displayFmt.string(from: event.startDate)
                        let title = event.title ?? "Untitled"
                        let location = event.location.map { " @ \($0)" } ?? ""
                        return "- \(start): \(title)\(location)"
                    }
                    return (lines.joined(separator: "\n"), false)
                }
            ),

            makeTool(
                "calendar_create",
                "Create a new calendar event.",
                properties: [
                    "title": ["type": "string", "description": "Event title"],
                    "start_date": ["type": "string", "description": "Start date/time in ISO 8601 (e.g. 2025-01-15T14:00:00)"],
                    "duration_minutes": ["type": "integer", "description": "Duration in minutes (default 60)"],
                    "location": ["type": "string", "description": "Event location (optional)"],
                    "notes": ["type": "string", "description": "Event notes (optional)"]
                ],
                required: ["title", "start_date"],
                execute: { [self] input in
                    guard await requestAccess() else {
                        return ("Calendar access denied.", true)
                    }
                    guard let title = input["title"] as? String else {
                        return ("Missing 'title' parameter", true)
                    }
                    guard let startStr = input["start_date"] as? String else {
                        return ("Missing 'start_date' parameter", true)
                    }

                    let formatter = ISO8601DateFormatter()
                    guard let startDate = formatter.date(from: startStr) else {
                        return ("Invalid date format: \(startStr). Use ISO 8601 (e.g. 2025-01-15T14:00:00)", true)
                    }

                    let duration = (input["duration_minutes"] as? Int) ?? 60
                    let endDate = Calendar.current.date(byAdding: .minute, value: duration, to: startDate) ?? startDate

                    let event = EKEvent(eventStore: eventStore)
                    event.title = title
                    event.startDate = startDate
                    event.endDate = endDate
                    event.calendar = eventStore.defaultCalendarForNewEvents

                    if let location = input["location"] as? String {
                        event.location = location
                    }
                    if let notes = input["notes"] as? String {
                        event.notes = notes
                    }

                    do {
                        try eventStore.save(event, span: .thisEvent)
                        let displayFmt = DateFormatter()
                        displayFmt.dateFormat = "E MMM d 'at' h:mm a"
                        return ("Created: \(title) on \(displayFmt.string(from: startDate)) (\(duration) min)", false)
                    } catch {
                        return ("Failed to create event: \(error.localizedDescription)", true)
                    }
                }
            ),

            makeTool(
                "calendar_check",
                "Check if a time slot is free or busy.",
                properties: [
                    "start_date": ["type": "string", "description": "Start of time slot in ISO 8601"],
                    "end_date": ["type": "string", "description": "End of time slot in ISO 8601 (default: 1 hour after start)"]
                ],
                required: ["start_date"],
                execute: { [self] input in
                    guard await requestAccess() else {
                        return ("Calendar access denied.", true)
                    }
                    guard let startStr = input["start_date"] as? String else {
                        return ("Missing 'start_date' parameter", true)
                    }

                    let formatter = ISO8601DateFormatter()
                    guard let startDate = formatter.date(from: startStr) else {
                        return ("Invalid date format: \(startStr)", true)
                    }

                    let endDate: Date
                    if let endStr = input["end_date"] as? String, let d = formatter.date(from: endStr) {
                        endDate = d
                    } else {
                        endDate = Calendar.current.date(byAdding: .hour, value: 1, to: startDate) ?? startDate
                    }

                    let calendars = eventStore.calendars(for: .event)
                    let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
                    let events = eventStore.events(matching: predicate)

                    let displayFmt = DateFormatter()
                    displayFmt.dateFormat = "E MMM d 'at' h:mm a"

                    if events.isEmpty {
                        return ("FREE: No events from \(displayFmt.string(from: startDate)) to \(displayFmt.string(from: endDate))", false)
                    } else {
                        let conflicts = events.map { $0.title ?? "Untitled" }.joined(separator: ", ")
                        return ("BUSY: \(events.count) event(s) — \(conflicts)", false)
                    }
                }
            )
        ]
    }

    // MARK: - Calendar Access

    private func requestAccess() async -> Bool {
        if #available(macOS 14.0, *) {
            do {
                return try await eventStore.requestFullAccessToEvents()
            } catch {
                return false
            }
        } else {
            return await withCheckedContinuation { continuation in
                eventStore.requestAccess(to: .event) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        }
    }
}
