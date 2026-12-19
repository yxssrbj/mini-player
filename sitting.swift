import AppKit
import IOKit.pwr_mgt
import UserNotifications

// Sitting tracker: counts the minutes you've been at the Mac and nudges you to move at the limit.
// Walking away (5 minutes with no keyboard or mouse input, and no video keeping the screen awake) counts as the break.
// No permissions needed: macOS tells any app how long it's been since the last input.

/// The counting rules, ticked once a minute. Kept free of timers and system calls so they're easy to test.
struct SitClock: Codable, Equatable {
    var sat = 0              // active minutes in a row
    var notified = 0         // minute of the last nudge; 0 = not nudged yet
    var limit = 45           // minutes before the first nudge
    var repeatEvery = 10     // minutes between repeat nudges
    var away: Double = 300   // seconds without input that count as a break

    /// One minute passed. `idle`: seconds since your last input. `media`: a video is keeping the screen awake
    /// (you're watching, not away). Returns true when it's time to nudge you.
    mutating func tick(idle: Double, media: Bool) -> Bool {
        if idle >= away && !media { reset(); return false }
        sat += 1   // anything short of a real absence counts, including pauses while reading
        if sat >= limit && (notified == 0 || sat - notified >= repeatEvery) {
            notified = sat
            return true
        }
        return false
    }

    mutating func reset() { sat = 0; notified = 0 }
}

@MainActor
final class Sitting: ObservableObject {
    @Published private(set) var clock: SitClock
    private var lastTick: Date
    private let presenter = BannerPresenter()

    var minutes: Int? { clock.sat }
    var limit: Int { clock.limit }
    var overdue: Bool { clock.sat >= clock.limit }
    var fraction: Double { clock.limit > 0 ? min(1, Double(clock.sat) / Double(clock.limit)) : 0 }

    init() {
        let d = UserDefaults.standard
        clock = d.data(forKey: "sitClock").flatMap { try? JSONDecoder().decode(SitClock.self, from: $0) } ?? SitClock()
        lastTick = d.object(forKey: "sitTickAt") as? Date ?? Date()
        // Off for longer than a break (island quit, Mac asleep or shut down): start fresh.
        if Date().timeIntervalSince(lastTick) >= clock.away { clock.reset() }
        lastTick = Date()
        UNUserNotificationCenter.current().delegate = presenter
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        // Timers don't run while the Mac sleeps; a long gap since the last tick was a break.
        if Date().timeIntervalSince(lastTick) >= clock.away { clock.reset() }
        lastTick = Date()
        if clock.tick(idle: Self.idleSeconds(), media: Self.videoPlaying()) { nudge() }
        save()
    }

    /// You stood up and moved without leaving the Mac (it can't tell): count it as a break.
    func reset() {
        clock.reset()
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(clock), forKey: "sitClock")
        UserDefaults.standard.set(lastTick, forKey: "sitTickAt")
    }

    private func nudge() {
        let minutes = clock.sat
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let c = UNMutableNotificationContent()
            c.title = "Time to move"
            c.body = "You've been sitting \(minutes) minutes. Go walk for 5."
            c.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "sitting", content: c, trigger: nil))
        }
    }

    private static func idleSeconds() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// True while something (usually a video) is keeping the display awake.
    private static func videoPlaying() -> Bool {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
              let d = status?.takeRetainedValue() as? [String: Int] else { return false }
        return (d["PreventUserIdleDisplaySleep"] ?? 0) > 0
    }
}

/// Shows the nudge as a banner even though the island counts as the app in use.
private final class BannerPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
