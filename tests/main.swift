// Self-check for SessionLog. Run: ./tests/run.sh
import Foundation

var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(identifier: "UTC")!
func day(_ s: String) -> Date { ISO8601DateFormatter().date(from: s + "T12:00:00Z")! }

var log = SessionLog()
assert(log.count(on: day("2026-12-03"), cal) == 0)
log.add(on: day("2026-12-03"), cal)
log.add(on: day("2026-12-03"), cal)
log.add(on: day("2026-12-02"), cal)
log.add(on: day("2026-12-01"), cal)
log.add(on: day("2026-11-30"), cal)
log.add(on: day("2026-11-28"), cal)          // gap on the 29th
assert(log.count(on: day("2026-12-03"), cal) == 2)
assert(log.total(inMonthOf: day("2026-12-15"), cal) == 4)
assert(log.total(inMonthOf: day("2026-11-01"), cal) == 2)
assert(log.streak(endingAt: day("2026-12-03"), cal) == 4)   // 30 Nov → 3 Dec
assert(log.streak(endingAt: day("2026-12-04"), cal) == 4)   // nothing yet today: streak kept
assert(log.streak(endingAt: day("2026-12-06"), cal) == 0)   // missed days: broken
assert([0, 1, 2, 3, 4, 5, 6, 20].map(SessionLog.level) == [0, 1, 2, 2, 3, 3, 4, 4])

// Save/load round trip, and a corrupt file is set aside rather than overwritten.
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessionlog-check-\(UUID())")
let file = dir.appendingPathComponent("log.json")
try! log.save(to: file)
assert(SessionLog.load(from: file) == log)
try! Data("not json".utf8).write(to: file)
assert(SessionLog.load(from: file) == SessionLog())
let kept = try! FileManager.default.contentsOfDirectory(atPath: dir.path)
assert(kept.contains { $0.contains("corrupt") } && !kept.contains("log.json"))
try? FileManager.default.removeItem(at: dir)

print("sessionlog: all checks passed")
checkLRC()

checkLearning()
checkSitting()
checkSittingReset()
