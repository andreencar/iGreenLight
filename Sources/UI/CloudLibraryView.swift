import SwiftUI

struct CloudLibraryView: View {
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var library: LibraryModel
    @Environment(\.startStream) private var startStream
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var heightClass
    /// A phone on its side has no title bar, so the search field scrolls with the games instead.
    private var short: Bool { heightClass == .compact }
    @State private var search = ""
    @ObservedObject private var nav = PadNavigator.shared
    @FocusState private var searching: Bool

    private var filtered: [CloudTitle] {
        search.isEmpty ? library.cloudTitles : library.cloudTitles.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        // Not a Group: its modifiers go to whichever branch is showing, so every change between loading, error and
        // content would cancel `.task` and start the load again, without end.
        ZStack {
            if !auth.hasXCloud {
                ContentUnavailableView("Cloud Gaming unavailable", systemImage: "cloud.slash",
                                       description: Text("Check your Game Pass subscription and region."))
            } else if library.loadingCloud && library.cloudTitles.isEmpty {
                ProgressView("Loading library…")
            } else if let error = library.cloudError {
                ContentUnavailableView("Couldn’t load library", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if library.cloudTitles.isEmpty {
                ContentUnavailableView("No games available", systemImage: "gamecontroller")
            } else if short {
                games
            } else {
                games.searchable(text: $search, prompt: "Search games").searchFocused($searching)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            if !short {
                LibraryRefresh(id: "cloud-refresh", loading: library.loadingCloud) {
                    Task { await library.loadCloud(auth) }
                }
            }
        }
        .task { if library.cloudTitles.isEmpty { await library.loadCloud(auth) } }
        // X on the controller puts the cursor in the search field, which the D-pad can't reach in the toolbar.
        .onAppear { PadNavigator.shared.onSearch = { searching = true } }
        .onDisappear { PadNavigator.shared.onSearch = nil }
    }

    @ViewBuilder private var games: some View {
        let compact = sizeClass == .compact
        let titles = filtered
        if titles.isEmpty && !short {
            ContentUnavailableView.search(text: search)
        } else {
            PadScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if short { searchField }
                    if titles.isEmpty { ContentUnavailableView.search(text: search) }
                    if search.isEmpty && !library.recentTitles.isEmpty {
                        Text("Jump back in").font(.title2.bold())
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 16) {
                                ForEach(library.recentTitles) { title in
                                    tile(title, prefix: "recent").frame(width: compact ? 148 : 178)
                                }
                            }
                            .padding(6)
                        }
                        .padding(-6)
                        Text("All games").font(.title2.bold()).padding(.top, 8)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 128 : 142), spacing: 16, alignment: .top)], spacing: 22) {
                        ForEach(titles) { title in tile(title, prefix: "title") }
                    }
                }
                .padding(compact ? 16 : 26)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search games", text: $search).textFieldStyle(.plain).autocorrectionDisabled()
                .focused($searching)
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(Xbox.surfaceRaised, in: Capsule())
        .frame(maxWidth: 420)
        .xboxFocus(nav.isFocused("cloud-search"), corner: 20, scale: 1)
        .padFocusable("cloud-search") { searching = true }
    }

    private func tile(_ title: CloudTitle, prefix: String) -> some View {
        PadButton(id: "\(prefix)-\(title.id)", priority: 1, corner: 16) {
            startStream(StreamTarget(kind: .cloud, id: title.id, name: title.name))
        } label: { _ in
            VStack(alignment: .leading, spacing: 9) {
                Color.clear.aspectRatio(1, contentMode: .fit)
                    .overlay {
                        AsyncImage(url: title.imageURL) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            GameCoverPlaceholder(id: title.id)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.10), radius: 5, y: 3)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title.name).font(.headline).multilineTextAlignment(.leading).lineLimit(2)
                    if title.supportsMKB {
                        Image(systemName: "keyboard").foregroundStyle(.secondary)
                            .accessibilityLabel("Mouse and keyboard supported")
                    }
                }
                if let publisher = title.publisher, !publisher.isEmpty {
                    Text(publisher).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).padding(.top, -6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Keep a title recognisable while its artwork loads or when the catalogue has no cover.
private struct GameCoverPlaceholder: View {
    let id: String

    var body: some View {
        let seed = id.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
        let hue = Double((seed * 137) % 360) / 360
        let light = Color(hue: hue, saturation: 0.62, brightness: 0.95)
        let shade = Color(hue: (hue + 0.15).truncatingRemainder(dividingBy: 1), saturation: 0.78, brightness: 0.54)
        let center = SIMD2<Float>(0.22 + Float(seed % 5) * 0.14, 0.28 + Float(seed % 4) * 0.13)
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], center, [1, 0.5],
            [0, 1], [0.5, 1], [1, 1]
        ], colors: [shade, .black, shade, light, shade, .black, .black, light, shade])
        .overlay {
            Image(systemName: "gamecontroller.fill").font(.largeTitle)
                .foregroundStyle(.white.opacity(0.82))
        }
        .accessibilityHidden(true)
    }
}
