import SwiftUI

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenProfileKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openLogin: () -> Void {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    var openProfile: () -> Void {
        get { self[OpenProfileKey.self] }
        set { self[OpenProfileKey.self] = newValue }
    }
}

struct PlayerChromeModifier: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    let detailWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                PlayerBar()
                    .frame(width: detailWidth)
            }
            .overlay(alignment: .trailing) {
                rightPanel
            }
            .animation(AppAnimation.standard, value: player.activePanel)
    }

    @ViewBuilder
    private var rightPanel: some View {
        if let panel = player.activePanel {
            Group {
                switch panel {
                case .lyrics:
                    LyricsPanel()
                case .queue:
                    QueuePanel()
                }
            }
            .padding(.top, 12)
            .padding(.bottom, Theme.Layout.playerChromeClearance + 10)
            .padding(.trailing, 16)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }
}

enum SidebarItem: Hashable {
    case home
    case explore
    case fm
    case likedSongs
    case daily
    case recents
    case collections
    case cloud
    case playlist(Int)
}

enum Destination: Hashable {
    case playlist(Int)
    case lxPlaylist(source: LXCatalogPlatform, id: String)
    case album(Int)
    case lxAlbum(source: LXCatalogPlatform, id: String?, name: String,
                 artistName: String, coverURL: String?)
    case artist(Int)
    case lxArtist(source: LXCatalogPlatform, name: String, avatarURL: String?)
    case daily
    case accountSync
    case toplists
    case recents
    case collections
    case cloud
    case search(String)
    case localPlaylists
    case localPlaylist(UUID)
    case likedSongs
    case neteaseSocial(uid: Int, kind: NeteaseAPI.SocialKind)
    case neteaseUser(UserProfile)
}

#if os(iOS)
struct ProviderProfileStatusView: View {
    let platform: LXCatalogPlatform
    @EnvironmentObject private var qqMusic: QQMusicSessionStore
    @EnvironmentObject private var kugou: KugouSessionStore
    @State private var loading = false
    private var isQQ: Bool { platform == .tx }
    private var loggedIn: Bool { isQQ ? qqMusic.isLoggedIn : kugou.isLoggedIn }

    var body: some View {
        List {
            if loggedIn {
                Section("账号资料") {
                    if let name = isQQ ? qqMusic.profileName : kugou.profileName { Text(name) }
                    if let count = isQQ ? qqMusic.follows : kugou.follows { Text("关注：\(count)") }
                    if let count = isQQ ? qqMusic.fans : kugou.fans { Text("粉丝：\(count)") }
                    if let error = isQQ ? qqMusic.profileError : kugou.profileError {
                        Text(error).foregroundStyle(.secondary)
                    }
                    Button(loading ? "刷新中…" : "刷新真实资料") { Task { await refresh() } }
                        .disabled(loading)
                }
                Section("我的歌单") { PlatformAccountPlaylists(platform: platform) }
            } else {
                Text("尚未登录\(platform.displayName)，请返回我的页面登录。")
            }
            PlayerClearanceSpacer()
        }
        .navigationTitle("\(platform.displayName)账号资料")
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        guard loggedIn, !loading else { return }
        loading = true
        defer { loading = false }
        if isQQ { await qqMusic.refreshProfile() } else { await kugou.refreshProfile() }
    }
}

#endif

struct NeteaseSocialListView: View {
    let uid: Int
    let kind: NeteaseAPI.SocialKind
    @EnvironmentObject private var account: AccountStore
    @State private var users: [UserProfile] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var generation = UUID()
    private var sessionID: Int? { account.isLoggedIn ? account.profile?.userId : nil }

    var body: some View {
        List {
            if !account.isLoggedIn {
                NavigationLink(value: Destination.accountSync) { Text("登录网易云后查看") }
            } else {
                ForEach(users, id: \.userId) { user in
                    NavigationLink(value: Destination.neteaseUser(user)) {
                        HStack {
                            CachedAsyncImage(url: user.avatarUrl?.resizedImageURL(96)) {
                                Image(systemName: "person.crop.circle")
                            }
                            .frame(width: 44, height: 44).clipShape(Circle())
                            VStack(alignment: .leading) {
                                Text(user.nickname)
                                if let signature = user.signature, !signature.isEmpty {
                                    Text(signature).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { Task { await load() } }
                } else if loading {
                    ProgressView()
                } else if hasMore {
                    Button("加载更多") { Task { await load() } }

                } else if users.isEmpty {
                    Text("暂无\(kind.title)")
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(kind.title)
        .task(id: sessionID) {
            generation = UUID()
            users = []
            offset = 0
            hasMore = true
            loading = false
            error = nil
            if sessionID != nil { await load() }
        }
    }

    @MainActor private func load() async {
        guard account.isLoggedIn, !loading else { return }
        let requestGeneration = generation
        let requestSession = sessionID
        loading = true
        error = nil
        defer { if generation == requestGeneration { loading = false } }
        do {
            let page = try await NeteaseAPI.userSocial(uid: uid, kind: kind, offset: offset)
            guard !Task.isCancelled, generation == requestGeneration, sessionID == requestSession else { return }
            offset += page.users.count
            for user in page.users where !users.contains(where: { $0.userId == user.userId }) {
                users.append(user)
            }
            hasMore = page.hasMore
        } catch {
            guard !Task.isCancelled, generation == requestGeneration, sessionID == requestSession else { return }
            self.error = error.localizedDescription
        }
    }
}

struct NeteaseSocialUserView: View {
    let profile: UserProfile
    @Environment(\.colorScheme) private var colorScheme
    @State private var detail: NeteaseAPI.UserDetail?
    @State private var detailError: String?
    @State private var playlists: [PlaylistSummary] = []
    @State private var error: String?
    @State private var loading = true
    private var displayedProfile: UserProfile { detail?.profile ?? profile }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                profileHeader
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 28) {
                        NavigationLink(value: Destination.neteaseSocial(uid: profile.userId, kind: .follows)) {
                            Text(socialLabel("关注", count: detail?.follows))
                        }
                        NavigationLink(value: Destination.neteaseSocial(uid: profile.userId, kind: .fans)) {
                            Text(socialLabel("粉丝", count: detail?.fans))
                        }
                    }
                    .font(.headline)
                    if let count = detail?.listenSongs, count >= 0 { Text("累计听歌 \(count) 首") }
                    if let count = detail?.playlistCount, count >= 0 { Text("歌单 \(count)") }
                    if let count = detail?.eventCount, count >= 0 { Text("动态 \(count)") }
                    if let detailError {
                        Text(detailError).font(.caption).foregroundStyle(.secondary)
                        Button("重试个人资料") { Task { await loadDetail() } }
                    }
                    Divider()
                    Text("公开歌单").font(.title3.bold())
                    if loading { ProgressView() }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试歌单") { Task { await loadPlaylists() } }
                    }
                    ForEach(playlists) { playlist in
                        NavigationLink(value: Destination.playlist(playlist.id)) { Text(playlist.name) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                    }
                    if !loading && error == nil && playlists.isEmpty { Text("暂无公开歌单") }
                }
                .padding(.horizontal, 20)
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("个人资料")
        .task(id: profile.userId) {
            async let profileRequest: Void = loadDetail()
            async let playlistRequest: Void = loadPlaylists()
            _ = await (profileRequest, playlistRequest)
        }
    }

    private var profileHeader: some View {
        VStack(alignment: .leading, spacing: 14) {
            CachedAsyncImage(url: (displayedProfile.avatarUrl ?? profile.avatarUrl)?.resizedImageURL(240)) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable().foregroundStyle(.secondary)
            }
            .frame(width: 88, height: 88)
            .clipShape(Circle())
            .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 3))
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(displayedProfile.nickname).font(.title2.bold())
                if let level = detail?.level, level >= 0 {
                    Text("Lv.\(level)").font(.subheadline.bold())
                }
            }
            Text("网易云音乐 · uid \(profile.userId)").font(.caption).foregroundStyle(.secondary)
            if let signature = displayedProfile.signature, !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(signature).font(.subheadline)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 116)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            GeometryReader { geometry in
                ZStack {
                    Color.clear
                    if let background = displayedProfile.backgroundUrl ?? profile.backgroundUrl,
                       !background.isEmpty {
                        CachedAsyncImage(url: background.resizedImageURL(1200)) { Color.clear }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                    LinearGradient(colors: [.clear, colorScheme == .dark ? .black : .white], startPoint: .top, endPoint: .bottom)
                }
            }
        }
    }

    private func socialLabel(_ title: String, count: Int?) -> String {
        guard let count, count >= 0 else { return title }
        return "\(count) \(title)"
    }

    @MainActor private func loadDetail() async {
        detailError = nil
        do {
            let result = try await NeteaseAPI.userDetail(uid: profile.userId)
            guard !Task.isCancelled else { return }
            detail = result
        } catch {
            guard !Task.isCancelled else { return }
            detailError = error.localizedDescription
        }
    }

    @MainActor private func loadPlaylists() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let result = try await NeteaseAPI.userPlaylists(uid: profile.userId)
            guard !Task.isCancelled else { return }
            playlists = result.filter { $0.privacy == 0 }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

/// Registers all shared navigation destinations on a stack.
struct DestinationsModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: Destination.self) { destination in
            Group {
                switch destination {
                case .playlist(let id):
                    PlaylistDetailView(playlistID: id)
                case .lxPlaylist(let source, let id):
                    LXPlaylistDetailView(source: source, playlistID: id)
                case .album(let id):
                    AlbumDetailView(albumID: id)
                case .lxAlbum(let source, let id, let name, let artistName, let coverURL):
                    LXAlbumDetailView(source: source, albumID: id, albumName: name,
                                      artistName: artistName, coverURL: coverURL)
                case .artist(let id):
                    ArtistDetailView(artistID: id)
                case .lxArtist(let source, let name, let avatarURL):
                    LXArtistDetailView(source: source, artistName: name, avatarURL: avatarURL)
                case .daily:
                    DailySongsView()
                case .accountSync:
                    AccountSyncView()
                case .toplists:
                    ToplistsView()
                case .recents:
                    RecentsView()
                case .collections:
                    CollectionsView()
                case .cloud:
                    CloudView()
                case .search(let query):
                    SearchView(query: query)
                case .localPlaylists:
                    LocalPlaylistsView()
                case .localPlaylist(let id):
                    LocalPlaylistDetailView(playlistID: id)
                case .likedSongs:
                    LikedSongsView()
                case .neteaseSocial(let uid, let kind):
                    NeteaseSocialListView(uid: uid, kind: kind)
                case .neteaseUser(let profile):
                    NeteaseSocialUserView(profile: profile)
                }
            }
            .playerContentInset()
        }
    }
}

extension View {
    func playerChrome(detailWidth: CGFloat) -> some View {
        modifier(PlayerChromeModifier(detailWidth: detailWidth))
    }

    /// Pages clear the floating player bar with an explicit trailing
    /// `PlayerClearanceSpacer` in their scroll content; safeAreaPadding
    /// proved unreliable inside navigation stacks (#12).
    func playerContentInset() -> some View {
        self
    }

    func appDestinations() -> some View {
        modifier(DestinationsModifier())
    }
}

/// Trailing spacer for scrollable pages so the last row clears the
/// floating player bar.
struct PlayerClearanceSpacer: View {
    var body: some View {
        #if os(iOS)
        Color.clear.frame(height: 80) // mini player bar above the tab bar
        #else
        Color.clear.frame(height: Theme.Layout.playerChromeClearance + 8)
        #endif
    }
}
