//
//  PhotoPicker.swift
//  451Clients
//
//  Multi-image picker: PHPicker on iOS, NSOpenPanel on macOS.
//
//  Same inversion as GlassCardButton — byte-identical copies lived in each app's
//  `ValidateRequestFlowView.swift` while `Common/Views/WitnessFlowView.swift` called it.
//

import SwiftUI

#if canImport(UIKit)
import PhotosUI
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

#if canImport(UIKit)
struct PhotoPicker: UIViewControllerRepresentable {
    @Binding var images: [PlatformImage]
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = 6
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: PhotoPicker
        init(_ parent: PhotoPicker) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            for result in results {
                result.itemProvider.loadObject(ofClass: UIImage.self) { object, _ in
                    if let image = object as? UIImage {
                        DispatchQueue.main.async {
                            self.parent.images.append(image)
                        }
                    }
                }
            }
        }
    }
}
#elseif canImport(AppKit)
struct PhotoPicker: NSViewControllerRepresentable {
    @Binding var images: [PlatformImage]

    func makeNSViewController(context: Context) -> NSViewController {
        let viewController = NSViewController()
        DispatchQueue.main.async {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
            panel.allowedFileTypes = ["public.image"]
            panel.begin { response in
                if response == .OK {
                    for url in panel.urls {
                        if let nsImage = NSImage(contentsOf: url) {
                            self.images.append(nsImage)
                        }
                    }
                }
            }
        }
        return viewController
    }

    func updateNSViewController(_ nsViewController: NSViewController, context: Context) {}
}
#endif
