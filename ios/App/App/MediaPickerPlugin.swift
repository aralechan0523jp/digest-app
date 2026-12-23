import Foundation
import UIKit
import Capacitor
import PhotosUI
import UniformTypeIdentifiers

/// 写真ライブラリのみを表示するファイル選択プラグイン。
/// PHPickerViewController を使うため「ビデオを撮る／写真を撮る」は表示されず、
/// 写真ライブラリへのアクセス許可も不要。
///
/// 選択確定後、ファイルのコピー（iCloud からのダウンロードを含む）が終わるまで
/// JS 側の Promise は返らない。その待ち時間が無反応に見えないよう、
/// 選択が確定した瞬間にネイティブ側で「読み込み中…」オーバーレイを即表示し、
/// JS 側の表示に引き継いだら `hideLoading` で消す。
@objc(MediaPickerPlugin)
public class MediaPickerPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "MediaPickerPlugin"
    public let jsName = "MediaPicker"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "pick", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "hideLoading", returnType: CAPPluginReturnPromise)
    ]

    private var savedCall: CAPPluginCall?
    private var pickingVideo = true

    // 読み込み中オーバーレイ（メインスレッドでのみ触る）
    private var loadingOverlay: UIView?
    private var progressView: UIProgressView?
    private var progressLabel: UILabel?
    private var loadProgresses: [Progress] = []
    private var progressTimer: Timer?
    private var loadingGeneration = 0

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

    /// JS 側の読み込み表示に引き継いだら呼ばれる。
    @objc func hideLoading(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            self?.removeLoadingOverlay()
            call.resolve()
        }
    }

    // MARK: - 読み込み中オーバーレイ

    /// 選択確定の瞬間に呼ぶ。ピッカーが閉じるアニメーションの下に置くので、
    /// 閉じ終わる前から「読み込み中…」が見える。キャンセル時は呼ばない。
    private func showLoadingOverlay(count: Int, isVideo: Bool) {
        removeLoadingOverlay()
        guard let presenter = bridge?.viewController else { return }

        let teal = UIColor(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0, alpha: 1.0)
        let dark = UIColor(red: 33.0 / 255.0, green: 51.0 / 255.0, blue: 47.0 / 255.0, alpha: 1.0)

        let overlay = UIView(frame: presenter.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = UIColor(red: 253.0 / 255.0, green: 246.0 / 255.0, blue: 231.0 / 255.0, alpha: 1.0)
        overlay.isAccessibilityElement = true
        overlay.accessibilityLabel = "読み込み中"

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = teal
        spinner.transform = CGAffineTransform(scaleX: 1.15, y: 1.15)
        spinner.startAnimating()

        let label = UILabel()
        label.text = "読み込み中…"
        label.font = UIFont.systemFont(ofSize: 16, weight: .heavy)
        label.textColor = dark

        let subLabel = UILabel()
        if isVideo {
            subLabel.text = count > 1 ? "\(count)本の動画を読み込んでいます" : "動画を読み込んでいます"
        } else {
            subLabel.text = count > 1 ? "\(count)枚の写真を読み込んでいます" : "写真を読み込んでいます"
        }
        subLabel.font = UIFont.systemFont(ofSize: 13)
        subLabel.textColor = UIColor(red: 90.0 / 255.0, green: 116.0 / 255.0, blue: 110.0 / 255.0, alpha: 1.0)

        let bar = UIProgressView(progressViewStyle: .default)
        bar.progressTintColor = teal
        bar.trackTintColor = UIColor(red: 207.0 / 255.0, green: 232.0 / 255.0, blue: 226.0 / 255.0, alpha: 1.0)
        bar.alpha = 0
        bar.layer.cornerRadius = 3
        bar.clipsToBounds = true
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.widthAnchor.constraint(equalToConstant: 200).isActive = true

        let percent = UILabel()
        percent.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        percent.textColor = teal
        percent.text = "0%"
        percent.alpha = 0

        let stack = UIStackView(arrangedSubviews: [spinner, label, subLabel, bar, percent])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.setCustomSpacing(8, after: label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: overlay.centerYAnchor)
        ])

        presenter.view.addSubview(overlay)
        presenter.view.bringSubviewToFront(overlay)

        loadingOverlay = overlay
        progressView = bar
        progressLabel = percent
        loadProgresses = []
        loadingGeneration += 1

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.updateProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    private func updateProgress() {
        guard loadingOverlay != nil else { return }
        let progresses = loadProgresses
        if progresses.isEmpty { return }
        var total = 0.0
        for progress in progresses {
            total += min(max(progress.fractionCompleted, 0.0), 1.0)
        }
        let average = total / Double(progresses.count)
        // 進捗が取れない（ローカルファイル等）間はバーは出さず、スピナーだけ回す
        if average > 0.01 {
            progressView?.alpha = 1
            progressLabel?.alpha = 1
            progressView?.setProgress(Float(average), animated: true)
            progressLabel?.text = "\(Int((average * 100).rounded()))%"
        }
    }

    private func removeLoadingOverlay() {
        progressTimer?.invalidate()
        progressTimer = nil
        loadProgresses = []
        loadingOverlay?.removeFromSuperview()
        loadingOverlay = nil
        progressView = nil
        progressLabel = nil
    }

    /// JS が `hideLoading` を呼び損ねても画面が固まらないよう、数秒で自動的に消す。
    /// （通常は JS 側表示が出た直後に `hideLoading` で消える）
    private func scheduleFailsafeHide() {
        let generation = loadingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self else { return }
            if self.loadingGeneration == generation {
                self.removeLoadingOverlay()
            }
        }
    }
}

extension MediaPickerPlugin: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        // コピーを待たず、選択が確定したこの瞬間に表示する（キャンセル時は出さない）
        if !results.isEmpty {
            showLoadingOverlay(count: results.count, isVideo: pickingVideo)
        }
        picker.dismiss(animated: true, completion: nil)
        guard let call = savedCall else {
            removeLoadingOverlay()
            return
        }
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
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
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
            // iCloud からのダウンロード進捗をオーバーレイのバーに反映する
            loadProgresses.append(progress)
        }

        group.notify(queue: .main) { [weak self] in
            let files = collected.keys.sorted().compactMap { collected[$0] }
            if files.isEmpty {
                self?.removeLoadingOverlay()
                call.reject("ファイルを読み込めませんでした")
            } else {
                // JS 側表示への引き継ぎを待つ（呼ばれなければ数秒で自動消去）
                self?.scheduleFailsafeHide()
                call.resolve(["files": files])
            }
        }
    }
}
