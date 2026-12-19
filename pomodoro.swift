import AppKit
import SwiftUI

// Focus / Break timer. Drag the ruler to set minutes. When focus ends, the break starts on its own;
// when the break ends, the next focus waits for you to press Start.

@MainActor
final class Pomodoro: ObservableObject {
    enum Phase: String { case focus = "Focus", rest = "Break" }

    @Published var phase = Phase.focus
    @Published var focusMinutes = 25
    @Published var breakMinutes = 5
    @Published var endsAt: Date?                 // non-nil while running
    @Published var remaining: TimeInterval = 25 * 60
    @Published var sound = true
    @Published var changedAt = Date.distantPast  // drives the "peek" when a phase ends
    @Published var log = SessionLog.load()       // completed focus sessions per day, for the heatmap

    var running: Bool { endsAt != nil }
    var started: Bool { running || remaining < length } // paused mid-way counts as started
    var minutes: Int { phase == .focus ? focusMinutes : breakMinutes }
    var length: TimeInterval { TimeInterval(minutes * 60) }

    init() {
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let end = self.endsAt, end <= Date() else { return }
                if self.sound { NSSound(named: "Glass")?.play() }
                self.finishPhase()
            }
        }
    }

    func left(at now: Date) -> TimeInterval { endsAt.map { max(0, $0.timeIntervalSince(now)) } ?? remaining }

    func select(_ p: Phase) {
        guard !running else { return }
        phase = p
        remaining = length
    }

    func setMinutes(_ m: Int) {
        guard !running else { return }
        let m = min(90, max(1, m))
        if phase == .focus { focusMinutes = m } else { breakMinutes = m }
        remaining = length
    }

    func toggle() {
        if let end = endsAt { remaining = max(0, end.timeIntervalSinceNow); endsAt = nil }
        else { endsAt = Date().addingTimeInterval(remaining) }
    }

    func reset() { endsAt = nil; remaining = length }

    private func finishPhase() {
        // Only a focus session that ran to the end counts; resets and breaks don't.
        if phase == .focus {
            log.add(on: Date())
            try? log.save()
        }
        phase = phase == .focus ? .rest : .focus
        remaining = length
        endsAt = phase == .rest ? Date().addingTimeInterval(remaining) : nil
        changedAt = Date()
    }
}

let amber = Color(red: 1, green: 0.62, blue: 0.1)

struct PomodoroView: View {
    @ObservedObject var timer: Pomodoro
    @State private var showStats = false
    @State private var learning = LearningProgress.load()

    var body: some View {
        Group {
            if showStats {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        PhasePill(title: "Sessions", on: true) {}
                        Spacer()
                        RoundButton(symbol: "timer", tint: amber) { showStats = false }
                            .scaleEffect(0.75).frame(width: 28, height: 28)
                    }
                    Heatmap(log: timer.log)
                    if let learning { LearningRow(p: learning) }
                }
                .onAppear { learning = LearningProgress.load() } // pick up the latest logged session
                .transition(.opacity)
            } else {
                controls.transition(.opacity)
            }
        }
        .animation(spring, value: showStats)
    }

    var controls: some View {
        VStack(spacing: 10) {
            HStack {
                PhasePill(title: "Focus", on: timer.phase == .focus) { timer.select(.focus) }
                Spacer()
                PhasePill(title: "Break", on: timer.phase == .rest) { timer.select(.rest) }
            }
            .disabled(timer.running)

            MinuteRuler(value: timer.minutes, locked: timer.running) { timer.setMinutes($0) }

            HStack(spacing: 10) {
                Button { timer.toggle() } label: {
                    Text(timer.running ? "Pause" : timer.started ? "Resume" : "Start Timer")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(amber)
                        .padding(.horizontal, 20).frame(height: 36)
                        .background(Capsule().fill(amber.opacity(0.2)))
                        .contentTransition(.interpolate)
                }
                .buttonStyle(Squish())
                RoundButton(symbol: timer.sound ? "speaker.wave.2.fill" : "speaker.slash.fill", tint: amber) { timer.sound.toggle() }
                RoundButton(symbol: "arrow.counterclockwise", tint: .white) { timer.reset() }
                RoundButton(symbol: "square.grid.3x3.fill", tint: .white) { showStats = true }
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { tl in
                    Text(clock(timer.left(at: tl.date).rounded(.up)))
                        .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(amber)
                        .contentTransition(.numericText(countsDown: true))
                        .animation(.default, value: timer.left(at: tl.date).rounded(.up))
                }
            }
        }
        .animation(spring, value: timer.phase)
        .animation(spring, value: timer.running)
    }
}

/// One line of learning progress under the heatmap; the arrow opens the full tracker.
struct LearningRow: View {
    let p: LearningProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(p.project).font(.system(size: 11, weight: .semibold))
                Capsule().fill(.white.opacity(0.08))
                    .overlay(alignment: .leading) {
                        GeometryReader { g in Capsule().fill(amber).frame(width: g.size.width * p.fraction) }
                    }
                    .frame(width: 120, height: 5)
                Text("\(p.done)/\(p.total) · \(p.hours.formatted(.number.precision(.fractionLength(0...1)))) h")
                    .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                Spacer()
                if let link = p.link {
                    Button { NSWorkspace.shared.open(link) } label: {
                        Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(amber)
                    }
                    .buttonStyle(Squish()).help("Open learning tracker")
                }
            }
            if let next = p.next {
                Text("Next: \(next)").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            if let goal = p.goal {
                Text("Goal: \(goal)").font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(2)
            }
        }
        .padding(.top, 4)
    }
}

struct PhasePill: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? amber : .white.opacity(0.55))
                .padding(.horizontal, 11).frame(height: 24)
                .background(Capsule().fill(on ? amber.opacity(0.2) : .white.opacity(0.1)))
        }
        .buttonStyle(Squish())
    }
}

struct RoundButton: View {
    let symbol: String
    let tint: Color
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 36)
                .background(Circle().fill(.white.opacity(hover ? 0.18 : 0.1)))
        }
        .buttonStyle(Squish())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }
}

/// A tape-measure of minutes: one tick per minute, a label every 5, the selected value under the marker.
/// Drag sideways to change it.
struct MinuteRuler: View {
    let value: Int
    let locked: Bool
    let onChange: (Int) -> Void
    private let spacing: CGFloat = 8
    @State private var dragStart: Int?

    var body: some View {
        GeometryReader { g in
            let mid = g.size.width / 2
            let span = Int(mid / spacing) + 2
            ZStack(alignment: .topLeading) {
                ForEach(max(1, value - span)...(value + span), id: \.self) { m in
                    let x = mid + CGFloat(m - value) * spacing
                    let isFive = m % 5 == 0
                    if isFive {
                        Text("\(m)").font(.system(size: 11, weight: m == value ? .bold : .semibold).monospacedDigit())
                            .foregroundStyle(m == value ? .white : amber.opacity(0.75))
                            .fixedSize()
                            .position(x: x, y: 7)
                    }
                    Capsule()
                        .fill(m == value ? .white : amber.opacity(m < value ? 0.75 : 0.3))
                        .frame(width: m == value ? 2.5 : 2, height: m == value ? 26 : 20)
                        .position(x: x, y: 31)
                }
                Image(systemName: "triangleshape.fill").font(.system(size: 7)).foregroundStyle(amber)
                    .position(x: mid, y: 50)
            }
            // Fade the ends so the tape looks like it runs on past the edges.
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                         .init(color: .black, location: 0.82), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { d in
                    guard !locked else { return }
                    let start = dragStart ?? value
                    dragStart = start
                    onChange(start - Int((d.translation.width / spacing).rounded()))
                }
                .onEnded { _ in dragStart = nil })
            .opacity(locked ? 0.6 : 1)
            .animation(.interactiveSpring(response: 0.2), value: value)
        }
        .frame(height: 56)
    }
}

/// GitHub-style grid of the last 6 months: one column per week, one square per day, shaded by completed sessions.
struct Heatmap: View {
    let log: SessionLog
    var weeks = 26
    @State private var hovered: Date?
    private let cell: CGFloat = 11
    private let gap: CGFloat = 3
    private var cal: Calendar { .current }

    /// First day of the oldest week shown.
    private var start: Date {
        let weekStart = cal.dateInterval(of: .weekOfYear, for: Date())!.start
        return cal.date(byAdding: .weekOfYear, value: -(weeks - 1), to: weekStart)!
    }

    private func date(_ week: Int, _ weekday: Int) -> Date {
        cal.date(byAdding: .day, value: week * 7 + weekday, to: start)!
    }

    /// Label a column when its week starts a new month; the first column only if the next label isn't right beside it.
    private func monthLabel(_ w: Int) -> String? {
        let month = { (i: Int) in self.cal.component(.month, from: self.date(i, 0)) }
        if w == 0 { return (1...3).contains { month($0) != month(0) } ? nil : date(0, 0).formatted(.dateTime.month(.abbreviated)) }
        return month(w) != month(w - 1) ? date(w, 0).formatted(.dateTime.month(.abbreviated)) : nil
    }

    private func shade(_ n: Int) -> Color {
        let level = SessionLog.level(n)
        return level == 0 ? .white.opacity(0.08) : amber.opacity([0, 0.3, 0.5, 0.75, 1][level])
    }

    var body: some View {
        let today = cal.startOfDay(for: Date())
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                ForEach(0..<weeks, id: \.self) { w in
                    if let label = monthLabel(w) {
                        Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                            .fixedSize().offset(x: CGFloat(w) * (cell + gap))
                    }
                }
            }
            .frame(height: 11, alignment: .topLeading)

            HStack(alignment: .top, spacing: gap) {
                ForEach(0..<weeks, id: \.self) { w in
                    VStack(spacing: gap) {
                        ForEach(0..<7, id: \.self) { d in
                            let day = date(w, d)
                            if day > today {
                                Color.clear.frame(width: cell, height: cell)
                            } else {
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(shade(log.count(on: day)))
                                    .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(.white.opacity(day == today ? 0.6 : 0), lineWidth: 1))
                                    .frame(width: cell, height: cell)
                                    .scaleEffect(hovered == day ? 1.3 : 1)
                                    .onHover { h in
                                        withAnimation(.easeOut(duration: 0.12)) { hovered = h ? day : (hovered == day ? nil : hovered) }
                                    }
                            }
                        }
                    }
                }
            }

            HStack(spacing: 4) {
                Group {
                    if let day = hovered {
                        let n = log.count(on: day)
                        Text("\(day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))) · \(n) session\(n == 1 ? "" : "s")")
                    } else {
                        let lastMonth = cal.date(byAdding: .month, value: -1, to: today)!
                        let streak = log.streak(endingAt: today)
                        Text("This month \(log.total(inMonthOf: today)) · Last month \(log.total(inMonthOf: lastMonth))")
                            + Text(streak > 0 ? " · 🔥 \(streak)-day streak" : "")
                    }
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                Spacer()
                Text("Less").font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
                ForEach([0, 1, 2, 4, 6], id: \.self) { n in
                    RoundedRectangle(cornerRadius: 2).fill(shade(n)).frame(width: 9, height: 9)
                }
                Text("More").font(.system(size: 9)).foregroundStyle(.white.opacity(0.4))
            }
            .padding(.top, 2)
        }
    }
}
