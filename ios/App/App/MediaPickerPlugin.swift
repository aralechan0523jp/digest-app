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
    // 動画1本ごとに名前・進捗バー・％／✓ を並べ、全体進捗も出す。
    private var loadingOverlay: UIView?
    private var overallProgressView: UIProgressView?
    private var overallLabel: UILabel?
    private var rowProgressViews: [UIProgressView] = []
    private var rowStatusLabels: [UILabel] = []
    private var loadProgresses: [Progress?] = []
    private var loadCompleted: [Bool] = []
    private var loadFailed: [Bool] = []
    private var loadDisplayedFraction: [Double] = []
    private var loadingIsVideo = true
    private var progressTimer: Timer?
    private var loadingGeneration = 0
    private var loadCancelled = false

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
    /// 閉じ終わる前から読み込み表示が見える。キャンセル時は呼ばない。
    /// names は選択順の表示名（取れないものは「動画1」等を呼び出し側で入れる）。
    private func showLoadingOverlay(names: [String], isVideo: Bool) {
        removeLoadingOverlay()
        guard let presenter = bridge?.viewController, !names.isEmpty else { return }
        loadingIsVideo = isVideo

        let teal = UIColor(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0, alpha: 1.0)
        let dark = UIColor(red: 33.0 / 255.0, green: 51.0 / 255.0, blue: 47.0 / 255.0, alpha: 1.0)
        let subColor = UIColor(red: 90.0 / 255.0, green: 116.0 / 255.0, blue: 110.0 / 255.0, alpha: 1.0)
        let track = UIColor(red: 207.0 / 255.0, green: 232.0 / 255.0, blue: 226.0 / 255.0, alpha: 1.0)
        let line = UIColor(red: 231.0 / 255.0, green: 227.0 / 255.0, blue: 216.0 / 255.0, alpha: 1.0)

        let overlay = UIView(frame: presenter.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.backgroundColor = UIColor(red: 253.0 / 255.0, green: 246.0 / 255.0, blue: 231.0 / 255.0, alpha: 1.0)
        overlay.isAccessibilityElement = true
        overlay.accessibilityLabel = "読み込み中"

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.color = teal
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        let spinnerWrap = UIView()
        spinnerWrap.translatesAutoresizingMaskIntoConstraints = false
        spinnerWrap.heightAnchor.constraint(equalToConstant: 42).isActive = true
        spinnerWrap.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: spinnerWrap.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: spinnerWrap.centerYAnchor)
        ])

        let label = UILabel()
        label.text = "読み込み中…"
        label.font = UIFont.systemFont(ofSize: 18, weight: .heavy)
        label.textColor = dark
        label.textAlignment = .center

        let overall = UILabel()
        overall.font = UIFont.systemFont(ofSize: 13, weight: .bold)
        overall.textColor = subColor
        overall.textAlignment = .center
        overall.text = isVideo ? "0/\(names.count)本完了" : "0/\(names.count)枚完了"

        let overallBar = UIProgressView(progressViewStyle: .default)
        overallBar.progressTintColor = teal
        overallBar.trackTintColor = track
        overallBar.progress = 0
        overallBar.layer.cornerRadius = 3
        overallBar.clipsToBounds = true
        overallBar.translatesAutoresizingMaskIntoConstraints = false
        overallBar.heightAnchor.constraint(equalToConstant: 8).isActive = true

        // 動画1本ごとの行（多い時はスクロール）
        let listStack = UIStackView()
        listStack.axis = .vertical
        listStack.spacing = 8
        listStack.translatesAutoresizingMaskIntoConstraints = false

        rowProgressViews = []
        rowStatusLabels = []
        for (index, name) in names.enumerated() {
            let card = UIView()
            card.backgroundColor = .white
            card.layer.cornerRadius = 16
            card.layer.borderWidth = 1
            card.layer.borderColor = line.cgColor
            card.translatesAutoresizingMaskIntoConstraints = false
            card.heightAnchor.constraint(equalToConstant: 52).isActive = true

            let num = UILabel()
            num.text = "\(index + 1)"
            num.font = UIFont.systemFont(ofSize: 13, weight: .heavy)
            num.textColor = teal
            num.textAlignment = .center
            num.backgroundColor = UIColor(red: 230.0 / 255.0, green: 244.0 / 255.0, blue: 241.0 / 255.0, alpha: 1.0)
            num.layer.cornerRadius = 12
            num.clipsToBounds = true
            num.translatesAutoresizingMaskIntoConstraints = false

            let nameLabel = UILabel()
            nameLabel.text = name
            nameLabel.font = UIFont.systemFont(ofSize: 12, weight: .bold)
            nameLabel.textColor = dark
            nameLabel.lineBreakMode = .byTruncatingMiddle
            nameLabel.translatesAutoresizingMaskIntoConstraints = false

            let status = UILabel()
            status.text = "読み込み中…"
            status.font = UIFont.systemFont(ofSize: 12, weight: .bold)
            status.textColor = teal
            status.textAlignment = .right
            status.translatesAutoresizingMaskIntoConstraints = false
            status.setContentHuggingPriority(.required, for: .horizontal)
            status.setContentCompressionResistancePriority(.required, for: .horizontal)

            let bar = UIProgressView(progressViewStyle: .default)
            bar.progressTintColor = teal
            bar.trackTintColor = track
            bar.progress = 0
            bar.layer.cornerRadius = 3
            bar.clipsToBounds = true
            bar.translatesAutoresizingMaskIntoConstraints = false

            card.addSubview(num)
            card.addSubview(nameLabel)
            card.addSubview(status)
            card.addSubview(bar)
            NSLayoutConstraint.activate([
                num.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
                num.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                num.widthAnchor.constraint(equalToConstant: 24),
                num.heightAnchor.constraint(equalToConstant: 24),
                nameLabel.leadingAnchor.constraint(equalTo: num.trailingAnchor, constant: 7),
                nameLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
                status.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
                status.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
                status.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 8),
                bar.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
                bar.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 8),
                bar.heightAnchor.constraint(equalToConstant: 6)
            ])
            if index % 2 == 0 {
                let rowStack = UIStackView()
                rowStack.axis = .horizontal
                rowStack.spacing = 8
                rowStack.distribution = .fillEqually
                rowStack.addArrangedSubview(card)
                listStack.addArrangedSubview(rowStack)
            } else if let rowStack = listStack.arrangedSubviews.last as? UIStackView {
                rowStack.addArrangedSubview(card)
            }
            rowProgressViews.append(bar)
            rowStatusLabels.append(status)
        }

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = false
        scroll.addSubview(listStack)
        let listHeight = min(CGFloat((names.count + 1) / 2) * 60 - 8, 330)
        NSLayoutConstraint.activate([
            listStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            listStack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: max(listHeight, 52))
        ])

        // バナー広告モック（実広告は後でここへ）
        let banner = UIView()
        banner.backgroundColor = .white
        banner.layer.cornerRadius = 18
        banner.layer.borderWidth = 1.5
        banner.layer.borderColor = line.cgColor
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.heightAnchor.constraint(equalToConstant: 76).isActive = true
        let bannerTitle = UILabel()
        bannerTitle.text = "サボらんからのお知らせ"
        bannerTitle.font = UIFont.systemFont(ofSize: 14.5, weight: .bold)
        bannerTitle.textColor = dark
        bannerTitle.textAlignment = .center
        let bannerSub = UILabel()
        bannerSub.text = "ここにバナー広告が入ります"
        bannerSub.font = UIFont.systemFont(ofSize: 12, weight: .bold)
        bannerSub.textColor = subColor
        bannerSub.textAlignment = .center
        let bannerTag = UILabel()
        bannerTag.text = "広告"
        bannerTag.font = UIFont.systemFont(ofSize: 10.5, weight: .heavy)
        bannerTag.textColor = subColor
        bannerTag.textAlignment = .center
        bannerTag.layer.borderWidth = 1.5
        bannerTag.layer.borderColor = line.cgColor
        bannerTag.layer.cornerRadius = 10
        bannerTag.clipsToBounds = true
        bannerTag.translatesAutoresizingMaskIntoConstraints = false
        bannerTag.widthAnchor.constraint(equalToConstant: 52).isActive = true
        bannerTag.heightAnchor.constraint(equalToConstant: 21).isActive = true
        let bannerStack = UIStackView(arrangedSubviews: [bannerTag, bannerTitle, bannerSub])
        bannerStack.axis = .vertical
        bannerStack.alignment = .center
        bannerStack.spacing = 4
        bannerStack.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(bannerStack)
        NSLayoutConstraint.activate([
            bannerStack.centerXAnchor.constraint(equalTo: banner.centerXAnchor),
            bannerStack.centerYAnchor.constraint(equalTo: banner.centerYAnchor)
        ])

        let cancelBtn = UIButton(type: .system)
        cancelBtn.setTitle("やめる", for: .normal)
        cancelBtn.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .heavy)
        cancelBtn.setTitleColor(.white, for: .normal)
        cancelBtn.backgroundColor = teal
        cancelBtn.layer.cornerRadius = 24
        cancelBtn.layer.borderWidth = 0
        cancelBtn.layer.borderColor = line.cgColor
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        cancelBtn.heightAnchor.constraint(equalToConstant: 48).isActive = true
        cancelBtn.addTarget(self, action: #selector(cancelLoading), for: .touchUpInside)
        let spacer = UIView()
        let stack = UIStackView(arrangedSubviews: [spinnerWrap, label, overall, overallBar, scroll, spacer, cancelBtn, banner])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 12
        stack.setCustomSpacing(6, after: label)
        stack.setCustomSpacing(16, after: overallBar)
        stack.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(stack)
        // スピナーだけ中央寄せ（stack は .fill なので幅制約で中央に置く）
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 36),
            stack.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -24)
        ])

        presenter.view.addSubview(overlay)
        presenter.view.bringSubviewToFront(overlay)

        loadingOverlay = overlay
        overallProgressView = overallBar
        overallLabel = overall
        loadProgresses = Array(repeating: nil, count: names.count)
        loadCompleted = Array(repeating: false, count: names.count)
        loadFailed = Array(repeating: false, count: names.count)
        loadDisplayedFraction = Array(repeating: 0, count: names.count)
        loadingGeneration += 1

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.updateProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
        updateProgress()
    }

    /// 各ファイルの Progress を行に結び付ける（選択順の index）。
    private func setLoadProgress(_ progress: Progress, at index: Int) {
        guard index >= 0, index < loadProgresses.count else { return }
        loadProgresses[index] = progress
    }

    /// 1本のコピーが終わったら呼ぶ（どのスレッドからでも可）。
    private func markLoadFinished(at index: Int, success: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, index >= 0, index < self.loadCompleted.count else { return }
            if success {
                self.loadCompleted[index] = true
            } else {
                self.loadFailed[index] = true
            }
            self.updateProgress()
        }
    }

    private func updateProgress() {
        guard loadingOverlay != nil, !rowProgressViews.isEmpty else { return }
        let count = rowProgressViews.count
        let unit = loadingIsVideo ? "本" : "枚"
        var doneCount = 0
        var fractionSum = 0.0
        var anyMeasured = false
        // 1本ずつ読み込むので、進捗表示は今の1本だけ。待機中は空のままにする
        let activeIndex = (0..<count).first { !loadCompleted[$0] && !loadFailed[$0] }
        for index in 0..<count {
            let bar = rowProgressViews[index]
            let status = rowStatusLabels[index]
            if loadCompleted[index] {
                doneCount += 1
                fractionSum += 1.0
                anyMeasured = true
                bar.setProgress(1, animated: true)
                status.text = "✓"
                status.font = UIFont.systemFont(ofSize: 16, weight: .heavy)
            } else if loadFailed[index] {
                doneCount += 1
                fractionSum += 1.0
                bar.setProgress(1, animated: true)
                status.text = "読み込めませんでした"
                status.font = UIFont.systemFont(ofSize: 11, weight: .bold)
                status.textColor = UIColor(red: 192.0 / 255.0, green: 57.0 / 255.0, blue: 43.0 / 255.0, alpha: 1.0)
            } else if let progress = loadProgresses[index],
                      progress.fractionCompleted > 0.01 {
                // 進捗が前後しても、表示は戻さない
                let fraction = max(loadDisplayedFraction[index],
                                   min(max(progress.fractionCompleted, 0.0), 1.0))
                loadDisplayedFraction[index] = fraction
                fractionSum += fraction
                anyMeasured = true
                bar.setProgress(Float(fraction), animated: true)
                status.text = "\(Int((fraction * 100).rounded()))%"
            } else if index == activeIndex {
                fractionSum += loadDisplayedFraction[index]
                bar.setProgress(Float(loadDisplayedFraction[index]), animated: true)
                status.text = "読み込み中…"
            } else {
                bar.setProgress(0, animated: false)
                status.text = "待機中"
            }
        }
        let overallFraction = fractionSum / Double(count)
        overallProgressView?.setProgress(Float(overallFraction), animated: true)
        if anyMeasured {
            overallLabel?.text = "\(doneCount)/\(count)\(unit)完了 ・ 全体 \(Int((overallFraction * 100).rounded()))%"
        } else {
            overallLabel?.text = "\(doneCount)/\(count)\(unit)完了"
        }
    }

    private func removeLoadingOverlay() {
        progressTimer?.invalidate()
        progressTimer = nil
        loadProgresses = []
        loadCompleted = []
        loadFailed = []
        loadDisplayedFraction = []
        rowProgressViews = []
        rowStatusLabels = []
        loadingOverlay?.removeFromSuperview()
        loadingOverlay = nil
        overallProgressView = nil
        overallLabel = nil
    }

    @objc private func cancelLoading() {
        loadCancelled = true
        loadProgresses.forEach { $0?.cancel() }
        removeLoadingOverlay()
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
            let names = results.enumerated().map { index, result -> String in
                if let suggested = result.itemProvider.suggestedName, !suggested.isEmpty {
                    return (suggested as NSString).lastPathComponent
                }
                return pickingVideo ? "動画\(index + 1)" : "写真\(index + 1)"
            }
            loadCancelled = false
            showLoadingOverlay(names: names, isVideo: pickingVideo)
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
        // 追加選択で前回の動画ファイルまで消してしまうため、掃除は起動時だけにする

        var collected: [Int: [String: String]] = [:]
        let lock = NSLock()
        let group = DispatchGroup()

        // 並列コピーは途中でアプリを落とすと次回その動画が進まなくなることがあるため、1本ずつ順番に読み込む
        func loadOne(_ index: Int, attempt: Int) {
            if loadCancelled || index >= results.count { return }
            let result = results[index]
            let provider = result.itemProvider
            let typeId = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: baseType) ?? false })
                ?? baseType.identifier
            group.enter()
            var finished = false
            var progressRef: Progress? = nil
            // 進捗が止まったらキャンセルして1回だけやり直す（無限に3%で止まる対策）
            let watchdog = DispatchWorkItem {
                if !finished {
                    progressRef?.cancel()
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 25, execute: watchdog)
            let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { [weak self] url, _ in
                watchdog.cancel()
                if finished { group.leave(); return }
                finished = true
                defer { group.leave() }
                guard let url = url else {
                    if attempt == 0 {
                        loadOne(index, attempt: 1)
                    } else {
                        self?.markLoadFinished(at: index, success: false)
                        loadOne(index + 1, attempt: 0)
                    }
                    return
                }
                var name = provider.suggestedName ?? url.lastPathComponent
                name = (name as NSString).lastPathComponent
                if name.isEmpty { name = "file" }
                if (name as NSString).pathExtension.isEmpty {
                    let ext = UTType(typeId)?.preferredFilenameExtension ?? (isVideo ? "mov" : "jpg")
                    name += "." + ext
                }
                let dest = sessionDir.appendingPathComponent("\(index)-\(name)")
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: url, to: dest)
                } catch {
                    self?.markLoadFinished(at: index, success: false)
                    loadOne(index + 1, attempt: 0)
                    return
                }
                let mime = UTType(typeId)?.preferredMIMEType
                    ?? UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType
                    ?? (isVideo ? "video/quicktime" : "image/jpeg")
                lock.lock()
                collected[index] = ["path": dest.path, "name": name, "mime": mime]
                lock.unlock()
                self?.markLoadFinished(at: index, success: true)
                loadOne(index + 1, attempt: 0)
            }
            progressRef = progress
            setLoadProgress(progress, at: index)
        }
        loadOne(0, attempt: 0)

        group.notify(queue: .main) { [weak self] in
            let files = collected.keys.sorted().compactMap { collected[$0] }
            if files.isEmpty {
                self?.removeLoadingOverlay()
                call.reject(self?.loadCancelled == true ? "キャンセルしました" : "ファイルを読み込めませんでした")
            } else {
                // JS 側表示への引き継ぎを待つ（呼ばれなければ数秒で自動消去）
                self?.scheduleFailsafeHide()
                call.resolve(["files": files])
            }
        }
    }
}
