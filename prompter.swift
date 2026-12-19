import SwiftUI

// Teleprompter: your script scrolls right under the camera, so you read while looking at the lens.
// The whole island is excluded from screen sharing (see sharingType in AppDelegate).

@MainActor
final class Prompter: ObservableObject {
    @Published var script = UserDefaults.standard.string(forKey: "prompterScript")
        ?? "Paste or type your script here.\n\nPress play and it scrolls under the camera at a steady pace. Drag the text up or down to jump around."
    {
        didSet { UserDefaults.standard.set(script, forKey: "prompterScript"); base = 0 } // new text starts from the top
    }
    @Published var editing = false
    @Published var speed: Double = 30          // points per second
    @Published var fontSize: CGFloat = 16
    @Published private(set) var startedAt: Date?
    private var base: CGFloat = 0              // offset when last paused / nudged
    var contentHeight: CGFloat = 0             // measured by the view, so scrolling stops at the end

    var playing: Bool { startedAt != nil }
    var paragraphs: [String] {
        script.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func offset(at now: Date) -> CGFloat {
        let moved = startedAt.map { CGFloat(now.timeIntervalSince($0) * speed) } ?? 0
        return min(max(0, base + moved), contentHeight)
    }

    func toggle() {
        if playing { base = offset(at: Date()); startedAt = nil }
        else {
            if base >= contentHeight { base = 0 } // at the end: start over
            startedAt = Date()
        }
    }

    func restart() { base = 0; if playing { startedAt = Date() } }

    /// Moves the text by hand (drag), keeping play/pause as it was.
    func nudge(by dy: CGFloat) {
        base = min(max(0, offset(at: Date()) + dy), contentHeight)
        if playing { startedAt = Date() }
    }

    func setSpeed(_ s: Double) {
        base = offset(at: Date())
        if playing { startedAt = Date() } // keep the text where it is when the speed changes
        speed = min(120, max(5, s))
    }
}

struct PrompterView: View {
    @ObservedObject var p: Prompter
    var focus: FocusState<Field?>.Binding
    private let height: CGFloat = 150

    var body: some View {
        VStack(spacing: 10) {
            if p.editing { editor } else { reader }
            controls
        }
        .animation(spring, value: p.editing)
    }

    var editor: some View {
        TextEditor(text: $p.script)
            .font(.system(size: 13))
            .scrollContentBackground(.hidden)
            .focused(focus, equals: .script)
            .padding(6)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.06)))
            .onAppear { focus.wrappedValue = .script }
            .transition(.opacity)
    }

    var reader: some View {
        ScriptScroller(p: p, column: 400, height: height).transition(.opacity)
    }

    var controls: some View {
        HStack(spacing: 8) {
            RoundButton(symbol: p.playing ? "pause.fill" : "play.fill", tint: .white) { p.toggle() }
            RoundButton(symbol: "backward.end.fill", tint: .white) { p.restart() }
            Spacer()
            stepper("tortoise.fill", "hare.fill", "\(Int(p.speed))") { p.setSpeed(p.speed + $0 * 5) }
            stepper("textformat.size.smaller", "textformat.size.larger", "\(Int(p.fontSize))") {
                p.fontSize = min(40, max(12, p.fontSize + $0 * 2))
            }
            Spacer()
            RoundButton(symbol: p.editing ? "checkmark" : "pencil", tint: .white) {
                if p.playing { p.toggle() }
                p.editing.toggle()
                if !p.editing { focus.wrappedValue = nil }
            }
        }
    }

    private func stepper(_ less: String, _ more: String, _ value: String, step: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 2) {
            Button { step(-1) } label: { Image(systemName: less).frame(width: 26, height: 26) }.buttonStyle(Squish())
            Text(value).font(.system(size: 11, weight: .semibold).monospacedDigit()).frame(width: 24)
            Button { step(1) } label: { Image(systemName: more).frame(width: 26, height: 26) }.buttonStyle(Squish())
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 4)
        .background(Capsule().fill(.white.opacity(0.1)))
    }
}

/// The scrolling script. Used in the tab (wide, with controls) and in the small reading window under the camera.
struct ScriptScroller: View {
    @ObservedObject var p: Prompter
    let column: CGFloat
    let height: CGFloat
    @State private var dragLast: CGFloat = 0

    var body: some View {
        TimelineView(.animation(paused: !p.playing)) { tl in
            // Blank lines become a small gap instead of a full empty line, so reading flows into the next paragraph.
            VStack(spacing: p.fontSize * 0.45) {
                ForEach(Array(p.paragraphs.enumerated()), id: \.offset) { _, line in
                    Text(line).multilineTextAlignment(.center).lineSpacing(p.fontSize * 0.25)
                }
            }
                .font(.system(size: p.fontSize, weight: .semibold))
                .frame(width: column)   // narrow column keeps your eyes close to the camera
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear.onAppear { p.contentHeight = g.size.height }
                        .onChange(of: g.size.height) { p.contentHeight = g.size.height }
                })
                .padding(.top, 6)
                .offset(y: -p.offset(at: tl.date))
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(height: height, alignment: .top) // the script is taller than the window: pin its top, don't centre it
        .clipped()
        // Fade the bottom so lines ease in; keep the top line (nearest the camera) crisp.
        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.55),
                                     .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        .contentShape(Rectangle())
        .gesture(DragGesture()
            .onChanged { d in p.nudge(by: -(d.translation.height - dragLast)); dragLast = d.translation.height }
            .onEnded { _ in dragLast = 0 })
        .onTapGesture { p.toggle() }
    }
}
