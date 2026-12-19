import Foundation

func checkSitting() {
    var c = SitClock(limit: 3, repeatEvery: 2, away: 300)

    assert(!c.tick(idle: 5, media: false) && c.sat == 1)          // at the Mac
    assert(!c.tick(idle: 120, media: false) && c.sat == 2)        // a reading pause still counts
    assert(c.tick(idle: 0, media: false) && c.sat == 3)           // limit reached: nudge
    assert(!c.tick(idle: 0, media: false))                        // no repeat yet
    assert(c.tick(idle: 0, media: false) && c.notified == 5)      // repeats every 2 minutes

    assert(!c.tick(idle: 600, media: true) && c.sat == 6)         // watching a video isn't a break
    assert(!c.tick(idle: 300, media: false) && c.sat == 0 && c.notified == 0)  // walked away: reset

    for _ in 0..<2 { _ = c.tick(idle: 0, media: false) }
    c.reset()                                                     // "I stood up" button
    assert(c.sat == 0 && c.notified == 0)
    assert(!c.tick(idle: 0, media: false) && c.sat == 1)

    let saved = try! JSONDecoder().decode(SitClock.self, from: JSONEncoder().encode(c))
    assert(saved == c)                                            // survives a relaunch
    print("sitting: all checks passed")
}
