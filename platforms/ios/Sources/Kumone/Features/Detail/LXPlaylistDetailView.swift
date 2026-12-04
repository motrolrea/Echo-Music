import SwiftUI

@MainActor
final class LXPlaylistDetailViewModel: ObservableObject {
    @Published private(set) var detail: LXPlaylistDetail?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    func load(source: LXCatalogPlatform, playlistID: String, force: Bool = false) async {
        let cache = LXPlaylistDetailCache.shared
        if !force, let cached = cache.cached(source: source, id: playlistID) {
            detail = cached.detail
            errorMessage = nil
            if cache.isFresh(cached) {
                return
            }
        }

        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let loaded = try await LXCatalogService.playlistDetail(source: source, id: playlistID)
            detail = loaded
            cache.save(loaded)
        } catch {
            // Keep a stale but valid detail page usable if the provider has a
            // temporary outage or changes its response envelope.
            if detail == nil {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Detail page for an LX catalogue songlist. It never converts the ID to a
/// NetEase integer; the source and source-owned ID stay attached all the way
/// to the tracks and their User API resolver.
struct LXPlaylistDetailView: View {
    let source: LXCatalogPlatform
    let playlistID: String

    @StateObject private var model = LXPlaylistDetailViewModel()
    @StateObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService

    @State private var headerHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                if model.isLoading && model.detail == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 360)
                } else if let errorMessage = model.errorMessage, model.detail == nil {
                    ErrorStateView(message: errorMessage) {
                        Task { await model.load(source: source, playlistID: playlistID, force: true) }
                    }
                    .frame(minHeight: 360)
                } else if let detail = model.detail {
                    detailBody(detail, availableWidth: geometry.size.width)
                }
                PlayerClearanceSpacer()
            }
            .background(alignment: .top) {
                DetailArtworkBackground(
                    url: model.detail?.coverURL.flatMap { URL(string: $0) },
                    headerHeight: headerHeight,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
            }
            .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        }
        .navigationTitle(model.detail?.name ?? "歌单")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await model.load(source: source, playlistID: playlistID)
        }
    }

    private func detailBody(_ detail: LXPlaylistDetail, availableWidth: CGFloat) -> some View {
        return LazyVStack(alignment: .leading, spacing: 18) {
            VStack(spacing: 14) {
                DetailRecordWall(
                    coverURL: detail.coverURL?.resizedImageURL(512),
                    artworkURLs: DetailRecordWall.artworkURLs(detail.tracks.map { $0.album.picUrl })
                )

                VStack(spacing: 7) {
                    Text(detail.name)
                        .font(.system(size: 23, weight: .bold))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text([detail.source.displayName, detail.author].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if detail.trackCount > 0 {
                        Text("\(detail.tracks.count) / \(detail.trackCount) 首")
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.62))
                    }
                }
                .padding(.horizontal, 24)

                HStack(spacing: 16) {
                    Button {
                        player.play(tracks: detail.tracks.shuffled(), source: .none,
                                    context: .recents)
                    } label: {
                        Image(systemName: "shuffle")
                            .detailCircleSurface()
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("随机播放")

                    Button {
                        player.play(tracks: detail.tracks, source: .none,
                                    context: .recents)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text("播放")
                        }
                        .detailPlayPill()
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("播放全部 \(detail.tracks.count) 首")

                    favoriteButton(detail)
                }
                .frame(maxWidth: 430)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)

                if let description = detail.description, !description.isEmpty {
                    Text(description)
                        .font(.system(size: 11.5))
                        .foregroundColor(.white.opacity(0.68))
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
            .padding(.bottom, 8)
            .background {
                GeometryReader { header in
                    Color.clear.preference(key: DetailHeaderHeightKey.self, value: header.size.height)
                }
            }

            if detail.tracks.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "歌单暂无歌曲")
                    .frame(minHeight: 240)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("歌曲")
                            .font(.headline)
                        Text("\(detail.tracks.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)

                    TrackListView(tracks: detail.tracks)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 10)
                }
                .detailContentCard()
                .padding(.horizontal, 12)
            }
        }
        .frame(maxWidth: availableWidth > 0 ? min(780, availableWidth) : 780)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Layout.contentInset)
    }

    private func favoriteButton(_ detail: LXPlaylistDetail) -> some View {
        let isFavorite = favorites.contains(kind: .playlist,
                                             source: source.rawValue,
                                             providerID: detail.id)
        return Button {
            let added = favorites.toggle(
                kind: .playlist,
                source: source.rawValue,
                providerID: detail.id,
                name: detail.name,
                coverURL: detail.coverURL,
                subtitle: detail.author
            )
            ToastCenter.shared.show(added ? "已收藏歌单到本地" : "已取消本地歌单收藏")
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .detailCircleSurface()
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(isFavorite ? "取消本地歌单收藏" : "收藏歌单到本地")
    }
}
