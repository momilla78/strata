import Contacts
import EventKit
import Foundation

public struct ExportError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// Contacts and birthdays, read from the copy macOS keeps of the Google account, written
/// as standard vCard and iCalendar files that any address book or calendar can import.
/// No Google credential is involved.
public enum PersonalDataExporter {
    /// Writes every contact to `file` and returns how many there are.
    public static func exportContacts(to file: URL) async throws -> Int {
        let store = CNContactStore()
        let granted = try await store.requestAccess(for: .contacts)
        guard granted else {
            throw ExportError(message: "no access to Contacts: allow BackupTool in System Settings → Privacy & Security → Contacts")
        }
        let keys = [CNContactVCardSerialization.descriptorForRequiredKeys()]
        let request = CNContactFetchRequest(keysToFetch: keys)
        request.sortOrder = .userDefault
        var contacts: [CNContact] = []
        try store.enumerateContacts(with: request) { contact, _ in contacts.append(contact) }
        let data = try CNContactVCardSerialization.data(with: contacts)
        try writeAtomically(data, to: file)
        return contacts.count
    }

    /// Writes the birthday calendars (the one macOS builds from Contacts, and any calendar
    /// whose name says birthdays) to `file`. Other calendars are left out on purpose.
    public static func exportBirthdays(to file: URL, now: Date = Date()) async throws -> Int {
        let store = EKEventStore()
        let granted = try await store.requestFullAccessToEvents()
        guard granted else {
            throw ExportError(message: "no access to Calendars: allow BackupTool in System Settings → Privacy & Security → Calendars")
        }
        let calendars = store.calendars(for: .event).filter { calendar in
            calendar.type == .birthday
                || ["compleann", "birthday"].contains { calendar.title.lowercased().contains($0) }
        }
        guard !calendars.isEmpty else {
            try writeAtomically(Data(ICSWriter.write([]).utf8), to: file)
            return 0
        }
        let end = Calendar.current.date(byAdding: .day, value: 366, to: now) ?? now
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: calendars)
        var seen = Set<String>()
        var events: [ICSWriter.Event] = []
        for event in store.events(matching: predicate) {
            let title = event.title ?? ""
            guard seen.insert(title).inserted else { continue }
            events.append(ICSWriter.Event(uid: event.calendarItemExternalIdentifier ?? UUID().uuidString,
                                          title: title, date: event.startDate, yearly: true))
        }
        try writeAtomically(Data(ICSWriter.write(events).utf8), to: file)
        return events.count
    }
}

/// Just enough iCalendar (RFC 5545) for all-day yearly events.
public enum ICSWriter {
    public struct Event: Equatable, Sendable {
        public let uid: String
        public let title: String
        public let date: Date
        public let yearly: Bool

        public init(uid: String, title: String, date: Date, yearly: Bool) {
            self.uid = uid
            self.title = title
            self.date = date
            self.yearly = yearly
        }
    }

    public static func write(_ events: [Event]) -> String {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyyMMdd"
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//BackupTool//Birthdays//IT", "CALSCALE:GREGORIAN"]
        for event in events {
            lines += ["BEGIN:VEVENT", "UID:\(escape(event.uid))", "SUMMARY:\(escape(event.title))",
                      "DTSTART;VALUE=DATE:\(day.string(from: event.date))"]
            if event.yearly { lines.append("RRULE:FREQ=YEARLY") }
            lines.append("END:VEVENT")
        }
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
