import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var selectedImage: UIImage? = ContentView.testImageFromLaunchArguments()
    @State private var showPicker = false
    @State private var isPlaying = true
    @StateObject private var player = MusicPlayer()
    @State private var lxSource: LXSource?
    @State private var lxScriptName: String?
    @State private var searchText = ""
    @State private var suggestions: [String] = []
    @State private var results: [Song] = []
    @State private var searching = false
    @State private var quality = "320k"
    @State private var message: String?
    @State private var lyricLines: [LyricLine] = []

    /// Debug hook for CI screenshots: `--test-colorful`, `--test-black`,
    /// `--test-white` preload a generated artwork so the render pipeline
    /// can be verified without the photo picker.
    static func testImageFromLaunchArguments() -> UIImage? {
        let args = ProcessInfo.processInfo.arguments
        let size = CGSize(width: 512, height: 512)
        if args.contains("--test-black") {
            return UIGraphicsImageRenderer(size: size).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.systemPurple.setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: 150, y: 150, width: 212, height: 212))
            }
        }
        if args.contains("--test-white") {
            return UIGraphicsImageRenderer(size: size).image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.systemOrange.setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: 150, y: 150, width: 212, height: 212))
            }
        }
        if args.contains("--test-colorful") {
            return UIGraphicsImageRenderer(size: size).image { ctx in
                let colors: [UIColor] = [.systemRed, .systemOrange, .systemYellow,
                                         .systemGreen, .systemTeal, .systemBlue,
                                         .systemPurple, .systemPink]
                for (i, color) in colors.enumerated() {
                    color.setFill()
                    let x = CGFloat(i % 4) * 128
                    let y = CGFloat(i / 4) * 256
                    ctx.fill(CGRect(x: x, y: y, width: 128, height: 256))
                }
                UIColor.white.setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: 176, y: 176, width: 160, height: 160))
            }
        }
        return nil
    }

    @State private var settings = ContentView.loadSettings()

    static func loadSettings() -> BackdropSettings {
        guard let data = UserDefaults.standard.data(forKey: "backdropSettingsOfficial2"),
              let decoded = try? JSONDecoder().decode(BackdropSettings.self, from: data)
        else { return BackdropSettings() }
        return decoded
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "backdropSettingsOfficial2")
        }
    }

    var body: some View {
        TabView {
            backgroundPage
                .tabItem { Label("背景", systemImage: "photo.on.rectangle.angled") }
            searchPage
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
            lyricsTab
                .tabItem { Label("歌词", systemImage: "text.quote") }
            settingsPage
                .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
        }
        .photosPicker(isPresented: $showPicker, selection: $pickerItem,
                      matching: .images)
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    selectedImage = image
                }
            }
        }
        .onChange(of: settings) { _, _ in saveSettings() }
    }

    private var backgroundPage: some View {
        ZStack {
            BackdropView(image: selectedImage,
                         isPlaying: player.currentSong == nil ? isPlaying : player.isPlaying,
                         audioLevels: player.levels,
                         settings: settings)
                .ignoresSafeArea()
            VStack {
                Spacer()
                HStack(spacing: 12) {
                    Button {
                        if player.currentSong != nil { player.toggle() }
                        else { isPlaying.toggle() }
                    } label: {
                        Image(systemName: (player.currentSong == nil ? isPlaying : player.isPlaying) ? "pause.fill" : "play.fill")
                            .font(.headline)
                            .frame(width: 50, height: 50)
                    }
                    .liquidGlassCircle()
                    Button {
                        showPicker = true
                    } label: {
                        Label(selectedImage == nil ? "选择图片" : "换一张图片",
                              systemImage: "photo.on.rectangle")
                            .font(.headline)
                            .padding(.horizontal, 22)
                            .frame(height: 50)
                    }
                    .liquidGlassCapsule()
                }
                .padding(.bottom, 64)
            }
        }
    }


    // MARK: - Search page

    private var searchPage: some View {
        ZStack {
            BackdropView(image: selectedImage,
                         isPlaying: player.currentSong == nil ? isPlaying : player.isPlaying,
                         audioLevels: player.levels,
                         settings: settings)
                .ignoresSafeArea()
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                    TextField("搜索歌曲（网易云）", text: $searchText)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await runSearch(searchText) } }
                        .onChange(of: searchText) { _, text in
                            Task {
                                try? await Task.sleep(nanoseconds: 300_000_000)
                                guard text == searchText, !text.isEmpty else {
                                    if text.isEmpty { suggestions = [] }
                                    return
                                }
                                suggestions = await NetEase.suggest(text)
                            }
                        }
                    if searching { ProgressView() }
                }
                .padding(.horizontal, 16)
                .frame(height: 50)
                .liquidGlassCapsule()

                if !suggestions.isEmpty && results.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions, id: \.self) { keyword in
                            Button {
                                searchText = keyword
                                suggestions = []
                                Task { await runSearch(keyword) }
                            } label: {
                                HStack {
                                    Image(systemName: "magnifyingglass")
                                        .foregroundStyle(.secondary)
                                    Text(keyword).foregroundStyle(.primary)
                                    Spacer()
                                }
                                .padding(.vertical, 10)
                                .padding(.horizontal, 16)
                            }
                        }
                    }
                    .liquidGlassCard()
                }

                HStack(spacing: 10) {
                    if lxScriptName == nil {
                        Label("未导入音源，去设置页导入", systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .liquidGlassCapsule()
                    }
                    Picker("音质", selection: $quality) {
                        ForEach(["128k", "320k", "flac", "flac24bit"], id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    .pickerStyle(.menu)
                    .padding(.horizontal, 10)
                    .frame(height: 40)
                    .liquidGlassCapsule()
                    Spacer()
                }

                if let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule()
                }

                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(results) { song in
                            Button { Task { await play(song) } } label: {
                                HStack(spacing: 12) {
                                    AsyncImage(url: URL(string:
                                        song.coverURL.absoluteString + "?param=120y120")) {
                                        $0.resizable().scaledToFill()
                                    } placeholder: {
                                        Color.gray.opacity(0.3)
                                    }
                                    .frame(width: 52, height: 52)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(song.name)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text("\(song.singer) · \(song.albumName)")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if player.currentSong?.id == song.id {
                                        Image(systemName: player.isPlaying
                                              ? "waveform" : "pause.fill")
                                    }
                                    Text(song.interval)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                .padding(10)
                            }
                            .liquidGlassCard()
                        }
                    }
                    .padding(.bottom, 110)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 24)
        }
        .onAppear { restoreSource() }
    }

    private func runSearch(_ keyword: String) async {
        let text = keyword.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        searching = true
        suggestions = []
        defer { searching = false }
        do {
            results = try await NetEase.search(text)
            message = results.isEmpty ? "没有找到带封面的歌曲" : nil
        } catch {
            message = "搜索失败：\(error.localizedDescription)"
        }
    }

    private func importFromClipboard() {
        guard let script = UIPasteboard.general.string, !script.isEmpty else {
            message = "剪贴板是空的，先复制 LX 音源脚本"
            return
        }
        loadSource(script: script, save: true)
    }

    private func restoreSource() {
        guard lxSource == nil,
              let script = UserDefaults.standard.string(forKey: "lxScript")
        else { return }
        loadSource(script: script, save: false)
    }

    private func loadSource(script: String, save: Bool) {
        guard let source = LXSource(script: script) else {
            message = "音源导入失败：脚本格式不对或初始化报错"
            return
        }
        lxSource = source
        lxScriptName = source.name
        if save { UserDefaults.standard.set(script, forKey: "lxScript") }
        message = "音源「\(source.name)」已加载"
    }

    private func play(_ song: Song) async {
        guard let lxSource else {
            message = "先剪贴板导入 LX 音源脚本"
            return
        }
        message = "正在取直链…"
        Task { lyricLines = await NetEaseLyrics.fetch(songId: song.id) }
        // Cover first so the backdrop reacts immediately.
        if let (data, _) = try? await URLSession.shared.data(
            from: URL(string: song.coverURL.absoluteString + "?param=800y800")!),
           let image = UIImage(data: data) {
            selectedImage = image
        }
        let q = song.qualitys.contains(quality) ? quality
            : (song.qualitys.last ?? "128k")
        do {
            let url = try await lxSource.musicURL(song: song, quality: q)
            player.play(song: song, url: url)
            message = "正在播放：\(song.name)（\(q)）"
        } catch {
            message = "取链失败：\(error.localizedDescription)"
        }
    }

    private var lyricsTab: some View {
        ZStack {
            BackdropView(image: selectedImage,
                         isPlaying: player.currentSong == nil ? isPlaying : player.isPlaying,
                         audioLevels: player.levels,
                         settings: settings)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                LyricsPage(lines: lyricLines,
                           songName: player.currentSong?.name,
                           player: player)
                transportBar
                    .padding(.bottom, 64)
            }
        }
    }

    private var transportBar: some View {
        HStack(spacing: 16) {
            transportButton("backward.fill") { Task { await playAdjacent(-1) } }
            Button {
                if player.currentSong != nil { player.toggle() }
                else { isPlaying.toggle() }
            } label: {
                ZStack {
                    Image(systemName: "play.fill")
                        .scaleEffect(player.isPlaying ? 0.05 : 1)
                        .opacity(player.isPlaying ? 0 : 0.96)
                    Image(systemName: "pause.fill")
                        .scaleEffect(player.isPlaying ? 1 : 0.05)
                        .opacity(player.isPlaying ? 0.96 : 0)
                }
                .font(.system(size: 22))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TransportPressStyle())
            .animation(.spring(duration: 0.45, bounce: 0.40).delay(0.04),
                       value: player.isPlaying)
            transportButton("forward.fill") { Task { await playAdjacent(1) } }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func transportButton(_ icon: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(.white.opacity(0.96))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TransportPressStyle())
    }

    private func playAdjacent(_ delta: Int) async {
        guard let current = player.currentSong,
              let idx = results.firstIndex(where: { $0.id == current.id })
        else { return }
        let next = (idx + delta + results.count) % results.count
        await play(results[next])
    }

    private var settingsPage: some View {
        ZStack {
            BackdropView(image: selectedImage,
                         isPlaying: player.currentSong == nil ? isPlaying : player.isPlaying,
                         audioLevels: player.levels,
                         settings: settings)
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    settingsCard("流动与褶皱") {
                        sliderRow("流动速度", value: $settings.flowSpeed,
                                  range: 0.2...3.0, format: "%.1f×")
                        Toggle("音乐律动", isOn: $settings.musicRhythm)
                        Toggle("每次融合必须出现明显褶皱",
                               isOn: $settings.alwaysFold)
                        sliderRow("褶皱强度", value: $settings.foldIntensity,
                                  range: 0.5...2.0, format: "%.2f")
                        sliderRow("模糊程度", value: $settings.blurScale,
                                  range: 0.15...0.9, format: "%.2f")
                    }
                    settingsCard("色彩") {
                        sliderRow("饱和度", value: $settings.saturation,
                                  range: 1.0...2.6, format: "%.2f")
                        sliderRow("压暗", value: $settings.dimAmount,
                                  range: 0.0...0.6, format: "%.2f")
                        sliderRow("暗部抬升", value: $settings.shadowLift,
                                  range: 0.0...0.25, format: "%.2f")
                    }
                    settingsCard("黑色封面") {
                        sliderRow("黑色封面优先", value: $settings.blackCoverPriority,
                                  range: 0.0...1.0, format: "%.0f%%", scale: 100)
                        sliderRow("其他颜色渲染", value: $settings.blackCoverColorPercent,
                                  range: 0...100, format: "%.0f%%")
                        Text("封面越黑，优先程度越高；其他颜色渲染百分比决定黑底上的彩色元素被提亮、增艳的程度。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    settingsCard("LX 音源") {
                        HStack {
                            Text(lxScriptName.map { "当前音源：\($0)" } ?? "尚未导入音源")
                            Spacer()
                        }
                        Button {
                            importFromClipboard()
                        } label: {
                            Label("剪贴板导入 LX 音源", systemImage: "doc.on.clipboard")
                                .font(.headline)
                                .padding(.horizontal, 18)
                                .frame(height: 46)
                        }
                        .liquidGlassCapsule()
                        Text("复制 LX 自定义源脚本后点导入，自动保存。搜索点歌后用脚本返回的直链播放。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("恢复官方参数") { settings = BackdropSettings() }
                        .font(.headline)
                        .padding(.horizontal, 22)
                        .frame(height: 50)
                        .liquidGlassCapsule()
                }
                .padding(.horizontal, 16)
                .padding(.top, 24)
                .padding(.bottom, 110)
            }
        }
    }

    private func settingsCard<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard()
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, format: String,
                           scale: Double = 1) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue * scale))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range)
        }
    }
}

/// iOS 26 Liquid Glass where available, material fallback below.
extension View {
    @ViewBuilder func liquidGlassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.foregroundStyle(.white)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
        }
    }

    @ViewBuilder func liquidGlassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self.foregroundStyle(.white)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 1))
        }
    }

    @ViewBuilder func liquidGlassCard() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        } else {
            self.background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 24))
                .overlay(RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(.white.opacity(0.2), lineWidth: 1))
        }
    }
}


/// Press feedback: shrink to 0.84 with a bouncy release.
struct TransportPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.84 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(configuration.isPressed
                ? .spring(duration: 0.19, bounce: 0.12)
                : .spring(duration: 0.60, bounce: 0.40),
                       value: configuration.isPressed)
    }
}
