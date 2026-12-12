//
//  CloudModelBrowserDialog.swift
//  osaurus
//
//  The live Osaurus Cloud catalog, laid out like Local Models: tabs by what
//  a model makes, search, filter chips, and a sortable table. Favorites use
//  the same store as the compact chat picker; choosing a model dismisses
//  this dialog.
//

import AppKit
import SwiftUI

struct CloudModelBrowserDialog: View {
    let options: [ModelPickerItem]
    @Binding var selectedModel: String?
    let onDismiss: () -> Void
    let onManageCloud: () -> Void

    @Environment(\.theme) private var theme
    @ObservedObject private var providerManager = RemoteProviderManager.shared
    @ObservedObject private var favoritesStore = FavoriteModelsStore.shared
    @ObservedObject private var accountService = OsaurusRouterAccountService.shared
    @AppStorage(OsaurusRouter.encryptedChatDefaultsKey) private var encryptedChatEnabled = OsaurusRouter.encryptedChatDefault

    @State private var kind: CloudModelKind = .chat
    @State private var filter: CloudModelFilter?
    @State private var searchText = ""
    @State private var contextFilter: ModelPickerContextFilter = .any
    @State private var sort: SettingsDataTableSort<CloudModelSortKey>?
    /// The row arrow keys moved to; Return picks it.
    @State private var highlighted: String?
    @State private var isRefreshing = false
    @State private var refreshFailed = false

    private var providerState: RemoteProviderState? {
        providerManager.providerStates[RemoteProviderManager.osaurusRouterProviderId]
    }

    private var catalog: [ModelPickerItem] {
        options.filter { item in
            guard case .remote(_, let providerID) = item.source else { return false }
            return providerID == RemoteProviderManager.osaurusRouterProviderId && item.isMLXFormat
        }
    }

    var body: some View {
        // Derive one snapshot per dialog update, not once per consumer.
        let catalog = catalog
        let kinds = CloudModelKind.allCases.filter { kind in catalog.contains { CloudModelKind.of($0) == kind } }
        let kind = kinds.contains(self.kind) ? self.kind : (kinds.first ?? .chat)
        let searched = catalog.filter { $0.matches(searchQuery: searchText) }
        let inKind = searched
            .filter { CloudModelKind.of($0) == kind }
            .filteredByContext(kind == .chat ? contextFilter : .any)
        let filtered = filter.map { filter in inKind.filter { includes(filter, $0) } } ?? inKind
        let rows = ChatModelPickerProvider.cloudBrowserRows(
            filtered, sort: sort.map { ($0.key, $0.ascending) }, encryptedChatEnabled: encryptedChatEnabled)
        let canBrowse = providerManager.isOsaurusRouterEnabled && !providerManager.isOffline && !catalog.isEmpty

        VStack(spacing: theme.space.s0) {
            sheetHeader(kind: kind)
            if canBrowse {
                toolbar(kinds: kinds, kind: kind, searched: searched, inKind: inKind)
                if rows.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        table(rows: rows, kind: kind)
                            .padding(.horizontal, theme.space.s20)
                            .padding(.bottom, theme.space.s20)
                    }
                }
            } else {
                catalogStatus
            }
        }
        .fittedSheetFrame(width: 1040, height: 800)
        .background(theme.surface.canvas)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onExitCommand(perform: onDismiss)
        .onKeyPress(.return) {
            guard let highlighted, rows.contains(where: { $0.id == highlighted }) else { return .ignored }
            pick(highlighted)
            return .handled
        }
        .task {
            // Opening the compact picker already refreshes connected providers
            // and publishes its catalog. Do not repeat that work during this
            // sheet's entrance; fetch here only when there is nothing to show.
            if catalog.isEmpty { await refreshCatalog() }
        }
    }

    // MARK: - Header

    private func sheetHeader(kind: CloudModelKind) -> some View {
        var header = SettingsSheetHeader(
            icon: "cloud",
            title: "Osaurus Cloud",
            subtitleText: kind == .chat
                ? L("Prices are credits per 1M tokens, with the dollar cost below. 10,000 credits = $1.")
                : L("Prices are credits per run, with the dollar cost below. 10,000 credits = $1."),
            onClose: onDismiss
        )
        header.accessory = AnyView(balance)
        return header
    }

    private var balance: some View {
        HStack(spacing: theme.space.s12) {
            if let balance = accountService.balance {
                VStack(alignment: .trailing, spacing: theme.space.s0) {
                    Text("Balance", bundle: .module)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.tertiary)
                    Text(verbatim: OsaurusRouter.formatMicroAsCredits(balance.balanceMicro))
                        .font(SettingsFont.rowTitle.monospacedDigit())
                        .foregroundColor(theme.text.primary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("cloud-browser-balance")
            }
            SettingsButton(.secondary, "Manage Credits", size: .compact, action: onManageCloud)
        }
    }

    // MARK: - Toolbar

    private func toolbar(
        kinds: [CloudModelKind], kind: CloudModelKind, searched: [ModelPickerItem], inKind: [ModelPickerItem]
    ) -> some View {
        let filters = CloudModelFilter.available(for: kind)
        return VStack(alignment: .leading, spacing: theme.space.s12) {
            SettingsTabsRow(
                selection: Binding(
                    get: { kind },
                    set: { picked in
                        guard picked != self.kind else { return }
                        self.kind = picked
                        filter = nil
                        sort = nil
                        highlighted = nil
                    }
                ),
                tabs: kinds,
                counts: Dictionary(uniqueKeysWithValues: kinds.map { tab in
                    (tab, searched.filter { CloudModelKind.of($0) == tab }.count)
                }),
                searchText: $searchText,
                searchPlaceholder: "Search models"
            ) {
                if kind == .chat {
                    SettingsMenuPicker(selection: $contextFilter) {
                        ForEach(ModelPickerContextFilter.allCases) { filter in
                            Text(verbatim: filter.contextLabel).tag(filter)
                        }
                    }
                    .accessibilityLabel(Text("Context", bundle: .module))
                    .help(L("Minimum context window"))
                }
            }
            FilterChipRow(
                filters,
                selection: $filter,
                allCount: inKind.count,
                title: \.title,
                icon: { $0.icon },
                count: { filter in inKind.filter { includes(filter, $0) }.count }
            )
            if kind == .chat {
                encryptionNote
            }
            if refreshFailed {
                Text("Couldn't refresh. Showing the last available catalog.", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, theme.space.s20)
        .padding(.top, theme.space.s16)
        .padding(.bottom, theme.space.s12)
    }

    private var encryptionNote: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
            Image(systemName: "lock.fill")
                .glyphSize(.footnote, weight: .semibold)
                .foregroundStyle(theme.status.success.ink ?? theme.status.success.foreground)
                .accessibilityHidden(true)
            MarkdownLinkText(
                markdown: L("Neither Osaurus nor the model provider can read chats with Encrypted models.") + " "
                    + OsaurusWebLinks.cloudEncryptionMarkdown,
                textColor: theme.text.secondary
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.status(.success))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("cloud-browser-encryption-note")
    }

    private func includes(_ filter: CloudModelFilter, _ model: ModelPickerItem) -> Bool {
        filter.includes(model, encryptedChatEnabled: encryptedChatEnabled) {
            favoritesStore.isFavorite($0.favoriteKey)
        }
    }

    // MARK: - Table

    private func table(rows: [ModelPickerItem], kind: CloudModelKind) -> some View {
        SettingsDataTable(
            columns: Self.columns(for: kind),
            rows: rows,
            sort: $sort,
            selection: Binding(
                get: { highlighted ?? selectedModel },
                set: { id in
                    guard let id else { return }
                    // Arrow keys move the highlight; a click picks the row.
                    if NSApp.currentEvent?.type == .keyDown {
                        highlighted = id
                    } else {
                        pick(id)
                    }
                }
            ),
            rowActionLabel: "Use this model"
        ) { model, column in
            CloudModelBrowserCell(
                model: model,
                column: column.id,
                kind: kind,
                isSelected: model.id == selectedModel,
                isEncrypted: model.goesEncrypted(enabled: encryptedChatEnabled),
                isFavorite: favoritesStore.isFavorite(model.favoriteKey),
                onToggleFavorite: { favoritesStore.toggle(model.favoriteKey) }
            )
            .equatable()
        }
        .accessibilityLabel(Text("Cloud models", bundle: .module))
    }

    private static func columns(for kind: CloudModelKind) -> [SettingsDataTableColumn<CloudModelSortKey>] {
        var columns = [
            SettingsDataTableColumn<CloudModelSortKey>(
                id: "model", title: "Model", width: .flexible(min: 220), sortKey: .name)
        ]
        switch kind {
        case .chat:
            columns += [
                SettingsDataTableColumn(
                    id: "context", title: "Context", width: .fixed(80), alignment: .trailing,
                    sortKey: .context, initialAscending: false, hidePriority: 1),
                SettingsDataTableColumn(
                    id: "input", title: "Input", width: .fixed(96), alignment: .trailing, sortKey: .input),
                SettingsDataTableColumn(
                    id: "output", title: "Output", width: .fixed(96), alignment: .trailing, sortKey: .output),
            ]
        case .image, .video:
            columns.append(
                SettingsDataTableColumn(
                    id: "price", title: "Price", width: .fixed(168), alignment: .trailing, sortKey: .price))
        }
        columns.append(SettingsDataTableColumn(id: "favorite", title: "", width: .fixed(28), alignment: .trailing))
        return columns
    }

    private func pick(_ id: String) {
        selectedModel = id
        onDismiss()
    }

    // MARK: - Empty and status states

    private var emptyState: some View {
        SettingsEmptyState(
            inline: "magnifyingglass",
            title: L("No models match"),
            hint: L("Try another search or clear your filters."),
            secondaryAction: SettingsEmptyState.Action(title: L("Clear search and filters"), icon: "") {
                searchText = ""
                contextFilter = .any
                filter = nil
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(theme.space.s24)
    }

    private var catalogStatus: some View {
        VStack(spacing: theme.space.s12) {
            if !providerManager.isOsaurusRouterEnabled {
                statusText("Osaurus Cloud is off", detail: "Open Credits to enable Osaurus Cloud.")
            } else if providerManager.isOffline {
                statusText("You're offline", detail: "Connect to the internet to browse Cloud models.")
            } else if isRefreshing || providerState?.isConnecting == true {
                SettingsSpinner()
                    .accessibilityLabel(Text("Loading Cloud models", bundle: .module))
                statusText("Loading Cloud models…", detail: "The catalog will appear when the connection is ready.")
            } else if refreshFailed || providerState?.lastError != nil {
                statusText("Couldn't load Cloud models", detail: "Try again, or open Credits to review your Cloud settings.")
                retryButton
            } else if !OsaurusIdentity.existsCached() {
                statusText("Set up Osaurus Cloud", detail: "Open Credits to set up your Cloud account.")
            } else {
                statusText("No Cloud models available", detail: "Refresh the catalog, or open Credits to review your Cloud settings.")
                retryButton
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(theme.space.s24)
    }

    private func statusText(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(spacing: theme.space.s8) {
            Text(title, bundle: .module)
                .font(SettingsFont.rowTitle)
                .foregroundColor(theme.text.primary)
            Text(detail, bundle: .module)
                .font(SettingsFont.caption)
                .foregroundColor(theme.text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var retryButton: some View {
        SettingsButton(.secondary, "Try again", size: .compact) {
            Task { await refreshCatalog() }
        }
    }

    private func refreshCatalog() async {
        guard !isRefreshing, providerManager.isOsaurusRouterEnabled,
            !providerManager.isOffline, OsaurusIdentity.existsCached()
        else { return }
        isRefreshing = true
        refreshFailed = false
        defer { isRefreshing = false }
        if providerState?.isConnected == true {
            let refreshed = await providerManager.refetchModels(
                providerId: RemoteProviderManager.osaurusRouterProviderId
            )
            refreshFailed = !refreshed
        } else {
            await providerManager.connectOsaurusRouterIfPossible()
            refreshFailed = providerState?.isConnected != true
        }
        await ModelPickerItemCache.shared.buildModelPickerItems()
    }
}

private extension ModelPickerContextFilter {
    /// Menu label naming the unit, since the menu sits without a field label.
    var contextLabel: String {
        switch self {
        case .any: return L("Any context")
        case .min32K: return L("32K+ context")
        case .min128K: return L("128K+ context")
        case .min256K: return L("256K+ context")
        case .min1M: return L("1M+ context")
        }
    }
}

/// One cell of the Cloud table. Compares what it draws so a favorites or
/// balance publish doesn't re-render every row.
private struct CloudModelBrowserCell: View, Equatable {
    let model: ModelPickerItem
    let column: String
    let kind: CloudModelKind
    let isSelected: Bool
    let isEncrypted: Bool
    let isFavorite: Bool
    let onToggleFavorite: () -> Void

    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model.id == rhs.model.id && lhs.column == rhs.column && lhs.kind == rhs.kind
            && lhs.isSelected == rhs.isSelected && lhs.isEncrypted == rhs.isEncrypted
            && lhs.isFavorite == rhs.isFavorite
    }

    var body: some View {
        switch column {
        case "model": modelCell
        case "context":
            metric(model.contextLength.flatMap(OsaurusRouterModel.formatContextLength))
        case "input":
            price(micro: model.inputPriceMicroPerMTok)
        case "output":
            price(micro: model.outputPriceMicroPerMTok)
        case "price": runPrice
        case "favorite": favoriteButton
        default: EmptyView()
        }
    }

    private var modelCell: some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(spacing: theme.space.s6) {
                Text(verbatim: model.displayName)
                    .font(SettingsFont.rowTitle)
                    .foregroundColor(theme.text.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if isEncrypted {
                    EncryptedChatBadge()
                        .fixedSize()
                }
                if kind == .chat, model.isVLM {
                    StatusChip(L("Image input"), tone: .neutral, icon: "photo")
                        .fixedSize()
                }
                if kind == .video, let category = CloudModelCategory.displayCategory(for: model) {
                    CloudCategoryTag(category: category)
                        .fixedSize()
                }
                if isSelected {
                    StatusChip(L("In use"), tone: .accent, icon: "checkmark")
                        .fixedSize()
                }
            }
            if let provider = model.mediaModel?.providerName, !provider.isEmpty {
                Text(verbatim: provider)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                    .lineLimit(1)
            }
        }
        .help(model.tokenPriceHelp.map { model.displayName + "\n" + $0 } ?? model.displayName)
    }

    @ViewBuilder
    private func metric(_ value: String?) -> some View {
        if let value {
            Text(verbatim: value)
                .font(SettingsFont.caption.monospacedDigit())
                .foregroundColor(theme.text.secondary)
                .lineLimit(1)
        } else {
            placeholder
        }
    }

    @ViewBuilder
    private func price(micro: Int64?) -> some View {
        if let micro {
            priceStack(
                credits: OsaurusRouter.formatCreditsPerMTok(micro: micro, compact: false),
                dollars: OsaurusRouter.formatUSDPerMTok(micro: micro))
        } else {
            placeholder
        }
    }

    @ViewBuilder
    private var runPrice: some View {
        if let minimum = model.mediaModel?.pricing?.minimumUSD, minimum.isFinite, minimum >= 0 {
            let credits = OsaurusRouter.formatUSDAsCredits(minimum)
            let dollars = OsaurusRouter.formatUSDEquivalent(minimum)
            priceStack(
                credits: String(localized: "From \(credits)", bundle: .module),
                dollars: String(localized: "From \(dollars)", bundle: .module))
        } else {
            placeholder
        }
    }

    private func priceStack(credits: String, dollars: String) -> some View {
        VStack(alignment: .trailing, spacing: theme.space.s2) {
            Text(verbatim: credits)
                .font(SettingsFont.caption.monospacedDigit())
                .foregroundColor(theme.text.primary)
            Text(verbatim: dollars)
                .font(SettingsFont.rowDescription.monospacedDigit())
                .foregroundColor(theme.text.tertiary)
        }
        .lineLimit(1)
    }

    private var placeholder: some View {
        Text(verbatim: "—")
            .font(SettingsFont.caption)
            .foregroundColor(theme.text.tertiary)
            .accessibilityLabel(Text("Unknown", bundle: .module))
    }

    private var favoriteButton: some View {
        Button(action: onToggleFavorite) {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .glyphSize(.caption, weight: .medium)
                .foregroundStyle(isFavorite ? theme.text.link : theme.text.tertiary)
                .frame(width: theme.space.s24, height: theme.space.s24)
                .contentShape(Rectangle())
        }
        .buttonStyle(ModelFavoriteButtonStyle())
        .accessibilityLabel(
            isFavorite
                ? Text("Remove \(model.displayName) from favorites", bundle: .module)
                : Text("Add \(model.displayName) to favorites", bundle: .module)
        )
        .accessibilityValue(isFavorite ? L("Saved") : L("Not saved"))
        .help(isFavorite ? L("Remove from favorites") : L("Add to favorites"))
    }
}
