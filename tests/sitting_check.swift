import Foundation

func checkSitting() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sitting-check-\(UUID())")
    let file = dir.appendingPathComponent("state")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let s = Sitting()

    s.refresh(from: file)
    assert(s.minutes == nil)                                     // no agent, no file

    func write(_ text: String, age: TimeInterval = 0) {
        try! Data(text.utf8).write(to: file)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
    }

    write("15 0 45\n")
    s.refresh(from: file)
    assert(s.minutes == 15 && s.limit == 45)
    assert(abs(s.fraction - 1.0 / 3) < 0.001 && !s.overdue)

    write("50 45 45\n")
    s.refresh(from: file)
    assert(s.minutes == 50 && s.overdue && s.fraction == 1)       // bar never overfills

    write("20 0 30\n")
    s.refresh(from: file)
    assert(s.limit == 30)                                        // retuned script, no rebuild

    write("10 0\n")                                              // state written before the limit field existed
    s.refresh(from: file)
    assert(s.minutes == 10 && s.limit == 30)

    write("15 0 45\n", age: 600)                                 // agent unloaded or Mac slept
    s.refresh(from: file)
    assert(s.minutes == nil)

    write("corrupt")
    s.refresh(from: file)
    assert(s.minutes == nil)

    try? FileManager.default.removeItem(at: dir)
    print("sitting: all checks passed")
}

func checkSittingReset() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sitting-reset-\(UUID())")
    let state = dir.appendingPathComponent("state")
    let log = dir.appendingPathComponent("breaks.log")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let s = Sitting()

    s.refresh(from: state)
    s.reset(state: state, log: log)
    assert(!FileManager.default.fileExists(atPath: log.path))      // no agent: nothing to reset, nothing logged

    try! Data("30 0 45\n".utf8).write(to: state)
    s.refresh(from: state)
    s.reset(state: state, log: log)
    assert(s.minutes == 0 && !s.overdue)
    assert(try! String(contentsOf: state, encoding: .utf8) == "0 0 45\n")   // agent resumes from zero
    let first = try! String(contentsOf: log, encoding: .utf8)
    assert(first.hasSuffix("stood after 30m sitting\n") && first.count > 25)

    try! Data("12 0 45\n".utf8).write(to: state)
    s.refresh(from: state)
    s.reset(state: state, log: log)
    let both = try! String(contentsOf: log, encoding: .utf8)
    assert(both.split(separator: "\n").count == 2)                 // appends, never clobbers history

    try? FileManager.default.removeItem(at: dir)
    print("sitting reset: all checks passed")
}
