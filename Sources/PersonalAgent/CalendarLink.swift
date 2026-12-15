import EventKit

struct CalendarLink: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let attendees: [String]

    static func automatic(_ candidates: [CalendarLink]) -> CalendarLink? {
        candidates.count == 1 ? candidates.first : nil
    }

    static func overlaps(start: Date, end: Date, candidates: [CalendarLink]) -> [CalendarLink] {
        candidates.filter { $0.start < end && $0.end > start }.sorted { $0.start < $1.start }
    }
}

enum SystemCalendar {
    static var allowed: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    static func request() async throws -> Bool {
        try await EKEventStore().requestFullAccessToEvents()
    }

    static func matches(start: Date, end: Date) async -> [CalendarLink] {
        guard allowed, end > start else { return [] }
        return await Task.detached(priority: .utility) {
            let store = EKEventStore()
            let query = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            let events = store.events(matching: query).compactMap { event -> CalendarLink? in
                guard !event.isAllDay, event.status != .canceled,
                      let title = event.title, !title.isEmpty else { return nil }
                let attendees = (event.attendees ?? []).compactMap { participant in
                    participant.participantStatus == .declined ? nil : participant.name
                }
                return CalendarLink(id: event.calendarItemIdentifier + "-" + String(event.startDate.timeIntervalSince1970),
                    title: title, start: event.startDate, end: event.endDate, attendees: attendees)
            }
            return CalendarLink.overlaps(start: start, end: end, candidates: events)
        }.value
    }
}
