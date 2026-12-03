import AppKit
import Foundation

@MainActor
final class OsaurusRouterAccountService: ObservableObject {
    static let shared = OsaurusRouterAccountService()

    @Published private(set) var balance: OsaurusRouterBalanceResponse?
    /// The last balance returned by `/credits/balance`, untouched by the
    /// optimistic post-request deductions applied to `balance`. Server values
    /// only move up when credits land, so increases here are real credits.
    @Published private(set) var lastFetchedBalance: OsaurusRouterBalanceResponse?
    @Published private(set) var usage: [OsaurusRouterUsageItem] = []
    @Published private(set) var nextUsageCursor: String?
    @Published private(set) var transactions: [OsaurusRouterTransactionItem] = []
    @Published private(set) var nextTransactionsCursor: String?
    @Published private(set) var isLoadingBalance = false
    @Published private(set) var isLoadingUsage = false
    @Published private(set) var isLoadingTransactions = false
    @Published private(set) var isCreatingCheckout = false
    @Published var lastError: String?

    // MARK: Hosted web search state

    /// Auto-pay preference + lifetime free-grant state from
    /// `GET /credits/web-settings`; nil until first fetched.
    @Published private(set) var webSettings: OsaurusRouterWebSettingsResponse?
    /// Metadata-only history of billed web requests (`/credits/web-usage`).
    @Published private(set) var webUsage: [OsaurusRouterWebUsageItem] = []
    @Published private(set) var nextWebUsageCursor: String?
    @Published private(set) var isLoadingWebSettings = false
    @Published private(set) var isLoadingWebUsage = false
    @Published private(set) var isUpdatingWebSettings = false
    /// Billing outcome of the most recent hosted search/contents call this
    /// session; drives the search-credit balance hint.
    @Published private(set) var lastWebBilling: RouterWebBillingSummary?
    /// Set when a hosted web search hit `402 INSUFFICIENT_FUNDS` — premium
    /// search is falling back to built-in sources until the user tops up. Cleared
    /// when the balance rises or a hosted request succeeds again.
    @Published private(set) var webSearchNeedsTopUp = false

    /// Bumped (debounced) whenever a billed Router stream settled, so a usage
    /// list that is on screen can refetch `/credits/usage` while hidden
    /// surfaces fetch nothing. Replaces the old per-summary usage fetch,
    /// which issued one signed request per tool round of an agent loop even
    /// with no Credits UI open.
    @Published private(set) var usageRevision = 0

    private let client: OsaurusRouterAPIClient
    // Retained for the lifetime of the singleton so balance refreshes when the
    // user returns from Stripe Checkout.
    private var activationObserver: NSObjectProtocol?
    /// Set when a Checkout session is created; cleared once an observed balance
    /// increase confirms it (or after `maxTopUpConfirmationPolls` fruitless
    /// activation polls — the tab was abandoned). Gates both the
    /// activation-driven balance poll and `balance_topup_succeeded`, so the
    /// Router is only asked on activation while a top-up is actually pending.
    private(set) var awaitingTopUpConfirmation = false
    private var topUpConfirmationPolls = 0
    nonisolated static let maxTopUpConfirmationPolls = 10

    /// Last successful `/credits/balance` fetch (monotonic clock, so sleep
    /// and wall-clock corrections cannot make an old value look fresh) and
    /// the in-flight refresh every concurrent caller shares.
    private var balanceFetchedAt: ContinuousClock.Instant?
    private var balanceRefreshTask: Task<Void, Never>?

    /// Debounce before `usageRevision` moves after a billed stream, so a
    /// tool-heavy turn's burst of summaries becomes one refetch. Injectable
    /// for tests.
    private let usageRevisionDebounce: TimeInterval
    private var usageRevisionTask: Task<Void, Never>?
    nonisolated static let defaultUsageRevisionDebounce: TimeInterval = 5

    // State for `balanceForLocalAPI`. Ages use `ContinuousClock` so wall-clock
    // corrections and system sleep cannot make an old value look fresh.
    private static let localAPIBalanceTimeout: TimeInterval = 8
    private var localAPIBalanceCache:
        (balance: OsaurusRouterBalanceResponse, fetchedAt: Date, at: ContinuousClock.Instant)?
    private var localAPIBalanceFailure: (result: LocalCreditsBalanceResult, at: ContinuousClock.Instant)?
    private var localAPIBalanceRefresh: Task<Void, Never>?
    private var localAPIBalanceGeneration = 0
    private var identityObserver: NSObjectProtocol?

    /// Eventually-consistent identity gate for the balance path (see
    /// `refreshBalance`). Injectable so tests can run the request contract
    /// without a keychain.
    private let identityExists: () -> Bool

    init(
        client: OsaurusRouterAPIClient = .shared,
        usageRevisionDebounce: TimeInterval = OsaurusRouterAccountService.defaultUsageRevisionDebounce,
        observesNotifications: Bool = true,
        identityExists: @escaping () -> Bool = { OsaurusIdentity.existsCached() }
    ) {
        self.client = client
        self.usageRevisionDebounce = usageRevisionDebounce
        self.identityExists = identityExists
        guard observesNotifications else { return }
        // A deleted or restored identity is a different account: never serve
        // the previous account's balance from the local API cache.
        identityObserver = NotificationCenter.default.addObserver(
            forName: .osaurusIdentityChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearLocalAPIBalance()
                self?.balanceFetchedAt = nil
                self?.lastFetchedBalance = nil
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleAppActivation()
            }
        }
    }

    /// App regained focus. The only reason to ask the Router here is a
    /// pending Stripe top-up: the redirect grants nothing, the webhook does,
    /// so poll the balance until the increase is visible — bounded, because
    /// an abandoned Checkout tab would otherwise poll on every activation
    /// forever. Every other surface fetches when it is opened.
    func handleAppActivation() async {
        guard OsaurusRouter.isEnabled, awaitingTopUpConfirmation else { return }
        topUpConfirmationPolls += 1
        await refreshBalance()
        if awaitingTopUpConfirmation, topUpConfirmationPolls >= Self.maxTopUpConfirmationPolls {
            awaitingTopUpConfirmation = false
        }
    }

    /// User-facing balance in credits (e.g. "72,500 credits") for sentence
    /// contexts like chat modals. Micro-USD stays the internal unit; dollars
    /// appear only in the top-up flow.
    var formattedBalance: String {
        OsaurusRouter.formatMicroAsCredits(balance?.balanceMicro ?? "0")
    }

    /// Hero balance figure without the unit ("212,085"); pair with a small
    /// "credits" caption so large balances don't blow out headline layouts.
    var formattedBalanceValue: String {
        OsaurusRouter.formatMicroAsCreditsValue(balance?.balanceMicro ?? "0")
    }

    /// Abbreviated balance for tight chrome ("212.1K credits").
    var compactFormattedBalance: String {
        OsaurusRouter.formatMicroAsCreditsCompact(balance?.balanceMicro ?? "0")
    }

    /// Current balance in micro-USD (0 when unknown or unparseable).
    var balanceMicroValue: Int64 {
        Int64(balance?.balanceMicro ?? "") ?? 0
    }

    var isFrozen: Bool {
        balance?.frozen == true
    }

    func refreshAll() async {
        guard OsaurusRouter.isEnabled else { return }
        await RemoteProviderManager.shared.connectOsaurusRouterIfPossible()
        await refreshBalance()
        await refreshUsage(reset: true)
    }

    /// Clear all cached account state when the user turns the router off. Called
    /// from `RemoteProviderManager.setOsaurusRouterEnabled(false)` so the Credits
    /// UI doesn't show a stale balance/activity while server polling is stopped.
    func clearForDisabledRouter() {
        clearLocalAPIBalance()
        balanceFetchedAt = nil
        awaitingTopUpConfirmation = false
        balance = nil
        lastFetchedBalance = nil
        usage = []
        nextUsageCursor = nil
        transactions = []
        nextTransactionsCursor = nil
        lastError = nil
        webSettings = nil
        webUsage = []
        nextWebUsageCursor = nil
        lastWebBilling = nil
        webSearchNeedsTopUp = false
    }

    /// Fetch `/credits/balance`. With `ifOlderThan`, a balance fetched more
    /// recently than that is kept (passive chrome such as the composer chip
    /// uses this; user-opened surfaces refresh unconditionally). Concurrent
    /// callers share one in-flight request, so N chips mounting at once is
    /// one signed request, not N.
    func refreshBalance(ifOlderThan maxAge: TimeInterval? = nil) async {
        // Master switch off: never hit `/credits/balance`. This also neutralizes
        // the activation path, which calls straight in here.
        guard OsaurusRouter.isEnabled else { return }
        // Eventually-consistent gate: `exists()` issues a synchronous keychain
        // query that blocks the main actor for seconds. The memo is updated
        // in-process on identity install/delete, so the balance refresh never
        // needs a per-call `SecItemCopyMatching` here.
        guard identityExists() else {
            balance = nil
            lastFetchedBalance = nil
            lastError = OsaurusRouterAPIError.noIdentity.localizedDescription
            return
        }
        if let maxAge, balance != nil, let fetchedAt = balanceFetchedAt,
            fetchedAt.duration(to: .now) < .seconds(maxAge)
        {
            return
        }
        if let inFlight = balanceRefreshTask {
            await inFlight.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performBalanceRefresh()
        }
        balanceRefreshTask = task
        await task.value
        if balanceRefreshTask == task { balanceRefreshTask = nil }
    }

    private func performBalanceRefresh() async {
        isLoadingBalance = true
        defer { isLoadingBalance = false }
        do {
            let previousMicro = balanceMicroValue
            let newBalance = try await client.balance()
            balance = newBalance
            lastFetchedBalance = newBalance
            balanceFetchedAt = .now
            lastError = nil
            // Best-effort top-up confirmation: a balance increase after we
            // initiated a Checkout (and returned to the app) means the funds
            // landed. Server-side webhook confirmation isn't available client-
            // side, so this stands in — and it never fires on mere sheet
            // dismissal because the balance wouldn't have moved.
            let newMicro = Int64(newBalance.balanceMicro) ?? 0
            if awaitingTopUpConfirmation, newMicro > previousMicro {
                awaitingTopUpConfirmation = false
                FeatureTelemetry.balanceTopUpSucceeded()
            }
            // A top-up lifts the premium-search exhaustion state; the next
            // hosted search can bill the balance again.
            if webSearchNeedsTopUp, newMicro > previousMicro {
                webSearchNeedsTopUp = false
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Local HTTP API balance

    /// Balance for the local `GET /credits/balance` endpoint. Deliberately
    /// separate from the `@Published` Credits state: an external poller must
    /// never drive the UI's spinner or error banner, and the UI's optimistic
    /// post-request deductions must never be served as a Router-fetched value.
    ///
    /// Fresh for `maxAge`; after a failed refresh the Router is not retried
    /// for `failureBackoff`, and concurrent callers share one in-flight
    /// request, so polling never becomes one signed Router request per poll.
    /// The last fetched balance is returned flagged stale when a refresh fails.
    func balanceForLocalAPI(
        maxAge: TimeInterval = 30,
        failureBackoff: TimeInterval = 10
    ) async -> LocalCreditsBalanceResult {
        if let blocked = localAPIBalancePrecondition() { return blocked }
        if let fresh = freshLocalAPIBalance(maxAge: maxAge) { return fresh }
        if let failure = localAPIBalanceFailure,
            failure.at.duration(to: .now) < .seconds(failureBackoff)
        {
            return staleLocalAPIBalance(or: failure.result)
        }

        let refresh = localAPIBalanceRefresh ?? startLocalAPIBalanceRefresh()
        await refresh.value

        // The Router switch or identity may have changed during the await.
        if let blocked = localAPIBalancePrecondition() { return blocked }
        if let fresh = freshLocalAPIBalance(maxAge: maxAge) { return fresh }
        return staleLocalAPIBalance(
            or: localAPIBalanceFailure?.result ?? .unavailable("The Osaurus Router could not be reached.")
        )
    }

    private func localAPIBalancePrecondition() -> LocalCreditsBalanceResult? {
        guard OsaurusRouter.isEnabled else { return .routerDisabled }
        guard OsaurusIdentity.existsCached() else { return .noIdentity }
        return nil
    }

    private func freshLocalAPIBalance(maxAge: TimeInterval) -> LocalCreditsBalanceResult? {
        guard let cache = localAPIBalanceCache, cache.at.duration(to: .now) < .seconds(maxAge) else {
            return nil
        }
        return .balance(cache.balance, fetchedAt: cache.fetchedAt, stale: false)
    }

    private func staleLocalAPIBalance(or fallback: LocalCreditsBalanceResult) -> LocalCreditsBalanceResult {
        guard let cache = localAPIBalanceCache else { return fallback }
        return .balance(cache.balance, fetchedAt: cache.fetchedAt, stale: true)
    }

    private func startLocalAPIBalanceRefresh() -> Task<Void, Never> {
        let generation = localAPIBalanceGeneration
        let client = client
        let task = Task { [weak self] in
            let outcome: Result<OsaurusRouterBalanceResponse, Error>
            do {
                outcome = .success(try await client.balance(timeout: Self.localAPIBalanceTimeout))
            } catch {
                outcome = .failure(error)
            }
            // A bumped generation means the Router was turned off or the
            // identity changed mid-flight: this result belongs to old state.
            guard let self, self.localAPIBalanceGeneration == generation else { return }
            self.localAPIBalanceRefresh = nil
            switch outcome {
            case .success(let balance):
                self.localAPIBalanceCache = (balance, Date(), .now)
                self.localAPIBalanceFailure = nil
            case .failure(let error):
                self.localAPIBalanceFailure = (LocalCreditsBalance.result(forRefreshError: error), .now)
            }
        }
        localAPIBalanceRefresh = task
        return task
    }

    private func clearLocalAPIBalance() {
        localAPIBalanceGeneration += 1
        localAPIBalanceRefresh?.cancel()
        localAPIBalanceRefresh = nil
        localAPIBalanceCache = nil
        localAPIBalanceFailure = nil
    }

    func refreshUsage(reset: Bool = true) async {
        guard OsaurusRouter.isEnabled else { return }
        // Cache-backed gate: `OsaurusIdentity.exists()` issues a synchronous
        // `SecItemCopyMatching` that can block the main actor for seconds.
        guard identityExists() else {
            usage = []
            nextUsageCursor = nil
            lastError = OsaurusRouterAPIError.noIdentity.localizedDescription
            return
        }

        if reset {
            nextUsageCursor = nil
        }
        isLoadingUsage = true
        defer { isLoadingUsage = false }
        do {
            let response = try await client.usage(limit: 50, cursor: reset ? nil : nextUsageCursor)
            usage = reset ? response.data : usage + response.data
            nextUsageCursor = response.nextCursor
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadMoreUsage() async {
        guard nextUsageCursor != nil, !isLoadingUsage else { return }
        await refreshUsage(reset: false)
    }

    func refreshTransactions(reset: Bool = true) async {
        guard OsaurusRouter.isEnabled else { return }
        guard identityExists() else {
            transactions = []
            nextTransactionsCursor = nil
            lastError = OsaurusRouterAPIError.noIdentity.localizedDescription
            return
        }

        if reset {
            nextTransactionsCursor = nil
        }
        isLoadingTransactions = true
        defer { isLoadingTransactions = false }
        do {
            let response = try await client.transactions(limit: 50, cursor: reset ? nil : nextTransactionsCursor)
            transactions = reset ? response.data : transactions + response.data
            nextTransactionsCursor = response.nextCursor
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func loadMoreTransactions() async {
        guard nextTransactionsCursor != nil, !isLoadingTransactions else { return }
        await refreshTransactions(reset: false)
    }

    func createCheckout(amountMicro: Int = OsaurusRouter.minimumTopUpMicro) async -> URL? {
        guard amountMicro >= OsaurusRouter.minimumTopUpMicro else {
            lastError = OsaurusRouterAPIError.belowMinimumTopUp.localizedDescription
            return nil
        }
        guard identityExists() else {
            lastError = OsaurusRouterAPIError.noIdentity.localizedDescription
            return nil
        }

        isCreatingCheckout = true
        defer { isCreatingCheckout = false }
        do {
            let checkout = try await client.checkout(amountMicro: String(amountMicro))
            guard let url = URL(string: checkout.checkoutURL) else {
                throw OsaurusRouterAPIError.invalidResponse
            }
            lastError = nil
            armTopUpConfirmation()
            FeatureTelemetry.balanceTopUpInitiated()
            return url
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// A Checkout session exists and is about to open. Arm the confirmation
    /// watcher so activation polls the balance until the increase lands (and
    /// that increase counts as a completed top-up). Internal so tests can
    /// exercise the bounded poll without a Stripe round-trip.
    func armTopUpConfirmation() {
        awaitingTopUpConfirmation = true
        topUpConfirmationPolls = 0
    }

    func noteRouterSummary(_ summary: OsaurusRouterSummaryEvent.Summary) {
        // `billed_to: "workspace:<id>"` means the charge hit that workspace pool, not
        // the personal wallet — deducting locally would show a phantom spend.
        // Let the Workspaces surface refresh the right ledger instead.
        if let workspaceId = summary.billedWorkspaceId {
            WorkspacesService.shared.noteWorkspaceBilled(workspaceId: workspaceId)
            return
        }
        // The usage list, when one is on screen, refetches on the (debounced)
        // revision bump rather than after every summary frame.
        scheduleUsageRevisionBump()
        guard let current = balance, let currentMicro = Int64(current.balanceMicro),
            let costMicro = Int64(summary.costMicro)
        else {
            Task { await refreshBalance() }
            return
        }
        let updated = max(0, currentMicro - costMicro)
        balance = OsaurusRouterBalanceResponse(balanceMicro: String(updated), frozen: current.frozen)
    }

    /// Coalesce a burst of billed summaries (one per tool round) into a
    /// single `usageRevision` increment shortly after the last. Surfaces
    /// showing usage observe the revision; nothing is fetched here.
    private func scheduleUsageRevisionBump() {
        guard usageRevisionTask == nil else { return }
        usageRevisionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.usageRevisionDebounce ?? 0))
            guard let self, !Task.isCancelled else { return }
            self.usageRevisionTask = nil
            self.usageRevision &+= 1
        }
    }

    // MARK: - Hosted web search

    func refreshWebSettings() async {
        guard OsaurusRouter.isEnabled, OsaurusIdentity.existsCached() else { return }
        isLoadingWebSettings = true
        defer { isLoadingWebSettings = false }
        do {
            webSettings = try await client.webSettings()
        } catch {
            // 404 = hosted web search disabled server-side; leave settings nil
            // without surfacing an error (the Credits card hides itself).
            if !Self.isFeatureUnavailable(error) {
                lastError = error.localizedDescription
            }
        }
    }

    func setWebAutoPay(_ enabled: Bool) async {
        guard OsaurusRouter.isEnabled, OsaurusIdentity.existsCached() else { return }
        isUpdatingWebSettings = true
        defer { isUpdatingWebSettings = false }
        do {
            webSettings = try await client.updateWebSettings(autoPayEnabled: enabled)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshWebUsage(reset: Bool = true) async {
        guard OsaurusRouter.isEnabled, OsaurusIdentity.existsCached() else {
            webUsage = []
            nextWebUsageCursor = nil
            return
        }
        if reset {
            nextWebUsageCursor = nil
        }
        isLoadingWebUsage = true
        defer { isLoadingWebUsage = false }
        do {
            let response = try await client.webUsage(limit: 50, cursor: reset ? nil : nextWebUsageCursor)
            webUsage = reset ? response.data : webUsage + response.data
            nextWebUsageCursor = response.nextCursor
        } catch {
            if !Self.isFeatureUnavailable(error) {
                lastError = error.localizedDescription
            }
        }
    }

    func loadMoreWebUsage() async {
        guard nextWebUsageCursor != nil, !isLoadingWebUsage else { return }
        await refreshWebUsage(reset: false)
    }

    /// Apply the billing outcome of a hosted search/contents response: an
    /// optimistic balance decrement for paid requests (same pattern as
    /// `noteRouterSummary`) plus a cached grant snapshot for the Credits UI.
    /// Called after every hosted response, so a success also clears the
    /// exhaustion flag.
    func noteWebBilling(_ summary: RouterWebBillingSummary) {
        lastWebBilling = summary
        webSearchNeedsTopUp = false

        // Keep the cached grant counters current without another round-trip.
        if let included = summary.allowanceIncluded,
            let used = summary.allowanceUsed,
            let remaining = summary.allowanceRemaining
        {
            let allowance = OsaurusRouterWebAllowance(
                includedTotal: included, usedTotal: used, remainingTotal: remaining)
            var settings =
                webSettings
                ?? OsaurusRouterWebSettingsResponse(autoPayEnabled: true, grants: nil)
            var grants = settings.grants ?? .init(search: nil, contents: nil)
            if summary.operation == "contents" {
                grants.contents = allowance
            } else {
                grants.search = allowance
            }
            settings.grants = grants
            webSettings = settings
        }

        guard let current = balance, let currentMicro = Int64(current.balanceMicro),
            let costMicro = Int64(summary.costMicro), costMicro > 0
        else { return }
        let updated = max(0, currentMicro - costMicro)
        balance = OsaurusRouterBalanceResponse(balanceMicro: String(updated), frozen: current.frozen)
    }

    /// A hosted web request failed with `402 INSUFFICIENT_FUNDS`. The search
    /// itself falls back to built-in sources, but the billing state must still
    /// reach the UI: refresh server truth and surface the top-up hint.
    func noteWebInsufficientFunds() {
        webSearchNeedsTopUp = true
        Task { await refreshBalance() }
    }

    /// A hosted web request returned `402 PAID_WEB_DISABLED`: the user's
    /// auto-pay switch is off and the grant is exhausted. Not an error —
    /// just keep the cached setting truthful.
    func noteWebPaidDisabled() {
        if var settings = webSettings {
            settings.autoPayEnabled = false
            webSettings = settings
        }
    }

    private static func isFeatureUnavailable(_ error: Error) -> Bool {
        if case .server(_, _, let status) = error as? OsaurusRouterAPIError {
            return status == 404
        }
        return false
    }

    // MARK: - Missing-summary reconciliation

    /// Debounce window before the server-truth refresh fires. Long enough to
    /// collapse a burst of failing streams (e.g. brief offline window, agent
    /// loop erroring repeatedly) into one refresh pass, short enough that the
    /// Credits UI catches up while the user is still looking at it.
    nonisolated static let missingSummaryReconcileDebounce: TimeInterval = 5

    private var missingSummaryReconcileTask: Task<Void, Never>?

    /// A Router stream reached the wire but terminated without its billing
    /// summary frame (mid-stream error, user cancel, truncation). The server
    /// may still have charged for the partial generation, and the optimistic
    /// local decrement (`noteRouterSummary`) never ran — so the cached
    /// balance can drift from server truth. Schedule a debounced balance
    /// refresh as reconciliation (the server is authoritative) and bump the
    /// usage revision so an open usage list catches up too.
    func reconcileAfterStreamWithoutSummary() {
        guard OsaurusRouter.isEnabled else { return }
        scheduleUsageRevisionBump()
        missingSummaryReconcileTask?.cancel()
        missingSummaryReconcileTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(Self.missingSummaryReconcileDebounce * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            await self?.refreshBalance()
        }
    }
}
