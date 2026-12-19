import Foundation

func checkLearning() {
    let p = LearningProgress(project: "Changed", done: 1, total: 8, hours: 1.5, next: "Shop survey",
                             trackerURL: "https://claude.ai/artifact/x")
    assert(p.fraction == 0.125)
    assert(LearningProgress(project: "", done: 3, total: 0, hours: 0, next: nil, trackerURL: "").fraction == 0)
    assert(LearningProgress(project: "", done: 9, total: 8, hours: 0, next: nil, trackerURL: "").fraction == 1)
    assert(p.link?.absoluteString == "https://claude.ai/artifact/x")
    assert(LearningProgress(project: "", done: 0, total: 1, hours: 0, next: nil, trackerURL: "file:///etc/hosts").link == nil)

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("learning-check-\(UUID())")
    let file = dir.appendingPathComponent("learning.json")
    assert(LearningProgress.load(from: file) == nil)                    // missing file
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try! JSONEncoder().encode(p).write(to: file)
    assert(LearningProgress.load(from: file) == p)                      // round trip
    try! Data("{\"project\":\"Changed\"}".utf8).write(to: file)
    assert(LearningProgress.load(from: file) == nil)                    // incomplete file
    try? FileManager.default.removeItem(at: dir)
    print("learning: all checks passed")
}
