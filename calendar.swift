import AppKit
import EventKit
import SwiftUI

// Today's events and reminders from Apple Calendar / Reminders, plus a month grid to look at other days.

@MainActor
final class Agenda: ObservableObject {
    let store = EKEventStore()
    @Published var access = true
    @Published var day = Calendar.current.startOfDay(for: Date())
    @Published var events: [EKEvent] = []
    @Published var reminders: [EKReminder] = []

    init() {
        Task {
            access = (try? await store.requestFullAccessToEvents()) ?? false
            _ = try? await store.requestFullAccessToReminders()
            reload()
        }
        // Refresh when you add or change something in Calendar/Reminders (or it syncs from your phone).
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    var isToday: Bool { Calendar.current.isDateInToday(day) }

    func select(_ d: Date) {
        day = Calendar.current.startOfDay(for: d)
        reload()
    }

    func reload() {
        let end = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        events = store.events(matching: store.predicateForEvents(withStart: day, end: end, calendars: nil))
            .sorted { ($0.isAllDay ? .distantPast : $0.startDate) < ($1.isAllDay ? .distantPast : $1.startDate) }
        // Today also shows overdue reminders; other days only what's due that day.
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: isToday ? nil : day, ending: end, calendars: nil)
        let shownDay = day
        store.fetchReminders(matching: pred) { found in
            Task { @MainActor in
                guard self.day == shownDay else { return } // you already clicked another day
                self.reminders = (found ?? []).sorted { ($0.dueDateComponents?.date ?? .distantPast) < ($1.dueDateComponents?.date ?? .distantPast) }
            }
        }
    }

    /// Adds an event or reminder on the selected day. `time` nil = all-day event / reminder with no time.
    /// Returns an error message, or nil on success.
    func add(_ title: String, reminder: Bool, time: Date?, in chosen: EKCalendar? = nil) -> String? {
        let cal = Calendar.current
        // Put the picked clock time on the selected day.
        let at = time.map { t in
            cal.date(bySettingHour: cal.component(.hour, from: t), minute: cal.component(.minute, from: t), second: 0, of: day)!
        }
        do {
            if reminder {
                guard let list = chosen ?? store.defaultCalendarForNewReminders() else { return "Allow Reminders access in Privacy Settings" }
                let r = EKReminder(eventStore: store)
                r.title = title
                r.calendar = list
                r.dueDateComponents = cal.dateComponents(at != nil ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day],
                                                         from: at ?? day)
                if let at { r.addAlarm(EKAlarm(absoluteDate: at)) }
                try store.save(r, commit: true)
            } else {
                guard let c = chosen ?? store.defaultCalendarForNewEvents else { return "No calendar to add events to" }
                let e = EKEvent(eventStore: store)
                e.title = title
                e.calendar = c
                e.isAllDay = at == nil
                e.startDate = at ?? day
                e.endDate = at?.addingTimeInterval(3600) ?? day   // one hour by default
                try store.save(e, span: .thisEvent, commit: true)
            }
        } catch {
            return error.localizedDescription
        }
        reload()
        return nil
    }

    /// Calendars (or Reminders lists) you can add to, default first.
    func targets(reminder: Bool) -> [EKCalendar] {
        let def = reminder ? store.defaultCalendarForNewReminders() : store.defaultCalendarForNewEvents
        return store.calendars(for: reminder ? .reminder : .event)
            .filter(\.allowsContentModifications)
            .sorted { ($0 == def ? 0 : 1, $0.title) < ($1 == def ? 0 : 1, $1.title) }
    }

    func complete(_ r: EKReminder) {
        r.isCompleted = true
        try? store.save(r, commit: true)
        reload()
    }
}

let calRed = Color(red: 1, green: 0.27, blue: 0.23)

struct CalendarView: View {
    @ObservedObject var agenda: Agenda
    var focus: FocusState<Field?>.Binding
    @State private var adding = false

    var body: some View {
        if !agenda.access {
            VStack(spacing: 8) {
                Text("Allow Calendar access to see your events here.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else {
            HStack(alignment: .top, spacing: 18) {
                dayList.frame(width: 210)
                MonthGrid(agenda: agenda)
            }
        }
    }

    var dayList: some View {
        VStack(alignment: .leading, spacing: 6) {
            let d = agenda.day
            HStack(spacing: 5) {
                Text(d.formatted(.dateTime.weekday(.abbreviated)).uppercased() + " ").foregroundStyle(calRed)
                    + Text(d.formatted(.dateTime.day())).foregroundStyle(.white)
                Text("W\(Calendar.current.component(.weekOfYear, from: d))").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(calRed.opacity(0.8))
                Spacer()
                RoundButton(symbol: adding ? "xmark" : "plus", tint: .white) { adding.toggle() }
                    .scaleEffect(0.6).frame(width: 22, height: 22)
            }
            .font(.system(size: 13, weight: .bold))

            if adding {
                AddItemForm(agenda: agenda, focus: focus) { adding = false }
                    .frame(height: 170, alignment: .top)
                    .transition(.opacity)
            } else {
                list.transition(.opacity)
            }
        }
        .animation(spring, value: adding)
        .onChange(of: agenda.day) { adding = false }
    }

    var list: some View {
            ScrollView {
                VStack(spacing: 5) {
                    ForEach(agenda.events, id: \.eventIdentifier) { EventRow(event: $0) }
                    ForEach(agenda.reminders, id: \.calendarItemIdentifier) { r in
                        ReminderRow(reminder: r) { agenda.complete(r) }
                    }
                    if agenda.events.isEmpty && agenda.reminders.isEmpty {
                        Text(agenda.isToday ? "Nothing on today." : "Nothing on this day.")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: 170)
    }
}

/// Quick add for the selected day: Event or Reminder, a title, and an optional time.
struct AddItemForm: View {
    @ObservedObject var agenda: Agenda
    var focus: FocusState<Field?>.Binding
    let done: () -> Void
    @State private var reminder = false
    @State private var title = ""
    @State private var timed = true
    @State private var time = Calendar.current.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime)!
    @State private var error = ""
    @State private var calendarID: String?   // nil = the default calendar / list

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                PhasePill(title: "Event", on: !reminder) { reminder = false }
                PhasePill(title: "Reminder", on: reminder) { reminder = true }
                Spacer(minLength: 4)
                calendarMenu
            }
            TextField(reminder ? "Remind me to…" : "Event title", text: $title)
                .textFieldStyle(.plain).font(.system(size: 12))
                .focused(focus, equals: .add)
                .onSubmit(save)
                .padding(.horizontal, 8).frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.08)))
            HStack(spacing: 6) {
                PhasePill(title: timed ? "At" : (reminder ? "No time" : "All day"), on: timed) { timed.toggle() }
                if timed {
                    DatePicker("", selection: $time, displayedComponents: .hourAndMinute)
                        .labelsHidden().datePickerStyle(.field).font(.system(size: 11))
                }
                Spacer(minLength: 0)
            }
            HStack {
                Text(error).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2)
                Spacer(minLength: 4)
                Button(action: save) {
                    Text("Add").font(.system(size: 12, weight: .semibold)).foregroundStyle(calRed)
                        .padding(.horizontal, 14).frame(height: 26)
                        .background(Capsule().fill(calRed.opacity(0.2)))
                }
                .buttonStyle(Squish())
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear { focus.wrappedValue = .add }
    }

    private var calendarMenu: some View {
        let options = agenda.targets(reminder: reminder)
        let current = options.first { $0.calendarIdentifier == calendarID } ?? options.first
        return Menu {
            ForEach(options, id: \.calendarIdentifier) { c in
                Button(c.title) { calendarID = c.calendarIdentifier }
            }
        } label: {
            Text(current?.title ?? "Calendar").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(current.map { Color(nsColor: $0.color) } ?? .white)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .padding(.horizontal, 8).frame(height: 24)
        .background(Capsule().fill((current.map { Color(nsColor: $0.color) } ?? .white).opacity(0.18)))
        .onChange(of: reminder) { calendarID = nil }   // events and reminders have separate lists
    }

    private func save() {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        if let e = agenda.add(t, reminder: reminder, time: timed ? time : nil,
                              in: agenda.targets(reminder: reminder).first { $0.calendarIdentifier == calendarID }) { error = e; return }
        focus.wrappedValue = nil
        done()
    }
}

struct EventRow: View {
    let event: EKEvent
    var body: some View {
        let tint = Color(nsColor: event.calendar.color)
        HStack(spacing: 7) {
            Capsule().fill(tint).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                Text(event.title ?? "Event").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(event.isAllDay ? "All day"
                     : "\(event.startDate.formatted(date: .omitted, time: .shortened)) – \(event.endDate.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: 10, weight: .medium)).opacity(0.75)
            }
            .foregroundStyle(tint)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4).padding(.horizontal, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.14)))
        .onTapGesture { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")) }
    }
}

struct ReminderRow: View {
    let reminder: EKReminder
    let complete: () -> Void
    @State private var done = false
    var body: some View {
        HStack(spacing: 7) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { done = true }
                // Let the tick show for a moment before the row disappears.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: complete)
            } label: {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14)).foregroundStyle(amber)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(Squish())
            Text(reminder.title ?? "").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                .strikethrough(done).opacity(done ? 0.5 : 1)
            Spacer(minLength: 4)
            if let due = reminder.dueDateComponents?.date, reminder.dueDateComponents?.hour != nil {
                Text(due.formatted(date: .omitted, time: .shortened)).font(.system(size: 10, weight: .medium)).opacity(0.6)
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.white.opacity(0.07)))
    }
}

struct MonthGrid: View {
    @ObservedObject var agenda: Agenda
    @State private var month = Date()

    private var cal: Calendar { Calendar.current }

    /// Leading blanks, then every day of the month.
    private var cells: [Date?] {
        let first = cal.date(from: cal.dateComponents([.year, .month], from: month))!
        let count = cal.range(of: .day, in: .month, for: first)!.count
        let blanks = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        return Array(repeating: nil, count: blanks) + (0..<count).map { cal.date(byAdding: .day, value: $0, to: first) }
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Spacer()
                Button { shift(-1) } label: { Image(systemName: "chevron.left") }.buttonStyle(Squish())
                Text(month.formatted(.dateTime.month(.abbreviated)).uppercased()).foregroundStyle(calRed)
                    .frame(width: 34)
                Button { shift(1) } label: { Image(systemName: "chevron.right") }.buttonStyle(Squish())
            }
            .font(.system(size: 12, weight: .bold))

            let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(Array(weekdayLetters.enumerated()), id: \.offset) { _, s in
                    Text(s).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
                }
                ForEach(Array(cells.enumerated()), id: \.offset) { _, d in
                    if let d { dayCell(d) } else { Color.clear.frame(height: 22) }
                }
            }
        }
        .onChange(of: agenda.day) { month = agenda.day }
    }

    private var weekdayLetters: [String] {
        let s = cal.veryShortWeekdaySymbols
        return Array(s[(cal.firstWeekday - 1)...] + s[..<(cal.firstWeekday - 1)])
    }

    private func dayCell(_ d: Date) -> some View {
        let today = cal.isDateInToday(d)
        let selected = cal.isDate(d, inSameDayAs: agenda.day)
        let weekend = cal.isDateInWeekend(d)
        return Button { agenda.select(d) } label: {
            Text("\(cal.component(.day, from: d))")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(weekend && !today ? .white.opacity(0.45) : .white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(today ? calRed : .white.opacity(selected ? 0.2 : 0)))
        }
        .buttonStyle(Squish())
    }

    private func shift(_ months: Int) {
        month = cal.date(byAdding: .month, value: months, to: month)!
    }
}
