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

    var body: some View {
        ZStack {
            BackdropView(image: selectedImage, isPlaying: isPlaying)
                .ignoresSafeArea()

            VStack {
                Spacer()
                HStack(spacing: 12) {
                Button {
                    isPlaying.toggle()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.headline)
                        .padding(14)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                        .foregroundStyle(.white)
                }
                Button {
                    showPicker = true
                } label: {
                    Label(selectedImage == nil ? "选择图片" : "换一张图片",
                          systemImage: "photo.on.rectangle")
                        .font(.headline)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 14)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                        .foregroundStyle(.white)
                }
                }
                .padding(.bottom, 28)
            }
        }
        .photosPicker(isPresented: $showPicker, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { selectedImage = image }
                }
            }
        }
    }
}
