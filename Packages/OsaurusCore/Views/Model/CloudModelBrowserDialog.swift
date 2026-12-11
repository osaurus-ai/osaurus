//
//  CloudModelBrowserDialog.swift
//  osaurus
//
//  The live Osaurus Cloud catalog. Favorites use the same store as the
//  compact chat picker; choosing a model dismisses this dialog.
//

import AppKit
import SwiftUI

private enum CloudBrowserFocus: Hashable {
    case close
    case search
    case model(String)
    case favorite(String)
}

struct CloudModelBrowserDialog: View {
    let options: [ModelPickerItem]
    @Binding var selectedModel: String?
    let onDismiss: () -> Void
    let onManageCloud: () -> Void

    @Environment(\.theme) private var theme
    @ObservedObject private var providerManager = RemoteProviderManager.shared
    @ObservedObject private var favoritesStore = FavoriteModelsStore.shared
    @State private var searchText = ""
    @State private var contextFilter: ModelPickerContextFilter = .any
    @State private var categoryFilter: CloudModelCategory = .all
    @State private var sortOrder: ModelPickerSortOrder = .default
    @State private var isRefreshing = false
    @State private var refreshFailed = false
    @State private var keyboardNavigation = false
    @FocusState private var focusedControl: CloudBrowserFocus?

    private var providerState: RemoteProviderState? {
        providerManager.providerStates[RemoteProviderManager.osaurusRouterProviderId]
    }

    @AppStorage(OsaurusRouter.encryptedChatDefaultsKey) private var encryptedChatEnabled = OsaurusRouter.encryptedChatDefault

    private var catalog: [ModelPickerItem] {
        options.filter { item in
            guard case .remote(_, let providerID) = item.source else { return false }
            return providerID == RemoteProviderManager.osaurusRouterProviderId && item.isMLXFormat
        }
    }

    var body: some View {
        // Derive one snapshot per dialog update, not once per consumer.
        // Row hover is owned by the leaf row and never invalidates this work.
        let catalog = catalog
        let categories = CloudModelCategory.available(in: catalog)
        let groups = ChatModelPickerProvider.cloudGroups(
            catalog
                .filter { $0.matches(searchQuery: searchText) }
                .filteredByContext(contextFilter)
                .filter(categoryFilter.includes),
            order: sortOrder,
            encryptedChatEnabled: encryptedChatEnabled
        )
        let results = groups.encrypted + groups.others
        let canBrowse = providerManager.isOsaurusRouterEnabled && !providerManager.isOffline && !catalog.isEmpty

        VStack(spacing: theme.space.s0) {
            header
            if canBrowse {
                searchAndFilters(categories: categories)
                if refreshFailed {
                    Text("Couldn't refresh. Showing the last available catalog.", bundle: .module)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, theme.space.s16)
                        .padding(.bottom, theme.space.s12)
                }
                Divider()
                if results.isEmpty {
                    searchEmptyState
                } else {
                    modelList(encrypted: groups.encrypted, others: groups.others)
                }
            } else {
                catalogStatus
            }
            Divider()
            footer(canBrowse: canBrowse, resultCount: results.count)
        }
        .frame(minWidth: 540, idealWidth: 640, maxWidth: 760, minHeight: 440, idealHeight: 600, maxHeight: 720)
        .background(theme.surface.canvas)
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onExitCommand(perform: onDismiss)
        // Start in the dialog chrome instead of automatically editing search.
        .defaultFocus($focusedControl, .close, priority: .userInitiated)
        .onAppear {
            keyboardNavigation = NSApp.currentEvent?.type == .keyDown
        }
        .onKeyPress(phases: .down) { _ in
            keyboardNavigation = true
            return .ignored
        }
        .task {
            // Opening the compact picker already refreshes connected providers
            // and publishes its catalog. Do not repeat that work during this
            // sheet's entrance; fetch here only when there is nothing to show.
            if catalog.isEmpty { await refreshCatalog() }
        }
        .onChange(of: categories) { _, available in
            if !available.contains(categoryFilter) { categoryFilter = .all }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: theme.space.s16) {
            VStack(alignment: .leading, spacing: theme.space.s6) {
                Text("Osaurus Cloud", bundle: .module)
                    .textStyle(.heading)
                    .foregroundStyle(theme.text.primary)
                    .accessibilityAddTraits(.isHeader)
                MarkdownLinkText(
                    markdown: L("Neither Osaurus nor the model provider can read chats with Encrypted models.") + " "
                        + OsaurusWebLinks.cloudEncryptionMarkdown,
                    textColor: theme.text.tertiary
                )
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cloud-browser-encryption-note")
            }
            Spacer(minLength: 8)
            SettingsIconButton("xmark", help: "Close", action: onDismiss)
            .accessibilityLabel(Text("Close", bundle: .module))
            .help(L("Close"))
            .focusable()
            .focused($focusedControl, equals: .close)
            .focusEffectDisabled(!keyboardNavigation)
            .keyboardShortcut(.cancelAction)
        }
        .padding(theme.space.s16)
    }

    private func filterPicker<Content: View>(_ label: LocalizedStringKey, @ViewBuilder picker: () -> Content) -> some View {
        HStack(spacing: theme.space.s8) {
            Text(label, bundle: .module)
                .textStyle(.caption)
                .foregroundColor(theme.text.secondary)
            picker()
                .accessibilityLabel(Text(label, bundle: .module))
        }
    }

    private func searchAndFilters(categories: [CloudModelCategory]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            SearchField(text: $searchText, placeholder: "Search model name or provider", fillsAvailableWidth: true)
                .accessibilityLabel(Text("Search model name or provider", bundle: .module))
                .focused($focusedControl, equals: .search)
            HStack(spacing: theme.space.s16) {
                filterPicker("Category") {
                    SettingsMenuPicker(selection: $categoryFilter) {
                        ForEach(categories) { category in
                            Text(LocalizedStringKey(category.label), bundle: .module).tag(category)
                        }
                    }
                }
                filterPicker("Context") {
                    SettingsMenuPicker(selection: $contextFilter) {
                        ForEach(ModelPickerContextFilter.allCases) { filter in
                            Text(LocalizedStringKey(filter.label), bundle: .module).tag(filter)
                        }
                    }
                }
                filterPicker("Sort") {
                    SettingsMenuPicker(selection: $sortOrder) {
                        Text("Name", bundle: .module).tag(ModelPickerSortOrder.default)
                        Text("Cheapest first", bundle: .module).tag(ModelPickerSortOrder.priceLowToHigh)
                        Text("Highest first", bundle: .module).tag(ModelPickerSortOrder.priceHighToLow)
                    }
                }
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.top, theme.space.s16)
        .padding(.bottom, theme.space.s24)
    }

    private func modelList(encrypted: [ModelPickerItem], others: [ModelPickerItem]) -> some View {
        let results = encrypted + others
        return ScrollViewReader { proxy in
            // Selection is an explicit button action. Native List selection would
            // paint an accent background and conflate arrow navigation with activation.
            List {
                if !encrypted.isEmpty {
                    Section {
                        modelRows(encrypted, isEncrypted: true)
                    } header: {
                        groupHeader(EncryptedChatCopy.badge, icon: "lock.fill")
                            .accessibilityIdentifier("cloud-browser-encrypted-group")
                    }
                }
                if !others.isEmpty {
                    Section {
                        modelRows(others, isEncrypted: false)
                    } header: {
                        if !encrypted.isEmpty {
                            groupHeader(LCached("Other models"), icon: nil)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .accessibilityLabel(Text("Cloud models", bundle: .module))
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                moveModelFocus(by: press.key == .downArrow ? 1 : -1, results: results, proxy: proxy)
            }
        }
    }

    private func modelRows(_ models: [ModelPickerItem], isEncrypted: Bool) -> some View {
        ForEach(models) { model in
            CloudModelBrowserRow(
                model: model,
                isSelected: selectedModel == model.id,
                isFavorite: favoritesStore.isFavorite(model.favoriteKey),
                isEncrypted: isEncrypted,
                keyboardNavigation: keyboardNavigation,
                focusedControl: $focusedControl,
                onSelect: { selectModel(model) },
                onToggleFavorite: { favoritesStore.toggle(model.favoriteKey) }
            )
            // ForEach supplies stable identity for scrolling. An extra .id
            // forces List to resolve every row up front on macOS.
            .listRowBackground(Color.clear)
        }
    }

    private func groupHeader(_ title: String, icon: String?) -> some View {
        HStack(spacing: theme.space.s4) {
            if let icon {
                Image(systemName: icon)
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.status.success.foreground)
                    .accessibilityHidden(true)
            }
            Text(verbatim: title)
                .textStyle(.caption, weight: 600)
                .foregroundStyle(theme.text.secondary)
        }
        .accessibilityAddTraits(.isHeader)
    }

    private func selectModel(_ model: ModelPickerItem) {
        selectedModel = model.id
        onDismiss()
    }

    private func moveModelFocus(by offset: Int, results: [ModelPickerItem], proxy: ScrollViewProxy) -> KeyPress.Result {
        let currentID: String
        switch focusedControl {
        case .model(let id), .favorite(let id): currentID = id
        default: return .ignored
        }
        guard let index = results.firstIndex(where: { $0.id == currentID }) else { return .ignored }
        let nextIndex = min(max(index + offset, 0), results.count - 1)
        let nextID = results[nextIndex].id
        keyboardNavigation = true
        proxy.scrollTo(nextID)
        // A newly revealed List row must exist before receiving keyboard focus.
        DispatchQueue.main.async {
            focusedControl = .model(nextID)
        }
        return .handled
    }

    private var searchEmptyState: some View {
        VStack(spacing: theme.space.s12) {
            Text("No models match", bundle: .module)
                .textStyle(.body, weight: 600)
            Text("Try another search or clear your filters.", bundle: .module)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
            Button {
                searchText = ""
                contextFilter = .any
                categoryFilter = .all
                focusedControl = .search
            } label: {
                Text("Clear search and filters", bundle: .module)
            }
            .assignedSettingsButtonStyle(.secondary)
        }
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
                .textStyle(.body, weight: 600)
                .foregroundStyle(theme.text.primary)
            Text(detail, bundle: .module)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var retryButton: some View {
        Button {
            Task { await refreshCatalog() }
        } label: {
            Text("Try again", bundle: .module)
        }
        .assignedSettingsButtonStyle(.secondary)
    }

    private func footer(canBrowse: Bool, resultCount: Int) -> some View {
        HStack(spacing: theme.space.s16) {
            Button(action: onManageCloud) {
                Text("Manage Credits", bundle: .module)
            }
            .assignedSettingsButtonStyle(.secondary, size: .compact)
            .focusable()
            Spacer()
            if canBrowse {
                Group {
                    if resultCount == 1 {
                        Text("1 model", bundle: .module)
                    } else {
                        Text("\(resultCount) models", bundle: .module)
                    }
                }
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .monospacedDigit()
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s16)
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

/// Keeps pointer movement local to the visible row, so scrolling through the
/// catalog does not rerun the dialog's filters or reconstruct sibling rows.
private struct CloudModelBrowserRow: View {
    let model: ModelPickerItem
    let isSelected: Bool
    let isFavorite: Bool
    let isEncrypted: Bool
    let keyboardNavigation: Bool
    var focusedControl: FocusState<CloudBrowserFocus?>.Binding
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void

    @Environment(\.theme) private var theme
    @State private var isHovered = false

    var body: some View {
        let favoriteActionLabel =
            isFavorite
            ? Text("Remove \(model.displayName) from favorites", bundle: .module)
            : Text("Add \(model.displayName) to favorites", bundle: .module)
        return HStack(alignment: .center, spacing: theme.space.s0) {
            Button {
                onSelect()
            } label: {
                modelRowLabel(model, isSelected: isSelected)
                    // Include the breathing room in the model's click target.
                    .padding(.trailing, theme.space.s12)
                    .padding(.top, theme.space.s12)
                    .padding(.bottom, theme.space.s12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused(focusedControl, equals: .model(model.id))
            .focusEffectDisabled(!keyboardNavigation)
            .onKeyPress(keys: [.return, .space]) { _ in
                onSelect()
                return .handled
            }
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            Button {
                onToggleFavorite()
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .glyphSize(.body, weight: .medium)
                    .foregroundStyle(isFavorite ? theme.text.link : theme.text.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ModelFavoriteButtonStyle())
            .focusable()
            .focused(focusedControl, equals: .favorite(model.id))
            .focusEffectDisabled(!keyboardNavigation)
            .onKeyPress(keys: [.return, .space]) { _ in
                onToggleFavorite()
                return .handled
            }
            .accessibilityLabel(favoriteActionLabel)
            .accessibilityValue(isFavorite ? L("Saved") : L("Not saved"))
            .help(isFavorite ? L("Remove from favorites") : L("Add to favorites"))
        }
        .settingsChrome(isSelected || isHovered ? .hover : nil)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        // Keep separators at the row edge instead of an inner media or vision Label.
        .alignmentGuide(.listRowSeparatorLeading) { dimensions in
            dimensions[.leading]
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.displayName)
        .accessibilityAction(named: favoriteActionLabel) {
            onToggleFavorite()
        }
    }

    private func modelRowLabel(_ model: ModelPickerItem, isSelected: Bool) -> some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: "checkmark")
                .glyphSize(.caption, weight: .semibold)
                .frame(width: 16)
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s4) {
                HStack(spacing: theme.space.s8) {
                    Text(model.displayName)
                        .textStyle(.body, weight: 500)
                        .lineLimit(1)
                    if isEncrypted {
                        EncryptedChatBadge()
                            .pickerHoverCard { EncryptedChatExplainerCard() }
                    }
                    if let category = CloudModelCategory.displayCategory(for: model) {
                        CloudCategoryTag(category: category)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                if let price = modelPrice(model) {
                    Text(verbatim: price)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.tertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(model.displayName)
        }
        .foregroundStyle(theme.text.primary)
    }

    /// Token-priced models show their rates and context; media models their
    /// minimum price per run.
    private func modelPrice(_ model: ModelPickerItem) -> String? {
        if let rates = model.tokenPriceDetail {
            var parts = [LCachedFormat("%@ credits per 1M tokens", rates)]
            if let context = model.contextLength.flatMap(OsaurusRouterModel.formatContextLength) {
                parts.append(LCachedFormat("%@ context", context))
            }
            return parts.joined(separator: " · ")
        }
        guard let minimum = model.mediaModel?.pricing?.minimumUSD,
            minimum.isFinite, minimum >= 0
        else { return nil }
        let price = OsaurusRouter.formatUSDAsCredits(minimum)
        return String(localized: "From \(price)", bundle: .module)
    }

}

