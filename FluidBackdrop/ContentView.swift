import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var selectedImage: UIImage?
    @State private var showPicker = false

    var body: some View {
        ZStack {
            BackdropView(image: selectedImage)
                .ignoresSafeArea()

            VStack {
                Spacer()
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
