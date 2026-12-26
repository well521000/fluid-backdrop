import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var selectedImage: UIImage? = ContentView.testImageFromLaunchArguments()
    @State private var showPicker = false
    @State private var isPlaying = true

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
        guard let data = UserDefaults.standard.data(forKey: "backdropSettings"),
              let decoded = try? JSONDecoder().decode(BackdropSettings.self, from: data)
        else { return BackdropSettings() }
        return decoded
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "backdropSettings")
        }
    }

    var body: some View {
        TabView {
            backgroundPage
                .tabItem { Label("背景", systemImage: "photo.on.rectangle.angled") }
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
            BackdropView(image: selectedImage, isPlaying: isPlaying,
                         settings: settings)
                .ignoresSafeArea()
            VStack {
                Spacer()
                HStack(spacing: 12) {
                    Button {
                        isPlaying.toggle()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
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

    private var settingsPage: some View {
        ZStack {
            BackdropView(image: selectedImage, isPlaying: isPlaying,
                         settings: settings)
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: 16) {
                    settingsCard("流动与褶皱") {
                        sliderRow("流动速度", value: $settings.flowSpeed,
                                  range: 0.2...3.0, format: "%.1f×")
                        Toggle("每次融合必须出现明显褶皱",
                               isOn: $settings.alwaysFold)
                        sliderRow("褶皱强度", value: $settings.foldIntensity,
                                  range: 0.5...1.5, format: "%.2f")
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
                    Button("恢复默认") { settings = BackdropSettings() }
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
