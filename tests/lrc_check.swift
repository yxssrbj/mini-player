// Self-check for the LRC parser (called from tests/main.swift).
func checkLRC() {
    let lines = parseLRC("""
    [ar: Someone]
    [00:01.50] First line
    [00:10.00][01:00.25] Chorus
    [00:05.00]
    no timestamp here
    """)
    assert(lines.map(\.time) == [1.5, 5, 10, 60.25])
    assert(lines.map(\.text) == ["First line", "♪", "Chorus", "Chorus"])
    assert(currentLine(lines, at: 0) == nil)
    assert(currentLine(lines, at: 1.5) == 0)
    assert(currentLine(lines, at: 7) == 1)
    assert(currentLine(lines, at: 999) == 3)
    assert(parseLRC("plain lyrics, no times").isEmpty)
    assert(isRightToLeft("عاود حسابك في العين"))
    assert(isRightToLeft("(اليوم) يسلفلك"))
    assert(!isRightToLeft("I need you all night"))
    assert(!isRightToLeft("♪"))
    print("lrc: all checks passed")
}
