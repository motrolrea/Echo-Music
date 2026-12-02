import Foundation
import SwiftUI

#if os(iOS)
enum PlayerLayoutPart: String, CaseIterable, Identifiable {
    case artwork = "封面"
    case metadata = "歌曲信息"
    case lyrics = "歌词"
    case progress = "进度与音质"
    case volume = "音量"
    case controls = "播放控制"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .artwork: "photo"
        case .metadata: "text.alignleft"
        case .lyrics: "quote.bubble"
        case .progress: "timeline.selection"
        case .volume: "speaker.wave.2"
        case .controls: "playpause"
        }
    }
}

struct PlayerLayoutEntry: Codable, Equatable {
    var horizontalOffset: CGFloat = 0
    var verticalOffset: CGFloat = 0
    var scale: CGFloat = 1

    var isDefault: Bool {
        abs(horizontalOffset) < 0.01 && abs(verticalOffset) < 0.01 && abs(scale - 1) < 0.01
    }
}

@MainActor
final class PlayerLayoutStore: ObservableObject {
    static let shared = PlayerLayoutStore()

    @Published var lyricsScale: CGFloat {
        didSet {
            lyricsScale = min(max(lyricsScale, CGFloat(0.72)), CGFloat(1.28))
            save()
        }
    }
    @Published var lyricsLineSpacing: CGFloat {
        didSet {
            lyricsLineSpacing = min(max(lyricsLineSpacing, CGFloat(0)), CGFloat(48))
            save()
        }
    }
    @Published var lyricsCurrentLineFontSize: CGFloat {
        didSet {
            lyricsCurrentLineFontSize = min(max(lyricsCurrentLineFontSize, CGFloat(20)), CGFloat(48))
            save()
        }
    }

    private struct LyricsLayout: Codable {
        var lyricsScale: CGFloat = 1
        var lyricsLineSpacing: CGFloat = 25
        var lyricsCurrentLineFontSize: CGFloat = 30
    }

    private static let storageKey = "moumusic.playerLyricsLayout.v1"
    private static let legacyStorageKey = "moumusic.playerComponentLayouts.v1"

    private init() {
        let defaults = UserDefaults.standard
        var layout = LyricsLayout()
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode(LyricsLayout.self, from: data) {
            layout = stored
        } else if let data = defaults.data(forKey: Self.legacyStorageKey),
                  let stored = try? JSONDecoder().decode([String: [String: PlayerLayoutEntry]].self, from: data) {
            let mode = defaults.string(forKey: "settings.nowPlayingMode") ?? NowPlayingMode.immersive.rawValue
            layout.lyricsScale = stored[mode]?[PlayerLayoutPart.lyrics.rawValue]?.scale ?? 1
        }
        lyricsScale = min(max(layout.lyricsScale, CGFloat(0.72)), CGFloat(1.28))
        lyricsLineSpacing = min(max(layout.lyricsLineSpacing, CGFloat(0)), CGFloat(48))
        lyricsCurrentLineFontSize = min(max(layout.lyricsCurrentLineFontSize, CGFloat(20)), CGFloat(48))
        save()
        defaults.removeObject(forKey: Self.legacyStorageKey)
    }

    // Keep existing player modifiers neutral; the lyrics renderer reads the settings directly.
    func entry(for part: PlayerLayoutPart, mode: NowPlayingMode) -> PlayerLayoutEntry {
        PlayerLayoutEntry()
    }

    func reset() {
        lyricsScale = 1
        lyricsLineSpacing = 25
        lyricsCurrentLineFontSize = 30
    }

    private func save() {
        let snapshot = LyricsLayout(
            lyricsScale: lyricsScale,
            lyricsLineSpacing: lyricsLineSpacing,
            lyricsCurrentLineFontSize: lyricsCurrentLineFontSize
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

struct PlayerLayoutEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PlayerLayoutStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    layoutSlider("歌词缩放", value: $store.lyricsScale, range: 0.72...1.28, isScale: true)
                    layoutSlider("歌词行距", value: $store.lyricsLineSpacing, range: 0...48)
                    layoutSlider("当前选中歌词大小", value: $store.lyricsCurrentLineFontSize, range: 20...48)
                } header: {
                    Text("歌词布局")
                } footer: {
                    Text("所有播放器模式共用这些歌词设置。")
                }

                Section {
                    Button("还原默认歌词布局", role: .destructive) {
                        store.reset()
                    }
                }
            }
            .navigationTitle("自定义歌词布局")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func layoutSlider(
        _ title: String,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>,
        isScale: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: isScale ? "%.2f×" : "%.0f pt", Double(value.wrappedValue)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }
}
#endif
