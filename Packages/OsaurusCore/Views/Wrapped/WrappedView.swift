//
//  WrappedView.swift
//  osaurus
//
//  The year-in-review slides: a festive, Stories-style sequence built
//  from `WrappedStats`. Click the right half (or press →) to advance, the
//  left half (or ←) to go back, Esc to close. Slides whose data is too
//  thin are left out. Everything is computed on this Mac.
//

import AppKit
import SwiftUI

// MARK: - Window

@MainActor public enum WrappedWindow {
    private static var window: NSWindow?

    /// The season runs from December 1 through January 2, in the user's time
    /// zone. It gates everything seasonal: the Help menu item, the greeting
    /// chip and the chat snow. Debug builds are always in season so it
    /// can be tested any time.
    public nonisolated static var isInSeason: Bool {
        #if DEBUG
            return true
        #else
            let today = Calendar.current.dateComponents([.month, .day], from: Date())
            return today.month == 12 || (today.month == 1 && (today.day ?? 99) <= 2)
        #endif
    }

    /// UserDefaults key holding the review year the user closed Wrapped for
    /// with the X on the greeting chip. Persists across launches but covers
    /// that year only: the chip and chat snow return for the next Wrapped.
    /// The Help menu item still opens Wrapped.
    public nonisolated static let dismissedYearKey = "wrapped.dismissedYear"

    /// True when the user closed this year's Wrapped.
    public nonisolated static func isDismissed(year: Int) -> Bool { year == reviewYear }

    /// The year being reviewed: this year in December, last year on January 1 and 2.
    public nonisolated static var reviewYear: Int {
        let now = Date()
        let year = Calendar.current.component(.year, from: now)
        return Calendar.current.component(.month, from: now) == 1 ? year - 1 : year
    }

    public static func show() {
        // Already on screen: just bring it forward, keeping the story where it is.
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let target = window ?? makeWindow()
        window = target
        // Every opening is a fresh story: a new view starts on the intro with
        // no lines played. Reusing the old view kept its slide and its
        // played lines, so the intro's line never showed again.
        // Small screens get the whole story scaled down to fit, so the
        // bottom controls never sit under the Dock or off screen.
        let screen = activeScreen()
        let scale = fitScale(on: screen, for: target)
        let hosting = NSHostingView(
            rootView: WrappedScaledRoot(scale: scale) {
                WrappedView(year: reviewYear, onClose: { [weak target] in target?.close() })
            }
        )
        // The window keeps its fixed size; SwiftUI must not resize it after
        // it has been placed, or the placement drifts.
        hosting.sizingOptions = []
        target.contentView = hosting
        center(target, on: screen, scale: scale)
        target.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The screen the user is working on: the key window's, else the one
    /// under the pointer.
    private static func activeScreen() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSApp.keyWindow?.screen
            ?? NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) }
            ?? NSScreen.main
    }

    /// How much to shrink the content so the whole window, title bar
    /// included, fits the screen's visible area. Never grows past 1.
    private static func fitScale(on screen: NSScreen?, for window: NSWindow) -> CGFloat {
        guard let visible = screen?.visibleFrame else { return 1 }
        let design = WrappedView.size
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: design)).size
        let margin: CGFloat = 16
        let fitWidth = (visible.width - (frame.width - design.width) - margin) / design.width
        let fitHeight = (visible.height - (frame.height - design.height) - margin) / design.height
        return max(0.5, min(1, fitWidth, fitHeight))
    }

    /// Exact center of the visible area. `NSWindow.center()` puts windows
    /// above center by design, so the frame is set directly.
    private static func center(_ window: NSWindow, on screen: NSScreen?, scale: CGFloat) {
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let content = CGSize(width: WrappedView.size.width * scale, height: WrappedView.size.height * scale)
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private static func makeWindow() -> NSWindow {
        let new = NSWindow(
            contentRect: NSRect(origin: .zero, size: WrappedView.size),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        new.title = L("Osaurus Wrapped")
        new.titleVisibility = .hidden
        new.titlebarAppearsTransparent = true
        new.isMovableByWindowBackground = true
        new.isReleasedWhenClosed = false
        // No saved or restored frame: placement is always computed.
        new.isRestorable = false
        return new
    }
}

/// Draws Wrapped at its design size, scaled down as a whole when the
/// screen is too small for it.
struct WrappedScaledRoot<Content: View>: View {
    let scale: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .scaleEffect(scale, anchor: .topLeading)
            .frame(
                width: WrappedView.size.width * scale,
                height: WrappedView.size.height * scale,
                alignment: .topLeading
            )
    }
}

// MARK: - Slides

enum WrappedSlide: Hashable {
    case intro
    case messages
    case model
    /// The top three models on a podium (two or more models used).
    case leaderboard
    case rhythm
    case streak
    case tools
    case agents
    case summary

    /// Most steps a story has, so Wrapped stays quick.
    static let maxSlides = 5

    /// The slides worth showing for these stats, in story order, capped at
    /// `maxSlides`: the intro, messages and summary always, plus the
    /// highest-ranked of the rest. With two or more models the podium stands
    /// in for the single top model.
    static func slides(for stats: WrappedStats) -> [WrappedSlide] {
        var extras: [WrappedSlide] = []
        if stats.topModels.count >= 2 {
            extras.append(.leaderboard)
        } else if !stats.topModels.isEmpty {
            extras.append(.model)
        }
        if stats.tasksRun + stats.workflowRuns + stats.filesChanged > 0 { extras.append(.agents) }
        if stats.toolCalls > 0 { extras.append(.tools) }
        if stats.longestStreakDays >= 2 { extras.append(.streak) }
        if stats.busiestHour != nil { extras.append(.rhythm) }
        let fixed: [WrappedSlide] = [.intro, .messages, .summary]
        let chosen = Set(fixed + extras.prefix(maxSlides - fixed.count))
        return allSlides.filter(chosen.contains)
    }

    /// Every slide, in story order.
    static let allSlides: [WrappedSlide] = [
        .intro, .messages, .model, .leaderboard, .rhythm, .streak, .tools, .agents, .summary,
    ]
}

/// Fixed Wrapped colors: the backdrop shown while an image decodes, and the
/// white used for all text. Wrapped has its own look, so it doesn't follow
/// the app theme.
enum WrappedPalette {
    static let night = Color(red: 0.07, green: 0.06, blue: 0.20)
    static let snow = Color.white
}

// MARK: - Root

struct WrappedView: View {
    static let size = CGSize(width: 900, height: 720)
    /// Width of the tap strips along the left and right edges.
    static let edgeWidth: CGFloat = 76
    /// Width of the text column on content slides; the stage is to its right.
    static let columnWidth: CGFloat = 430

    let year: Int
    let onClose: () -> Void

    @State private var stats: WrappedStats?
    @State private var index = 0
    /// Which way the last step went: 1 forward, -1 back. Steers the slide.
    @State private var direction: CGFloat = 1
    @State private var travel: Task<Void, Never>?
    /// Slides whose line has already played; they open on their stats.
    @State private var quipsPlayed: Set<WrappedSlide> = []
    @StateObject private var dino = DinoDirector(costume: WrappedDino.loading.costume)
    @Namespace private var stage
    /// Costume change "poof": the dino shrinks away and springs back.
    @State private var poofed = false
    /// The look picked on the summary slide; nil keeps the slide's own.
    @State private var summaryCostume: DinoCostume?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            if let stats {
                if stats.isEligible {
                    slides(stats)
                } else {
                    WrappedMessageSlide(
                        title: L("Not enough history yet"),
                        detail: L("Keep chatting and check back next December.")
                    )
                }
            } else {
                WrappedMessageSlide(title: L("Gathering your year…"), detail: nil, showsProgress: true)
            }

            anchorLayer
            dinoLayer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(WrappedPalette.night)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.rightArrow) { forward(); return .handled }
        .onKeyPress(.leftArrow) { advance(-1); return .handled }
        .onKeyPress(.space) { forward(); return .handled }
        .onKeyPress(.escape) { onClose(); return .handled }
        .onChange(of: scene) { old, new in walk(from: old.anchor, to: new.anchor) }
        .task {
            focused = true
            dino.strike(WrappedDino.loading)
            let computed = await WrappedStatsService.compute(year: year)
            withAnimation(Self.travelAnimation) { stats = computed }
        }
        .onDisappear { travel?.cancel() }
    }

    // MARK: Dino

    static let travelAnimation = Animation.spring(response: 0.9, dampingFraction: 0.82)

    /// One timing for every step change (slide, line, stats, background) so
    /// they move together.
    static let stepAnimation = Animation.smooth(duration: 0.45)

    /// The one step transition: a short slide in the travel direction with a
    /// crossfade, the same for lines and stats, forward and back.
    private var stepTransition: AnyTransition {
        .asymmetric(
            insertion: .offset(x: 36 * direction).combined(with: .opacity),
            removal: .offset(x: -36 * direction).combined(with: .opacity)
        )
    }

    private var currentSlide: WrappedSlide? {
        guard let stats, stats.isEligible else { return nil }
        let all = WrappedSlide.slides(for: stats)
        return all[min(index, all.count - 1)]
    }

    private var pose: WrappedDino.Pose {
        guard let stats else { return WrappedDino.loading }
        guard let slide = currentSlide else { return WrappedDino.notEligible }
        var pose = WrappedDino.pose(for: slide, stats: stats)
        if slide == .summary, let summaryCostume { pose.costume = summaryCostume }
        return pose
    }

    /// The line still to play on this slide before its stats.
    private var quipLine: String? {
        guard let stats, let slide = currentSlide, !quipsPlayed.contains(slide)
        else { return nil }
        return WrappedQuips.line(for: slide, stats: stats)
    }

    private var anchor: WrappedDino.Anchor {
        guard let stats else { return WrappedDino.Anchor.message }
        guard let slide = currentSlide else { return WrappedDino.Anchor.message }
        // Center stage under the line while it's being told.
        if quipLine != nil { return WrappedDino.Anchor.quip }
        return WrappedDino.anchor(for: slide, podiumCount: min(3, stats.topModels.count))
    }

    /// Everything that moves or re-dresses the dino.
    private struct DinoScene: Equatable {
        var anchor: WrappedDino.Anchor
        var pose: WrappedDino.Pose
        var quip: String?
    }

    private var scene: DinoScene { DinoScene(anchor: anchor, pose: pose, quip: quipLine) }

    /// On arrival: tell the slide's line (dressed for the slide, mouthing the
    /// words), or strike the slide's pose.
    private func land() {
        guard !reduceMotion, pose.costume != dino.costume else {
            // A poof cut short (quick clicks) can leave the dino hidden.
            if poofed {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.65)) { poofed = false }
            }
            dress()
            return
        }
        // Poof out, swap the outfit while it's gone, then pop back in.
        withAnimation(.easeIn(duration: Self.poofOut)) { poofed = true }
        travel = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(Self.poofOut * 1000)))
            guard !Task.isCancelled else { return }
            travel = nil
            dress()
            withAnimation(.spring(response: 0.22, dampingFraction: 0.65)) { poofed = false }
        }
    }

    private static let poofOut = 0.08

    private func dress() {
        if let line = quipLine {
            dino.wear(pose.costume)
            dino.face(left: false)
            dino.speak(line)
        } else {
            dino.strike(pose)
        }
    }

    /// The line has been read (or skipped): reveal the stats.
    private func finishQuip() {
        guard let slide = currentSlide else { return }
        direction = 1
        withAnimation(Self.stepAnimation) { _ = quipsPlayed.insert(slide) }
    }

    /// The spot the dino should stand on. It's the matched-geometry source;
    /// the dino follows it, so a slide change carries the same dino across
    /// the stage instead of swapping it.
    private var anchorLayer: some View {
        let anchor = anchor
        return Color.clear
            .frame(width: anchor.size, height: anchor.size)
            .matchedGeometryEffect(id: "dino", in: stage, properties: .position, isSource: true)
            .position(x: Self.size.width * anchor.x, y: Self.size.height * anchor.y)
            .allowsHitTesting(false)
    }

    private var dinoLayer: some View {
        DinoView(director: dino, size: anchor.size)
            .scaleEffect(poofed ? 0.2 : 1, anchor: .bottom)
            .opacity(poofed ? 0 : 1)
            .matchedGeometryEffect(id: "dino", in: stage, properties: .position, isSource: false)
            .allowsHitTesting(false)
    }

    /// Story beat between slides: the dino turns toward its next spot, runs
    /// (or hops, for a mostly vertical move) while the stage carries it,
    /// then strikes the new slide's pose on arrival.
    private func walk(from old: WrappedDino.Anchor, to new: WrappedDino.Anchor) {
        travel?.cancel()
        let dx = (new.x - old.x) * Self.size.width
        let dy = (new.y - old.y) * Self.size.height
        guard abs(dx) > 30 || abs(dy) > 30 else {
            travel = nil
            land()
            return
        }
        dino.face(left: dx < 0)
        dino.play(abs(dx) >= abs(dy) ? .running : .jumpSlow)
        travel = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            guard !Task.isCancelled else { return }
            travel = nil
            land()
        }
    }

    // MARK: Slides

    private func slides(_ stats: WrappedStats) -> some View {
        let all = WrappedSlide.slides(for: stats)
        let position = min(index, all.count - 1)
        let current = all[position]
        return ZStack(alignment: .top) {
            WrappedBackground(slide: current)

            if let line = quipLine {
                // The slide's line first, typed out at center stage.
                WrappedTypewriterText(text: line, onFinished: finishQuip)
                    .frame(maxWidth: 600)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, 170)
                    .id("quip-\(current)")
                    .transition(stepTransition)
            } else {
                WrappedSlideView(
                    slide: current,
                    stats: stats,
                    year: year,
                    summaryCostume: Binding(
                        get: { summaryCostume ?? WrappedDino.pose(for: .summary, stats: stats).costume },
                        set: { summaryCostume = $0 }
                    )
                )
                    .id(current)
                    .transition(stepTransition)
            }

            // The middle of a slide also advances (or, during its opening line,
            // skips to the stats), except on the summary, whose buttons need
            // the clicks.
            if current != .summary {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { quipLine != nil ? finishQuip() : advance(1) }
            }

            // Edge strips always navigate, on every slide.
            HStack(spacing: 0) {
                WrappedEdgeZone(edge: .leading, isEnabled: position > 0) { advance(-1) }
                Spacer(minLength: 0)
                // On the last step the arrow becomes a green checkmark that closes Wrapped.
                let isLast = position == all.count - 1
                // While the summary's line types, a tap only finishes it, so the
                // checkmark waits for the line.
                WrappedEdgeZone(edge: .trailing, isEnabled: true, isFinish: isLast && quipLine == nil) {
                    forward()
                }
            }

            WrappedProgressBar(count: all.count, index: position) { jump(to: $0) }
                .padding(.top, 30)
                .padding(.horizontal, 20)
        }
    }

    /// Goes straight to a step picked on the progress bar.
    private func jump(to step: Int) {
        guard let stats, stats.isEligible else { return }
        let count = WrappedSlide.slides(for: stats).count
        guard (0..<count).contains(step), step != index else { return }
        direction = step > index ? 1 : -1
        withAnimation(Self.stepAnimation) { index = step }
    }

    /// One step forward: finish the opening line, else the next slide, or
    /// close from the last one.
    private func forward() {
        if quipLine != nil {
            finishQuip()
            return
        }
        if let stats, stats.isEligible, index >= WrappedSlide.slides(for: stats).count - 1 {
            onClose()
        } else {
            advance(1)
        }
    }

    private func advance(_ step: Int) {
        guard let stats, stats.isEligible else { return }
        let count = WrappedSlide.slides(for: stats).count
        let next = max(0, min(count - 1, index + step))
        guard next != index else { return }
        direction = next > index ? 1 : -1
        withAnimation(Self.stepAnimation) { index = next }
    }
}

/// A full-height tap strip along one edge. Shows a chevron on hover so the
/// target is discoverable.
private struct WrappedEdgeZone: View {
    let edge: HorizontalEdge
    let isEnabled: Bool
    /// Last step: a green checkmark that closes Wrapped instead of an arrow.
    var isFinish = false
    let action: () -> Void

    @State private var hovering = false

    private var symbol: String {
        if isFinish { return "checkmark" }
        return edge == .leading ? "chevron.left" : "chevron.right"
    }

    var body: some View {
        // The whole gutter is the tap target; the round blurred arrow sits
        // in the bottom corner and is always shown.
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(isFinish ? BrandPalette.ShareCard.ink : WrappedPalette.snow)
            .frame(width: 44, height: 44)
            .background(Circle().fill(BrandPalette.dinoGreen).opacity(isFinish ? 1 : 0))
            .modifier(WrappedBlurBackground(shape: Circle()))
            .scaleEffect(hovering && isEnabled ? 1.08 : 1)
            .opacity(isEnabled ? 1 : 0.35)
            .frame(width: WrappedView.edgeWidth)
            .padding(.bottom, 28)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture { if isEnabled { action() } }
            .animation(.easeOut(duration: 0.15), value: hovering)
            .animation(.easeOut(duration: 0.2), value: isEnabled)
            .animation(.easeOut(duration: 0.2), value: isFinish)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(verbatim: isFinish ? L("Done") : edge == .leading ? L("Previous") : L("Next")))
    }
}

// MARK: - Chrome

private struct WrappedProgressBar: View {
    let count: Int
    let index: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { i in
                WrappedProgressStep(isReached: i <= index) { onSelect(i) }
                    .accessibilityLabel(Text(verbatim: String(format: L("Step %lld of %lld"), i + 1, count)))
            }
        }
    }
}

/// One step of the progress bar. The thin line sits in a taller hit area so
/// it is easy to click, and it thickens on hover.
private struct WrappedProgressStep: View {
    let isReached: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Capsule()
            .fill(WrappedPalette.snow.opacity(isReached ? 0.95 : hovering ? 0.55 : 0.3))
            .frame(height: hovering ? 5 : 3)
            .frame(maxWidth: .infinity, minHeight: 16)
            .contentShape(Rectangle())
            .pointerStyle(.link)
            .onHover { hovering = $0 }
            .onTapGesture(perform: action)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
    }
}

/// Gradient with slowly falling snow.
struct WrappedBackground: View {
    /// The step being shown; nil on the loading and too-little-history screens.
    let slide: WrappedSlide?

    @ObservedObject private var backdrop = WrappedBackdropStore.shared

    var body: some View {
        ZStack {
            base
                .id(slide)
                .transition(.opacity)
            TimelineView(.animation) { timeline in
                Canvas { context, size in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    for i in 0..<36 {
                        let seed = Double(i) * 12.9898
                        let speed = 18 + (sin(seed) + 1) * 14
                        let x = (sin(seed * 3.1) + 1) / 2 * size.width + sin(t * 0.6 + seed) * 12
                        let y = (t * speed + seed * 40).truncatingRemainder(dividingBy: size.height + 20) - 10
                        let r = 1.5 + (cos(seed) + 1) * 1.5
                        context.fill(
                            Path(ellipseIn: CGRect(x: x, y: y, width: r, height: r)),
                            with: .color(.white.opacity(0.35))
                        )
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .animation(WrappedView.stepAnimation, value: slide)
        .onAppear { backdrop.preloadImages() }
    }

    private var base: some View {
        let name = slide?.backgroundImage ?? WrappedMessageBackdrop.backgroundImage
        return ZStack {
            WrappedPalette.night
            // Drawn as an overlay of a flexible clear view, so the image's own
            // size never feeds into layout. A bare scaledToFill image is as wide
            // as its aspect ratio wants and pushes the whole slide past the window.
            Color.clear
                .overlay {
                    if let image = backdrop.images[name] {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()
            // Keeps white text readable on light images.
            LinearGradient(
                colors: [.black.opacity(0.45), .black.opacity(0.15)],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .clipped()
    }
}

/// A plain centered message, for loading and for too little history.
private struct WrappedMessageSlide: View {
    let title: String
    let detail: String?
    /// Loading screens let the dino's search move show progress.
    var showsProgress = false

    var body: some View {
        ZStack {
            WrappedBackground(slide: nil)
            VStack(spacing: 16) {
                Text(verbatim: title)
                    .font(.system(size: 28, weight: .heavy, design: .rounded))
                    .multilineTextAlignment(.center)
                if let detail {
                    Text(verbatim: detail)
                        .font(.system(size: 16, weight: .medium, design: .rounded))
                        .multilineTextAlignment(.center)
                        .opacity(0.8)
                }
            }
            .foregroundStyle(WrappedPalette.snow)
            .padding(.horizontal, 40)
            .padding(.top, 260)
        }
    }
}

// MARK: - Slide content

private struct WrappedSlideView: View {
    let slide: WrappedSlide
    let stats: WrappedStats
    let year: Int
    /// The dino's look on the summary slide.
    @Binding var summaryCostume: DinoCostume

    var body: some View {
        Group {
            if slide == .summary {
                // Summary lays out its own two columns.
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 40)
            } else if slide == .leaderboard {
                // Centered: heading on top, podium on the floor.
                content
                    .padding(.top, 80)
                    .padding(.bottom, WrappedPodium.floorInset)
            } else {
                // Text on the left; the right side is the dino's stage.
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 70)
                    content
                    Spacer(minLength: 32)
                }
                .frame(width: WrappedView.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.leading, WrappedView.edgeWidth + 28)
            }
        }
        .foregroundStyle(WrappedPalette.snow)
    }

    @ViewBuilder private var content: some View {
        switch slide {
        case .intro:
            VStack(alignment: .leading, spacing: 18) {
                Kicker(L("Your year in Osaurus"))
                Text(verbatim: String(year))
                    .font(.system(size: 120, weight: .black, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                BodyText(L("Let's look back at everything you asked, built and automated."))
                Spacer().frame(height: 24)
                Footnote(L("Computed on your Mac. Nothing was sent anywhere."))
                Footnote(L("Click or press the right arrow to continue."))
            }

        case .messages:
            VStack(alignment: .leading, spacing: 28) {
                BigStat(value: stats.messagesSent, label: L("Messages sent"))
                BigStat(value: stats.activeChats, label: L("Chats"), size: 56)
                if stats.totalWorkSeconds >= 60 {
                    VStack(alignment: .leading, spacing: 6) {
                        Kicker(L("Your AI worked for"))
                        Text(verbatim: WrappedFormat.duration(stats.totalWorkSeconds))
                            .font(.system(size: 40, weight: .heavy, design: .rounded))
                    }
                }
                if stats.outputTokens > 0 {
                    BigStat(value: stats.outputTokens, label: L("Tokens generated"), size: 40)
                }
            }

        case .model:
            VStack(alignment: .leading, spacing: 24) {
                Kicker(L("Your top model"))
                if let top = stats.topModels.first {
                    Text(verbatim: WrappedFormat.modelName(top.name))
                        .font(.system(size: 44, weight: .black, design: .rounded))
                        .minimumScaleFactor(0.5)
                        .lineLimit(2)
                    BigStat(value: top.count, label: L("Replies"), size: 40)
                }
                if stats.localReplies > 0 {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: WrappedFormat.percent(stats.localShare))
                            .font(.system(size: 72, weight: .black, design: .rounded))
                        BodyText(L("of your replies stayed on your Mac"))
                    }
                }
                if stats.topModels.count > 1 {
                    RankedList(items: Array(stats.topModels.dropFirst().prefix(3)), name: WrappedFormat.modelName)
                }
            }

        case .rhythm:
            VStack(alignment: .leading, spacing: 24) {
                Kicker(L("You are a"))
                Text(verbatim: WrappedFormat.persona(hour: stats.busiestHour ?? 12))
                    .font(.system(size: 56, weight: .black, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(2)
                if let hour = stats.busiestHour {
                    VStack(alignment: .leading, spacing: 6) {
                        BodyText(L("You were most active around"))
                        Text(verbatim: WrappedFormat.hour(hour))
                            .font(.system(size: 40, weight: .heavy, design: .rounded))
                    }
                }
                HourChart(counts: stats.messagesByHour)
                if let day = stats.busiestDay {
                    VStack(alignment: .leading, spacing: 6) {
                        Kicker(L("Busiest day"))
                        Text(verbatim: day.formatted(.dateTime.month(.wide).day()))
                            .font(.system(size: 32, weight: .heavy, design: .rounded))
                        BigStat(value: stats.busiestDayMessages, label: L("Messages"), size: 32)
                    }
                }
            }

        case .streak:
            VStack(alignment: .leading, spacing: 28) {
                Kicker(L("Longest streak"))
                Text(verbatim: WrappedFormat.number(stats.longestStreakDays))
                    .font(.system(size: 140, weight: .black, design: .rounded))
                BodyText(L("days in a row"))
                BigStat(value: stats.activeDays, label: L("Active days"), size: 56)
            }

        case .tools:
            VStack(alignment: .leading, spacing: 24) {
                Kicker(L("Your AI at work"))
                BigStat(value: stats.toolCalls, label: L("Tool calls"))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: stats.toolCallsPerMessage.formatted(.number.precision(.fractionLength(1))))
                        .font(.system(size: 56, weight: .black, design: .rounded))
                    BodyText(L("For every message you sent"))
                }
                if stats.toolSeconds >= 1 {
                    HStack(alignment: .top, spacing: 36) {
                        DurationStat(seconds: stats.toolSeconds, label: L("Spent running tools"))
                        if stats.longestToolSeconds >= 1 {
                            DurationStat(seconds: stats.longestToolSeconds, label: L("Longest tool run"))
                        }
                    }
                }
            }

        case .leaderboard:
            VStack(spacing: 0) {
                Kicker(L("The model podium"))
                Spacer(minLength: 0)
                WrappedPodium(models: Array(stats.topModels.prefix(3)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .agents:
            VStack(alignment: .leading, spacing: 24) {
                Kicker(L("Agents at work"))
                if stats.tasksRun > 0 { BigStat(value: stats.tasksRun, label: L("Recent tasks run"), size: 64) }
                if stats.workflowRuns > 0 { BigStat(value: stats.workflowRuns, label: L("Recent workflow runs"), size: 56) }
                if stats.filesChanged > 0 { BigStat(value: stats.filesChanged, label: L("Files changed"), size: 56) }
            }

        case .summary:
            WrappedSummarySlide(
                stats: stats,
                year: year,
                costume: $summaryCostume
            )
        }
    }
}

// MARK: - Building blocks

/// A slide heading, on a liquid glass chip.
private struct Kicker: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        WrappedGlassChip(text: text)
    }
}

private struct BodyText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 20, weight: .semibold, design: .rounded))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 13, weight: .medium, design: .rounded))
            .opacity(0.7)
    }
}

/// A number that counts up when the slide appears.
struct BigStat: View {
    let value: Int
    let label: String
    var size: CGFloat = 88

    @State private var shown = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: WrappedFormat.number(shown))
                .font(.system(size: size, weight: .black, design: .rounded))
                .contentTransition(.numericText(value: Double(shown)))
                .minimumScaleFactor(0.4)
                .lineLimit(1)
            Text(verbatim: label)
                .font(.system(size: max(15, size / 4.5), weight: .semibold, design: .rounded))
                .opacity(0.85)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.2)) { shown = value }
        }
    }
}

private struct RankedList: View {
    let items: [WrappedStats.Ranked]
    let name: (String) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                HStack(spacing: 12) {
                    Text(verbatim: String(offset + 1))
                        .font(.system(size: 15, weight: .black, design: .rounded))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(WrappedPalette.snow.opacity(0.2)))
                    Text(verbatim: name(item.name))
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text(verbatim: WrappedFormat.number(item.count))
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .opacity(0.8)
                }
            }
        }
    }
}

private struct HourChart: View {
    let counts: [Int]

    var body: some View {
        let peak = max(counts.max() ?? 1, 1)
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(0..<24, id: \.self) { hour in
                Capsule()
                    .fill(WrappedPalette.snow.opacity(counts[hour] == peak ? 1 : 0.45))
                    .frame(height: max(3, 64 * CGFloat(counts[hour]) / CGFloat(peak)))
            }
        }
        .frame(height: 64, alignment: .bottom)
    }
}

// MARK: - Formatting

enum WrappedFormat {
    static func number(_ value: Int) -> String {
        value.formatted(.number.notation(value >= 100_000 ? .compactName : .automatic))
    }

    static func percent(_ share: Double) -> String {
        share.formatted(.percent.precision(.fractionLength(0)))
    }

    /// `.full` reads "1 hour, 11 minutes", `.abbreviated` reads "1h 11m".
    static func duration(_ seconds: Double, style: DateComponentsFormatter.UnitsStyle = .full) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : (seconds >= 60 ? [.minute] : [.second])
        formatter.unitsStyle = style
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? ""
    }

    static func hour(_ hour: Int) -> String {
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
        return date.formatted(.dateTime.hour())
    }

    /// `OsaurusAI/Raptor-0.7-4B-JANG_6M` → `Raptor-0.7-4B-JANG_6M`.
    static func modelName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    /// `OsaurusAI/Raptor-0.7-4B-JANG_6M` → `Raptor-0.7-4B`. Strips trailing
    /// quantization and format tags (4bit, JANG_6M, MXFP4, bf16, mlx, Q4_K_M...)
    /// so podium blocks show the model itself. Falls back to `modelName` when
    /// stripping would leave nothing.
    static func shortModelName(_ id: String) -> String {
        var name = modelName(id)
        let quantTag = #"[-_.](?:mlx|\d+-?bits?|jang(?:tq)?_?\w*|mxfp\d+|nvfp\d+|[bf]p?f?16|fp8|int[48]|q\d(?:_k)?(?:_[a-z]+)?|dwq|awq|gptq|gguf)$"#
        while let range = name.range(of: quantTag, options: [.regularExpression, .caseInsensitive]),
            range.lowerBound > name.startIndex
        {
            name.removeSubrange(range)
        }
        return name.isEmpty ? modelName(id) : name
    }

    static func persona(hour: Int) -> String {
        switch hour {
        case 21...23, 0..<5: return L("Night owl")
        case 5..<10: return L("Early bird")
        default: return L("Daytime regular")
        }
    }
}

