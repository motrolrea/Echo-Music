import SwiftUI

@MainActor
final class PlaylistDetailViewModel: ObservableObject {
    let playlistID: Int
    @Published var detail: PlaylistDetail?
    @Published var tracks: [Track] = []
    @Published var privileges: [Int: TrackPrivilege] = [:]
    @Published var isLoading = true
    @Published var isLoadingMore = false
    @Published var errorMessage: String?
    @Published var filter = ""

    init(playlistID: Int) {
        self.playlistID = playlistID
    }

    var filteredTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.name.lowercased().contains(query)
                || $0.artistNames.lowercased().contains(query)
                || $0.album.name.lowercased().contains(query)
        }
    }

    func load() async {
        isLoading = tracks.isEmpty
        errorMessage = nil
        do {
            let response = try await NeteaseAPI.playlistDetail(id: playlistID)
            detail = response.playlist
            tracks = response.playlist.tracks
            merge(privileges: response.privileges)
            isLoading = false
            await loadRemainingTracks()
        } catch {
            isLoading = false
            if tracks.isEmpty { errorMessage = error.localizedDescription }
        }
    }

    private func loadRemainingTracks() async {
        guard let detail, tracks.count < detail.trackIds.count else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let remaining = detail.trackIds.map(\.id).dropFirst(tracks.count)
        for chunk in stride(from: 0, to: remaining.count, by: 500)
            .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
            guard let response = try? await NeteaseAPI.songDetails(ids: chunk) else { break }
            tracks += response.songs
            merge(privileges: response.privileges)
        }
    }

    private func merge(privileges list: [TrackPrivilege]?) {
        for privilege in list ?? [] {
            privileges[privilege.id] = privilege
        }
    }

    func remove(_ track: Track) {
        tracks.removeAll { $0.id == track.id }
    }
}

struct PlaylistDetailView: View {
    let playlistID: Int
    var isLikedList = false

    @StateObject private var model: PlaylistDetailViewModel
    @StateObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showFullDescription = false
    @State private var isUpdatingSubscription = false
    @State private var previewImage: PreviewImage?
    @State private var headerHeight: CGFloat = 480
    @State private var pageWidth: CGFloat = 0

    init(playlistID: Int, isLikedList: Bool = false) {
        self.playlistID = playlistID
        self.isLikedList = isLikedList
        _model = StateObject(wrappedValue: PlaylistDetailViewModel(playlistID: playlistID))
    }

    private var isOwnPlaylist: Bool {
        model.detail?.creator?.userId == account.profile?.userId
    }

    private var isCompact: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone || horizontalSizeClass == .compact || (pageWidth > 0 && pageWidth < 760)
        #else
        return false
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: isCompact ? 16 : 20) {
                if let detail = model.detail {
                    Group {
                        if isCompact {
                            compactHeader(detail)
                        } else {
                            regularHeader(detail)
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.top, 16)
                        }
                    }
                    .foregroundStyle(.white)
                    .environment(\.colorScheme, .dark)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: DetailHeaderHeightKey.self, value: geometry.size.height)
                        }
                    }

                    VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "music.note.list")
                            .foregroundStyle(Theme.accent)
                        Text("歌曲")
                            .font(.headline)
                        Text("\(model.filteredTracks.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, isCompact ? 20 : Theme.Layout.contentInset)
                    .padding(.top, 8)

                    TrackListView(
                        tracks: model.filteredTracks,
                        privileges: model.privileges,
                        source: .playlist(playlistID),
                        context: model.detail.map { .playlist(id: playlistID, name: $0.name) },
                        removableFromPlaylistID: isOwnPlaylist ? playlistID : nil,
                        onRemoved: { model.remove($0) }
                    )
                    .padding(.horizontal, isCompact ? 6 : Theme.Layout.contentInset - 10)
                    }
                    .padding(.vertical, isCompact ? 16 : 0)

                    if model.isLoadingMore {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 12)
                    }
                } else if model.isLoading {
                    loadingHeader
                } else if let message = model.errorMessage {
                    ErrorStateView(message: message) {
                        Task { await model.load() }
                    }
                    .frame(minHeight: 400)
                }
                PlayerClearanceSpacer()
            }
        }
        .onPreferenceChange(DetailHeaderHeightKey.self) { headerHeight = $0 }
        .background {
            GeometryReader { geometry in
                DetailArtworkBackground(
                    url: model.detail?.coverImgUrl?.resizedImageURL(512),
                    headerHeight: headerHeight,
                    viewportHeight: geometry.size.height,
                    topInset: geometry.safeAreaInsets.top
                )
                .onAppear { pageWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { pageWidth = $0 }
            }
        }
        #if os(macOS)
        .navigationTitle(model.detail?.name ?? String(localized: "歌单"))
        #else
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: playlistID) {
            await model.load()
        }
        #if os(iOS)
        .fullScreenCover(item: $previewImage) { image in
            ImagePreviewViewer(image: image)
        }
        #endif
    }

    // MARK: - Compact (Mobile) Header

    private func compactHeader(_ detail: PlaylistDetail) -> some View {
        VStack(spacing: 18) {
            DetailRecordWall(
                coverURL: detail.coverImgUrl?.resizedImageURL(512),
                artworkURLs: DetailRecordWall.artworkURLs(model.tracks.map { $0.album.picUrl }),
                onOpenCover: { openCover(detail) }
            )
            .padding(.top, 12)

            VStack(spacing: 18) {
                VStack(spacing: 8) {
                    Text(isLikedList ? String(localized: "我喜欢的音乐") : detail.name)
                        .font(.system(size: 21, weight: .bold))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)

                    if let creator = detail.creator, !isLikedList {
                        HStack(spacing: 6) {
                            CachedAsyncImage(url: creator.avatarUrl?.resizedImageURL(48), animated: false)
                                .frame(width: 18, height: 18)
                                .clipShape(Circle())
                            Text(creator.nickname)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Text("\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)

            if let description = detail.description, !description.isEmpty {
                Button {
                    showFullDescription = true
                } label: {
                    HStack(spacing: 4) {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 24)
                .sheet(isPresented: $showFullDescription) {
                    NavigationStack {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 14))
                                .padding(20)
                        }
                        .navigationTitle("歌单简介")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button("完成") { showFullDescription = false }
                            }
                        }
                    }
                }
            }

            // Compact Action Bar
            HStack(spacing: 16) {
                Button {
                    player.play(tracks: playable.shuffled(), source: .playlist(playlistID),
                                context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 21, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("随机播放")

                Button {
                    player.play(tracks: playable, source: .playlist(playlistID),
                                context: model.detail.map { .playlist(id: playlistID, name: $0.name) })
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("播放全部 (\(playable.count))")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(.white, in: Capsule())
                }
                .buttonStyle(.pressable)

                favoriteButton(detail, compact: true)

                if isLikedList {
                    Button {
                        startHeartbeat()
                    } label: {
                        Image(systemName: "heart.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 38, height: 38)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.pressable)
                } else if !isOwnPlaylist, account.isLoggedIn {
                    Button {
                        toggleSubscribe(detail)
                    } label: {
                        Image(systemName: detail.subscribed ? "checkmark" : "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(detail.subscribed ? Theme.accent : .primary)
                            .frame(width: 38, height: 38)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.pressable)
                    .disabled(isUpdatingSubscription)
                    .accessibilityLabel(detail.subscribed ? "取消网易云订阅" : "订阅到网易云")
                }
            }
            .padding(.horizontal, 20)
        }
        .padding(.bottom, 24)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func openCover(_ detail: PlaylistDetail) {
        guard let url = detail.coverImgUrl?.resizedImageURL(1024) else { return }
        previewImage = PreviewImage(url: url, title: detail.name)
    }

    private func regularHeader(_ detail: PlaylistDetail) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            DetailRecordWall(
                coverURL: detail.coverImgUrl?.resizedImageURL(512),
                artworkURLs: DetailRecordWall.artworkURLs(model.tracks.map { $0.album.picUrl }),
                onOpenCover: { openCover(detail) }
            )

            VStack(alignment: .leading, spacing: 8) {
                Text(isLikedList ? String(localized: "我喜欢的音乐") : String(localized: "歌单"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text(detail.name)
                    .font(.title.weight(.bold))
                    .lineLimit(2)

                if let creator = detail.creator {
                    HStack(spacing: 6) {
                        CachedAsyncImage(url: creator.avatarUrl?.resizedImageURL(48), animated: false)
                            .frame(width: 18, height: 18)
                            .clipShape(Circle())
                        Text(creator.nickname)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                Text("\(detail.trackCount) 首 · \(Formatters.playCount(detail.playCount)) 次播放 · 更新于 \(Formatters.date(fromMS: detail.updateTime))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)

                if let description = detail.description, !description.isEmpty {
                    Button {
                        showFullDescription = true
                    } label: {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showFullDescription, arrowEdge: .bottom) {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 13))
                                .padding(16)
                                .frame(width: 380, alignment: .leading)
                        }
                        .frame(maxHeight: 400)
                    }
                }

                Spacer(minLength: 4)

                actionRow(detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .padding(.bottom, 24)
    }

    private func actionRow(_ detail: PlaylistDetail) -> some View {
        HStack(spacing: 10) {
            Button {
                player.play(tracks: playable, source: .playlist(playlistID),
                            context: .playlist(id: playlistID, name: detail.name))
            } label: {
                Label("播放全部", systemImage: "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Theme.accentGradient, in: Capsule())
                    .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
            }
            .buttonStyle(.pressable)

            favoriteButton(detail)

            if isLikedList {
                Button {
                    startHeartbeat()
                } label: {
                    Label("心动模式", systemImage: "heart.circle")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.pressable)
            } else if !isOwnPlaylist, account.isLoggedIn {
                Button {
                    toggleSubscribe(detail)
                } label: {
                    Label(detail.subscribed ? String(localized: "已订阅网易云") : String(localized: "订阅到网易云"),
                          systemImage: detail.subscribed ? "checkmark" : "plus")
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.pressable)
                .disabled(isUpdatingSubscription)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("搜索歌单内歌曲", text: $model.filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: 130)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.primary.opacity(0.05), in: Capsule())
        }
    }

    private var playable: [Track] {
        if SettingsManager.shared.enableUnblock { return model.tracks }
        return model.tracks.filter {
            $0.playability(privilege: model.privileges[$0.id],
                           isLoggedIn: account.isLoggedIn,
                           vipType: account.vipType) == .playable
        }
    }

    private func favoriteButton(_ detail: PlaylistDetail, compact: Bool = false) -> some View {
        Button {
            let added = favorites.toggle(
                kind: .playlist,
                source: "wy",
                providerID: String(detail.id),
                name: detail.name,
                coverURL: detail.coverImgUrl,
                subtitle: detail.creator?.nickname
            )
            ToastCenter.shared.show(added ? "已收藏歌单到本地" : "已取消本地歌单收藏")
        } label: {
            if compact {
                Image(systemName: favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                      ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 38, height: 38)
                    .background(.primary.opacity(0.06), in: Circle())
            } else {
                Label(favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                      ? "已收藏到本地" : "收藏到本地", systemImage: "bookmark")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.primary.opacity(0.06), in: Capsule())
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(favorites.contains(kind: .playlist, source: "wy", providerID: String(detail.id))
                            ? "取消本地歌单收藏" : "收藏歌单到本地")
    }

    private func startHeartbeat() {
        Task {
            guard let seed = playable.randomElement() else { return }
            do {
                let tracks = try await NeteaseAPI.intelligenceList(songID: seed.id, playlistID: playlistID)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用"))
                    return
                }
                player.play(tracks: tracks, source: .playlist(playlistID), context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式"))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func toggleSubscribe(_ detail: PlaylistDetail) {
        guard account.isLoggedIn, !isUpdatingSubscription else { return }
        let targetSubscribed = !detail.subscribed
        isUpdatingSubscription = true
        Task { @MainActor in
            defer { isUpdatingSubscription = false }
            do {
                try await NeteaseAPI.subscribePlaylist(id: detail.id, subscribe: targetSubscribed)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
                return
            }
            model.detail?.subscribed = targetSubscribed
            ToastCenter.shared.show(targetSubscribed ? "已订阅到网易云" : "已取消网易云订阅")
            await account.refreshLibrary()
        }
    }

    private var loadingHeader: some View {
        HStack(spacing: 24) {
            RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                .fill(.primary.opacity(0.05))
                .frame(width: isCompact ? 120 : 200, height: isCompact ? 120 : 200)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.08)).frame(width: 80, height: 14)
                RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(0.1)).frame(width: 220, height: 24)
                RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.06)).frame(width: 140, height: 12)
            }
            Spacer()
        }
        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
        .padding(.top, 16)
    }
}

struct DetailRecordWall: View {
    let coverURL: URL?
    let artworkURLs: [URL]
    var onOpenCover: (() -> Void)? = nil

    static func artworkURLs(_ values: [String?]) -> [URL] {
        var seen = Set<String>()
        return values.compactMap { value -> URL? in
            guard let value, !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value.resizedImageURL(512)
        }.prefix(4).map { $0 }
    }

    private var sideURLs: [URL] {
        Array(artworkURLs.filter { $0 != coverURL }.prefix(4))
    }

    var body: some View {
        GeometryReader { geometry in
            let size = min(230, geometry.size.width * 0.48)
            ZStack {
                ForEach(Array(sideURLs.enumerated()), id: \.offset) { index, url in
                    sideCover(url, index: index, size: size)
                }
                mainCover(size: size)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(height: 300)
        .clipped()
    }

    private func sideCover(_ url: URL, index: Int, size: CGFloat) -> some View {
        let direction: CGFloat = index.isMultiple(of: 2) ? -1 : 1
        let outer = index >= 2
        return CachedAsyncImage(url: url)
            .frame(width: size * 0.88, height: size * 0.88)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.2), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 12)
            .rotationEffect(.degrees(Double(direction) * (outer ? 23 : 12)))
            .offset(x: direction * size * (outer ? 0.9 : 0.52), y: outer ? 28 : 12)
            .zIndex(outer ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func mainCover(size: CGFloat) -> some View {
        Group {
            if let onOpenCover {
                Button(action: onOpenCover) {
                    cover(size: size)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看封面")
            } else {
                cover(size: size)
            }
        }
        .zIndex(2)
    }

    private func cover(size: CGFloat) -> some View {
        CachedAsyncImage(url: coverURL ?? artworkURLs.first)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 22, y: 16)
    }
}

struct DetailHeaderHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 480

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct DetailArtworkBackground: View {
    let url: URL?
    let headerHeight: CGFloat
    let viewportHeight: CGFloat
    let topInset: CGFloat

    @State private var colors: ArtworkColors = .fallback

    var body: some View {
        Rectangle()
            .fill(.background)
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [colors.primary, colors.secondary],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(Color.black.opacity(0.18))
                .mask {
                    LinearGradient(stops: [
                        .init(color: .white, location: 0),
                        .init(color: .white, location: 0.18),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .frame(height: max(headerHeight + topInset + 100, viewportHeight * 0.55))
                .offset(y: -topInset)
            }
            .ignoresSafeArea(edges: [.top, .horizontal])
            .allowsHitTesting(false)
            .task(id: url) {
                colors = .fallback
                guard let url, let image = await ImageCache.shared.image(for: url),
                      !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    colors = ArtworkPalette.extract(from: image, cacheKey: url.absoluteString)
                }
            }
    }
}
