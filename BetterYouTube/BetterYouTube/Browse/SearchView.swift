import SwiftUI

/// Search, in the system's own search field: along the bottom on a phone, where the search tab
/// turns into it, under the title on an iPad, and in the window's toolbar on a Mac. Opening the tab
/// raises the keyboard and shows recent searches — nothing is fetched until you ask.
///
/// The field takes the whole screen here, as one view rather than a group of them: put on a
/// group, the field is put on each of its branches — the recent searches, the spinner, the
/// results — and changing branch took the field, and the keyboard with it, off the screen.
struct SearchView: View {
    /// Owned by the root view, which runs searches from links and Siri.
    @ObservedObject var viewModel: SearchViewModel
    let isFieldFocused: FocusState<Bool>.Binding
    /// Where the field goes, which depends on the tabs around it. See `SearchStack`.
    var fieldPlacement: SearchFieldPlacement = .searchTab

    var body: some View {
        SearchScreen(viewModel: viewModel, isFieldFocused: isFieldFocused)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.appBackground)
            .navigationTitle("Search")
            .inlineNavigationBar()
            .searchField(viewModel, placement: fieldPlacement)
            // The system takes the navigation bar away while the field is in use, which is all the
            // time here: the filters went with it, and on an iPad so did the tabs.
            .searchPresentationToolbarBehavior(.avoidHidingContent)
            .searchFocused(isFieldFocused)
            // A search on its way — submitted, a suggestion or a recent search tapped, a filter
            // changed — puts the keyboard away, so the results it brings are not hidden behind it.
            // So does a link being opened.
            .onChange(of: viewModel.submissions) { isFieldFocused.wrappedValue = false }
            // A channel from the results comes with its title, and one from a pasted link without:
            // the page loads the rest rather than showing an empty header.
            .navigationDestination(for: Channel.self) { channel in
                ChannelView(channelId: channel.id, initialChannel: channel.title.isEmpty ? nil : channel)
            }
            .navigationDestination(for: Playlist.self) { PlaylistDetailView(playlist: $0) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) { filtersMenu }
            }
            .alert("Couldn't Open Link", isPresented: Binding(
                get: { viewModel.linkError != nil },
                set: { if !$0 { viewModel.linkError = nil } }
            )) {
                Button("OK", role: .cancel) { viewModel.linkError = nil }
            } message: {
                Text(viewModel.linkError ?? "")
            }
            .onAppear {
                // Ready to type on arrival — unless there is a search to show: results to come back
                // to, or one already on its way from Siri, Shortcuts or a link, which the keyboard
                // and its suggestions would only cover.
                if viewModel.isReadyToType { isFieldFocused.wrappedValue = true }
            }
    }

    // MARK: Filters

    /// YouTube's filter sheet, as the menu a toolbar holds: each picker is a submenu showing its
    /// current choice. They are part of the search itself, so a narrowed one costs no more than any
    /// other.
    private var filtersMenu: some View {
        Menu {
            Picker(selection: $viewModel.filters.order) {
                ForEach(SearchFilters.Order.allCases) { Text($0.title).tag($0) }
            } label: {
                Label("Sort By", systemImage: "arrow.up.arrow.down")
            }
            .pickerStyle(.menu)

            Picker(selection: $viewModel.filters.duration) {
                ForEach(SearchFilters.Duration.allCases) { Text($0.title).tag($0) }
            } label: {
                Label("Duration", systemImage: "timer")
            }
            .pickerStyle(.menu)

            Picker(selection: $viewModel.filters.uploadDate) {
                ForEach(SearchFilters.UploadDate.allCases) { Text($0.title).tag($0) }
            } label: {
                Label("Upload Date", systemImage: "calendar")
            }
            .pickerStyle(.menu)

            if !viewModel.filters.isDefault {
                Divider()
                Button("Reset Filters", systemImage: "arrow.counterclockwise") {
                    viewModel.filters = SearchFilters()
                }
            }
        } label: {
            Label(
                "Filters",
                systemImage: viewModel.filters.isDefault
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
    }
}

// MARK: - The screen

/// What Search shows under its field: what the search is doing, the results it brought, or the
/// searches you made before.
private struct SearchScreen: View {
    @ObservedObject var viewModel: SearchViewModel
    let isFieldFocused: FocusState<Bool>.Binding
    private var player: PlayerManager { .shared }
    @EnvironmentObject private var recents: RecentSearchStore

    /// One shape of the screen at a time, so that moving from one to the next can be a
    /// transition rather than one page gone and another there on the next frame.
    private enum Phase: Equatable {
        case searching, failed, noResults, recents, results
    }

    private var phase: Phase {
        if !viewModel.results.isEmpty { return .results }
        if viewModel.isSearching || viewModel.isOpeningLink { return .searching }
        if viewModel.errorMessage != nil { return .failed }
        return viewModel.hasSearched ? .noResults : .recents
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The whole page rather than its two lists: the spinner between them was on white, and
            // every search flashed.
            .warmPage()
            .animation(.easeOut(duration: 0.2), value: phase)
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .searching:
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
        case .failed:
            ContentUnavailableView {
                Label("Search Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(viewModel.errorMessage ?? "")
            } actions: {
                Button("Try Again") { viewModel.runAgain() }
            }
            .transition(.opacity)
        case .noResults:
            // The filters stay on from one search to the next, and can be all there is to blame.
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                if viewModel.filters.isDefault {
                    Text("Try a different search term.")
                } else {
                    Text("Try a different search term, or search without the filters.")
                }
            } actions: {
                if !viewModel.filters.isDefault {
                    Button("Reset Filters") { viewModel.filters = SearchFilters() }
                }
            }
            .transition(.opacity)
        case .recents:
            recentSearches
                .transition(.opacity)
        case .results:
            results
                .transition(.opacity)
        }
    }

    // MARK: Recents

    private var recentSearches: some View {
        Group {
            if recents.terms.isEmpty {
                ContentUnavailableView(
                    "Search YouTube",
                    systemImage: "magnifyingglass",
                    description: Text("Look for videos and channels, or paste a YouTube link to open it. Your recent searches will show up here.")
                )
            } else {
                List {
                    Section {
                        ForEach(recents.terms, id: \.self) { term in
                            // Two buttons side by side rather than one inside the other: nested,
                            // a tap on the arrow could run the search — one of the day's hundred —
                            // instead of putting the text back in the field. A plain style is what
                            // lets each keep its own part of a list row.
                            HStack(spacing: 12) {
                                Button {
                                    viewModel.search(term: term)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundStyle(.secondary)
                                        Text(term)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: 0)
                                    }
                                    // As tall as the arrow, so that the whole row answers a tap.
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }

                                Button {
                                    viewModel.putInField(term)
                                    isFieldFocused.wrappedValue = true
                                } label: {
                                    Image(systemName: "arrow.up.left")
                                        .font(.footnote)
                                        .foregroundStyle(.tertiary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel(Text("Edit “\(term)”"))
                            }
                            .buttonStyle(.plain)
                            .swipeActions {
                                Button(role: .destructive) {
                                    recents.remove(term)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("Recent Searches")
                            Spacer()
                            Button("Clear") { recents.clear() }
                                .font(.caption.weight(.semibold))
                                .textCase(nil)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
                .minimizesPlayerBarOnScroll()
            }
        }
    }

    // MARK: Results

    /// A further page is another of the day's hundred searches, so it is asked for, not scrolled
    /// into.
    private var moreResults: some View {
        VStack(spacing: 8) {
            Button {
                Task { await viewModel.loadMore() }
            } label: {
                if viewModel.isLoadingMore {
                    ProgressView()
                } else {
                    Text("More Results")
                }
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isLoadingMore)

            if let error = viewModel.loadMoreError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                channelRows(viewModel.topChannels)

                if !viewModel.videos.isEmpty {
                    Text("Videos")
                        .font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 440), spacing: 18, alignment: .top)], spacing: 24) {
                        ForEach(viewModel.videos) { video in
                            FeedVideoCard(video: video, avatarURL: viewModel.avatars[video.channelId], onPlay: {
                                player.play(video, upNext: viewModel.videos.after(video))
                            })
                            .videoContextMenu(video)
                        }
                    }
                }

                channelRows(viewModel.otherChannels)

                if viewModel.canLoadMore {
                    moreResults
                }
            }
            .padding(Theme.Spacing.gutter)
        }
        // Each search starts from the top of its results, wherever the last one was left.
        .id(viewModel.searchID)
        .scrollDismissesKeyboard(.immediately)
        .minimizesPlayerBarOnScroll()
    }

    @ViewBuilder
    private func channelRows(_ channels: [Channel]) -> some View {
        if !channels.isEmpty {
            Text("Channels")
                .font(.headline)
            ForEach(channels) { channel in
                NavigationLink(value: channel) {
                    ChannelRowView(channel: channel)
                        // The whole row opens the channel, not only its avatar and its name.
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - The field

extension View {
    /// Search's field, what it suggests and what its Search key does. On the Search screen itself:
    /// a phone's search tab turns into it along the bottom, and a Mac keeps it in the toolbar. On
    /// the tab view instead, the field spread to every tab, and stayed open over Home when a link
    /// moved there mid-search.
    func searchField(_ viewModel: SearchViewModel, placement: SearchFieldPlacement = .searchTab) -> some View {
        modifier(SearchField(viewModel: viewModel, placement: placement))
    }
}

private struct SearchField: ViewModifier {
    @ObservedObject var viewModel: SearchViewModel
    let placement: SearchFieldPlacement
    @EnvironmentObject private var recents: RecentSearchStore
    /// What the field holds. Kept here rather than in the model so that a key typed draws this
    /// and nothing else: announced by the model instead, each character drew the screen again,
    /// results and all, laid the list out again under the reader's eyes, and handed the field a
    /// text that had moved on without it.
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .searchable(text: $text, placement: placement, prompt: "Search or paste a YouTube link")
            .searchSuggestions { suggestions }
            .onSubmit(of: .search) { viewModel.submitOrOpen(text) }
            // Put there by the model rather than typed: a recent search to edit, one asked for by
            // Siri or a link, or an emptied field.
            .onChange(of: viewModel.fieldText) { _, put in text = put.text }
            // Typed by the reader. The model hears it to suggest from and to have the text its
            // Search key runs, and announces nothing of its own until what it suggests changes.
            .onChange(of: text) { _, typed in viewModel.typed(typed) }
            // A field drawn anew — the search tab switched, the demo begun — starts from the text
            // the model kept, which is what was typed or last put there.
            .onAppear { if text != viewModel.query { text = viewModel.query } }
    }

    /// What the field offers while you type: the link you pasted, ready to open, or the recent
    /// searches that match followed by YouTube's own suggestions.
    @ViewBuilder
    private var suggestions: some View {
        if viewModel.link(for: text) != nil {
            Button {
                viewModel.submitOrOpen(text)
            } label: {
                Label("Open Link", systemImage: "arrow.up.forward.app")
            }
        } else {
            ForEach(viewModel.suggestions(for: text, recents: recents.terms)) { suggestion in
                Button {
                    // In the field at once, rather than when the model's copy reaches it: a Mac's
                    // Return key goes on to submit the field, which still held the letters typed,
                    // and those were searched for instead.
                    text = suggestion.text
                    viewModel.search(term: suggestion.text)
                } label: {
                    // Text in the primary colour and a grey symbol, as the system's own search
                    // suggestions are drawn — a tinted list reads as a list of links.
                    Label {
                        Text(suggestion.text)
                            #if os(macOS)
                            // Cut at the end of its line, as in any menu. Free to wrap, a title
                            // about as long as the line kept the list growing and shrinking until
                            // AppKit gave up, and the app quit.
                            .lineLimit(1)
                            #endif
                    } icon: {
                        Image(systemName: suggestion.isRecent ? "clock.arrow.circlepath" : "magnifyingglass")
                            .foregroundStyle(.secondary)
                    }
                }
                .tint(.primary)
            }
        }
    }
}

#Preview {
    @Previewable @FocusState var isFieldFocused: Bool
    NavigationStack { SearchView(viewModel: SearchViewModel(), isFieldFocused: $isFieldFocused) }
        .environmentObject(LibraryStore.shared)
        .environmentObject(WatchLaterStore.shared)
        .environmentObject(RecentSearchStore.shared)
        .environmentObject(DownloadStore.shared)
        .environmentObject(DownloadManager.shared)
        .environmentObject(DownloadSettings.shared)
        .environmentObject(PlayerManager.shared)
}

// MARK: - Filter names

extension SearchFilters.Order {
    var title: String {
        switch self {
        case .relevance: String(localized: "Relevance")
        case .date: String(localized: "Upload Date", comment: "Search sort order: newest first")
        case .viewCount: String(localized: "View Count")
        case .rating: String(localized: "Rating")
        }
    }
}

extension SearchFilters.Duration {
    var title: String {
        switch self {
        case .any: String(localized: "Any Length")
        case .short: String(localized: "Under 4 Minutes")
        case .medium: String(localized: "4–20 Minutes")
        case .long: String(localized: "Over 20 Minutes")
        }
    }
}

extension SearchFilters.UploadDate {
    var title: String {
        switch self {
        case .any: String(localized: "Any Time")
        case .today: String(localized: "Today")
        case .week: String(localized: "This Week")
        case .month: String(localized: "This Month")
        case .year: String(localized: "This Year")
        }
    }
}
