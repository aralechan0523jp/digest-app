import Foundation
import Capacitor
import PhotosUI
import UniformTypeIdentifiers

/// 写真ライブラリのみを表示するファイル選択プラグイン。
/// PHPickerViewController を使うため「ビデオを撮る／写真を撮る」は表示されず、
/// 写真ライブラリへのアクセス許可も不要。
@objc(MediaPickerPlugin)
public class MediaPickerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "MediaPickerPlugin"
    public let jsName = "MediaPicker"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "pick", returnType: CAPPluginReturnPromise)
    ]

    private var savedCall: CAPPluginCall?
    private var pickingVideo = true

    @objc func pick(_ call: CAPPluginCall) {
        if savedCall != nil {
            call.reject("すでに選択画面を開いています")
            return
        }
        let type = call.getString("type") ?? "video"
        let limit = call.getInt("limit") ?? 0
        pickingVideo = (type == "video")
        savedCall = call

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var config = PHPickerConfiguration()
            config.filter = self.pickingVideo ? .videos : .images
            config.selectionLimit = limit
            if #available(iOS 15.0, *) {
                config.selection = .ordered
            }
            let picker = PHPickerViewController(configuration: config)
            picker.delegate = self
            guard let presenter = self.bridge?.viewController else {
                self.savedCall?.reject("選択画面を表示できませんでした")
                self.savedCall = nil
                return
            }
            presenter.present(picker, animated: true, completion: nil)
        }
    }
}

extension MediaPickerPlugin: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: nil)
        guard let call = savedCall else { return }
        savedCall = nil

        if results.isEmpty {
            // キャンセル
            call.resolve(["files": [Any]()])
            return
        }

        let isVideo = pickingVideo
        let baseType: UTType = isVideo ? .movie : .image
        let sessionDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPicker", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true, attributes: nil)

        var collected: [Int: [String: String]] = [:]
        let lock = NSLock()
        let group = DispatchGroup()

        for (index, result) in results.enumerated() {
            let provider = result.itemProvider
            let typeId = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: baseType) ?? false })
                ?? baseType.identifier
            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                defer { group.leave() }
                guard let url = url else { return }

                var name = provider.suggestedName ?? url.lastPathComponent
                name = (name as NSString).lastPathComponent
                if name.isEmpty {
                    name = "file"
                }
                if (name as NSString).pathExtension.isEmpty {
                    let ext = UTType(typeId)?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
                    name += "." + ext
                }
                let dest = sessionDir.appendingPathComponent("\(index)-\(name)")
                do {
                    // url はこのクロージャを抜けると消えるので、ここでコピーする
                    try FileManager.default.copyItem(at: url, to: dest)
                } catch {
                    return
                }
                let mime = UTType(typeId)?.preferredMIMEType
                    ?? UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType
                    ?? (isVideo ? "video/quicktime" : "image/jpeg")
                lock.lock()
                collected[index] = ["path": dest.path, "name": name, "mime": mime]
                lock.unlock()
            }
        }

        group.notify(queue: .main) {
            let files = collected.keys.sorted().compactMap { collected[$0] }
            if files.isEmpty {
                call.reject("ファイルを読み込めませんでした")
            } else {
                call.resolve(["files": files])
            }
        }
    }
}
