import SwiftUI

@MainActor
private final class LXArtistDetailViewModel: ObservableObject {
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var errorMessage: String?

    func load(source: LXCatalogPlatform, artistName: String, artistID: String? = nil) async {
        guard !isLoading else { return }
        isLoading = true
        hasLoaded = false
        errorMessage = nil
        defer {
            isLoading = false
            hasLoaded = true
        }

        // 汽水收藏的歌手带 ID：直接读原生歌手歌曲，比按名字搜索更准。
        if source == .sd, let artistID, !artistID.isEmpty,
           let native = try? await QishuiCatalogService.artistTracks(id: artistID, limit: 100),
           !native.isEmpty {
            tracks = native
            return
        }
        do {
            let results = try await LXCatalogService.search(artistName, platform: source, limit: 100)
            let target = Self.normalized(artistName)
            let exactMatches = results.filter { track in
                track.artists.contains { artist in
                    let value = Self.normalized(artist.name)
                    return value == target || value.contains(target) || target.contains(value)
                }
            }
            if !exactMatches.isEmpty {
                tracks = exactMatches
            } else {
                // QQ/KuGou/Kuwo sometimes return artist aliases or omit the
                // artist field on part of a valid result. Keeping the
                // provider-ranked response is preferable to a blank artist
                // page, and it still stays inside the selected source.
                let relevantMatches = results.filter { track in
                    let searchable = Self.normalized("\(track.name) \(track.artistNames)")
                    return !target.isEmpty && searchable.contains(target)
                }
                tracks = relevantMatches.isEmpty ? results : relevantMatches
            }
        } catch {
            tracks = []
            errorMessage = "暂时无法读取该音源的歌手歌曲"
        }
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { !$0.isWhitespace }
    }
}

/// Source-native artist results. Unlike the NetEase artist page, this view
/// keeps the selected LX catalogue attached to both search and playback.
struct LXArtistDetailView: View {
    let source: LXCatalogPlatform
    let artistName: String
    let avatarURL: String?
    /// 汽水收藏歌手带平台 ID；为空时退回按名字搜索。
    var artistID: String? = nil

    @StateObject private var model = LXArtistDetailViewModel()
    @EnvironmentObject private var player: PlayerService

    @State private var headerHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                artistHeader

                if model.isLoading && !model.hasLoaded {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 280)
                } else if let errorMessage = model.errorMessage, model.tracks.isEmpty {
                    ErrorStateView(message: errorMessage) {
                        Task { await model.load(source: source, artistName: artistName, artistID: artistID) }
                    }
                    .frame(minHeight: 280)
                } else if model.tracks.isEmpty {
                    EmptyStateView(icon: "person.crop.circle", title: "该音源没有返回此歌手的歌曲")
                        .frame(minHeight: 280)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("热门歌曲")
                                .font(.headline)
                            Text("\(model.tracks.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                player.play(tracks: model.tracks, source: .none)
                            } label: {
                                Label("播放全部", systemImage: "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 36)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 16)

                        TrackListView(tracks: model.tracks)
                            .padding(.horizontal, 6)
                            .padding(.bottom, 10)
                    }
                    .detailContentCard()
                    .padding(.horizontal, 12)
                }

                PlayerClearanceSpacer()
            }
            .padding(.bottom, Theme.Layout.contentInset)
        }
        .background(alignment: .top) {
            DetailArtworkBackground(
                url: avatarURL.flatMap { URL(string: $0) },
                headerHeight: headerHeight,
                viewportHeight: geometry.size.height,
                topInset: geometry.safeAreaInsets.top
            )
        }
        .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        }
        .navigationTitle(artistName)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(source.rawValue)-\(artistID ?? artistName)") {
            await model.load(source: source, artistName: artistName, artistID: artistID)
        }
    }

    private var artistHeader: some View {
        VStack(spacing: 0) {
            ZStack {
                LinearGradient(colors: [
                    Color(red: 0.20, green: 0.25, blue: 0.29),
                    Color.black.opacity(0.28)
                ], startPoint: .top, endPoint: .bottom)

                Image(systemName: "music.note")
                    .font(.system(size: 64, weight: .light))
                    .foregroundColor(.white.opacity(0.65))

                CachedAsyncImage(url: avatarURL?.resizedImageURL(1024), animated: false) {
                    Color.clear
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(Color.black.opacity(0.12))
                .mask {
                    LinearGradient(stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: 0.62),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
            }
            .frame(height: 400)
            .frame(maxWidth: 820)
            .clipped()

            VStack(spacing: 8) {
                Text(artistName)
                    .font(.system(size: 28, weight: .bold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(source.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.72))
                if !model.tracks.isEmpty {
                    Text("\(model.tracks.count) 首歌曲")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.64))
                }

                Button {
                    player.play(tracks: model.tracks, source: .none)
                } label: {
                    Label("播放热门", systemImage: "play.fill")
                        .detailPlayPill(expanded: false)
                }
                .buttonStyle(.pressable)
                .disabled(model.tracks.isEmpty)
                .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: 620)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background {
            GeometryReader { header in
                Color.clear.preference(key: DetailHeaderHeightKey.self, value: header.size.height)
            }
        }
    }
}
