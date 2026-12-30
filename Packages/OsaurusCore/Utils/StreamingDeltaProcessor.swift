//
//  StreamingDeltaProcessor.swift
//  osaurus
//
//  Streaming delta processing pipeline used by ChatView. Handles delta
//  buffering and per-frame UI sync.
//
//  Reasoning routing is owned by the engine layer:
//    - Local MLX models: vmlx-swift's `BatchEngine.generate` emits
//      `Generation.reasoning(String)` deltas on a dedicated channel.
//      `GenerationEventMapper` translates each one to
//      `ModelRuntimeEvent.reasoning(_:)`, which `streamWithTools`
//      encodes as a `StreamingReasoningHint` sentinel.
//    - Remote providers: `RemoteProviderService` emits
//      `StreamingReasoningHint.encode(_:)` for streamed `reasoning_content`.
//  ChatView decodes the sentinel and forwards the text to
//  `receiveReasoning(_:)`, which appends to the Think panel.
//

import Foundation

/// Processes streaming LLM deltas into a ChatTurn with buffering and
/// throttled UI updates.
///
/// This type decides only *when* text reaches the transcript. How it appears
/// (the word-by-word fade) belongs to `TrailingTextFader`, which animates
/// color over text that is already laid out. Keeping the two apart is what
/// lets text land a few times a second while the motion runs at the display's
/// own rate, and why nothing here ever waits for an animation.
@MainActor
final class StreamingDeltaProcessor {

    // MARK: - State

    private var turn: ChatTurn
    private let onSync: (() -> Void)?

    /// Content received but not yet handed to the turn.
    private var pendingText = ""

    /// Fallback timer: safety net for push-based consumers where no more
    /// deltas may arrive to trigger an inline flush.
    private var flushTimer: Timer?
    private static let fallbackFlushInterval: TimeInterval = 0.1

    /// Bytes delivered so far, content and reasoning together.
    private var deliveredLength = 0
    private static let flushIntervalMs: Double = 16
    private static let maxPendingBytes = 64

    /// Sync batching: a flush appends to the turn, a sync triggers the UI
    /// update at a slower cadence to prevent churn.
    private var hasPendingContent = false
    private var lastSyncTime = Date()
    private var lastFlushTime = Date()
    private var syncCount = 0

    /// Repeating timer that delivers everything received since its last tick.
    /// Runs only while text is arriving with Smooth Streaming on.
    ///
    /// Internal (not `private`) so tests can assert that a processor
    /// destroyed mid-stream leaves no live run-loop timer behind.
    private(set) var deliveryTimer: Timer?

    /// How often text lands with Smooth Streaming on. Providers batch tokens
    /// unevenly, so a fixed beat reads as steady where arrival times don't.
    static let deliveryInterval: TimeInterval = 0.05

    /// Cached per-turn snapshot of `chatSmoothStreamingEnabled` (default true),
    /// refreshed in `init` and `reset(turn:)` instead of querying UserDefaults on every delta.
    private var smoothStreamingEnabled: Bool

    static func readSmoothStreamingEnabled() -> Bool {
        UserDefaults.standard.object(forKey: "chatSmoothStreamingEnabled") as? Bool ?? true
    }

    // MARK: - Init

    init(
        turn: ChatTurn,
        onSync: (() -> Void)? = nil
    ) {
        self.turn = turn
        self.onSync = onSync
        self.smoothStreamingEnabled = Self.readSmoothStreamingEnabled()
    }

    isolated deinit {
        // The timers hold `self` only weakly, so once this processor is gone
        // nothing else can invalidate them. Without this, a chat window
        // closed mid-stream left a repeating run-loop timer ticking for the
        // rest of the process.
        deliveryTimer?.invalidate()
        flushTimer?.invalidate()
    }

    // MARK: - Public API

    /// Receive a streaming content delta.
    func receiveDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        ChatPerfTrace.shared.count("stream.delta")
        ChatPerfTrace.shared.count("stream.deltaBytes", delta.utf8.count)
        pendingText += delta

        if smoothStreamingEnabled {
            deliverOnCadence()
            return
        }

        let now = Date()
        let timeSinceFlush = now.timeIntervalSince(lastFlushTime) * 1000

        if pendingText.utf8.count >= Self.maxPendingBytes || timeSinceFlush >= Self.flushIntervalMs {
            flush()
            syncIfNeeded(now: now)
        }

        // Fallback timer in case no more deltas arrive
        if flushTimer == nil, !pendingText.isEmpty {
            flushTimer = Self.scheduleTimer(every: Self.fallbackFlushInterval, repeats: false) { [weak self] in
                guard let self else { return }
                self.flush()
                self.syncToTurn()
            }
        }
    }

    /// Receive a streaming reasoning (thinking) delta. Routed directly to the
    /// turn's thinking channel, which the Think panel renders. Reasoning text
    /// arrives via the engine's parsed reasoning channel — no tag scanning
    /// happens here, so partial `<think>` fragments cannot leak.
    func receiveReasoning(_ text: String) {
        guard !text.isEmpty else { return }
        // A later reasoning phase must not be closed by an older visible
        // delta still waiting for delivery. Preserve channel order before
        // starting that new phase.
        flush()
        appendThinking(text)
        if smoothStreamingEnabled {
            deliverOnCadence()
        } else {
            syncIfNeeded(now: Date())
        }
    }

    /// Force-flush all buffered deltas to the turn's content channel.
    func flush() {
        flushTimer?.invalidate()
        flushTimer = nil
        guard !pendingText.isEmpty else { return }
        let text = pendingText
        pendingText = ""
        turn.appendContent(text)
        deliveredLength += text.utf8.count
        hasPendingContent = true
        lastFlushTime = Date()
    }

    /// Finalize streaming: hand over everything received and sync to the UI.
    /// Returns without waiting for the text's fade, which finishes on its own.
    func finalize() async {
        finishImmediately()
    }

    /// Deliver every received character now and stop all scheduled work, so
    /// nothing writes into a finalized turn.
    func finishImmediately() {
        flush()
        stopDeliveryTimer()
        syncToTurn()
    }

    /// Reset for a new streaming session with a new turn.
    func reset(turn: ChatTurn) {
        flushTimer?.invalidate()
        flushTimer = nil
        stopDeliveryTimer()
        self.turn = turn
        self.smoothStreamingEnabled = Self.readSmoothStreamingEnabled()
        pendingText = ""
        deliveredLength = 0
        hasPendingContent = false
        lastSyncTime = Date()
        lastFlushTime = Date()
        syncCount = 0
    }

    // MARK: - Private

    /// Deliver now when a full beat has already passed (the first token, or
    /// a model slower than the beat), otherwise on the next one.
    private func deliverOnCadence() {
        guard deliveryTimer == nil else { return }
        if syncCount == 0 || Date().timeIntervalSince(lastSyncTime) >= Self.deliveryInterval {
            deliver()
        }
        // `.common` modes: text keeps arriving while the reader drags the
        // scroller or has a menu open.
        deliveryTimer = Self.scheduleTimer(every: Self.deliveryInterval, repeats: true) { [weak self] in
            self?.deliveryTick()
        }
    }

    private func deliver() {
        flush()
        syncToTurn()
    }

    /// Stops the timer on the first beat with nothing to deliver, so a
    /// stalled stream doesn't idle-tick.
    private func deliveryTick() {
        guard !pendingText.isEmpty || hasPendingContent else {
            stopDeliveryTimer()
            return
        }
        // An unusually long paragraph or code block skips beats.
        let sinceSync = Date().timeIntervalSince(lastSyncTime) * 1000
        guard sinceSync >= syncIntervalMs * 0.9 else { return }
        deliver()
    }

    private func stopDeliveryTimer() {
        deliveryTimer?.invalidate()
        deliveryTimer = nil
    }

    private static func scheduleTimer(
        every interval: TimeInterval, repeats: Bool, _ body: @escaping @MainActor @Sendable () -> Void
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in onMainRunLoopTick(body) }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func appendThinking(_ s: String) {
        guard !s.isEmpty else { return }
        turn.appendThinking(s)
        deliveredLength += s.utf8.count
        hasPendingContent = true
    }

    private func syncToTurn() {
        guard hasPendingContent else { return }
        syncCount += 1
        ChatPerfTrace.shared.count("stream.syncToTurn")
        turn.notifyContentChanged()
        hasPendingContent = false
        lastSyncTime = Date()
        onSync?()
    }

    /// Shortest time between UI updates. An update lays out only the part of
    /// the reply still growing, which stays short unless one paragraph or
    /// code block runs on, so only that raises it.
    private var syncIntervalMs: Double {
        switch min(deliveredLength, turn.liveTailLength + turn.thinkingLength) {
        case ..<2_000: return 16
        case ..<8_000: return 33
        case ..<32_000: return 66
        default: return 100
        }
    }

    private func syncIfNeeded(now: Date) {
        guard hasPendingContent else { return }
        if syncCount == 0 || now.timeIntervalSince(lastSyncTime) * 1000 >= syncIntervalMs {
            syncToTurn()
        }
    }
}
