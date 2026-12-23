import Foundation
import Capacitor
import AVFoundation

/// ネイティブ書き出しプラグイン。
/// JS から渡されたセグメント（ファイルパス・開始・終了・速度）を
/// AVMutableComposition で直接つなぎ、倍速部分は時間圧縮して書き出す。
/// 再生録画ではないので冒頭の無音や速度切替の音切れが出ない。
@objc(DigestExportPlugin)
public class DigestExportPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "DigestExportPlugin"
    public let jsName = "DigestExport"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "export", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancel", returnType: CAPPluginReturnPromise)
    ]

    private var exportSession: AVAssetExportSession?
    private var progressTimer: Timer?

    @objc func cancel(_ call: CAPPluginCall) {
        exportSession?.cancelExport()
        call.resolve()
    }

    @objc func export(_ call: CAPPluginCall) {
        guard let json = call.getString("segmentsJson"),
              let data = json.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !raw.isEmpty else {
            call.reject("セグメントがありません")
            return
        }
        let width = call.getInt("width") ?? 1280
        let height = call.getInt("height") ?? 720
        let renderSize = CGSize(width: width, height: height)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                try self.runExport(call: call, segments: raw, renderSize: renderSize)
            } catch {
                call.reject("書き出しに失敗しました: \(error.localizedDescription)")
            }
        }
    }

    private func runExport(call: CAPPluginCall, segments: [[String: Any]], renderSize: CGSize) throws {
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "DigestExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "トラックを作れませんでした"])
        }

        var cursor = CMTime.zero
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var boundaries: [CMTime] = []
        var assetCache: [String: AVURLAsset] = [:]

        for seg in segments {
            guard let path = seg["path"] as? String,
                  let start = (seg["start"] as? NSNumber)?.doubleValue,
                  let end = (seg["end"] as? NSNumber)?.doubleValue,
                  let rate = (seg["rate"] as? NSNumber)?.doubleValue,
                  end > start, rate > 0 else { continue }

            let asset: AVURLAsset
            if let cached = assetCache[path] {
                asset = cached
            } else {
                asset = AVURLAsset(url: URL(fileURLWithPath: path))
                assetCache[path] = asset
            }
            guard let srcVideo = asset.tracks(withMediaType: .video).first else { continue }
            let srcAudio = asset.tracks(withMediaType: .audio).first

            let range = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                duration: CMTime(seconds: end - start, preferredTimescale: 600))
            try compVideo.insertTimeRange(range, of: srcVideo, at: cursor)
            if let srcAudio = srcAudio {
                try? compAudio.insertTimeRange(range, of: srcAudio, at: cursor)
            }
            let scaledDuration = CMTime(seconds: (end - start) / rate, preferredTimescale: 600)
            if rate != 1.0 {
                compVideo.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: scaledDuration)
                if srcAudio != nil {
                    compAudio.scaleTimeRange(CMTimeRange(start: cursor, duration: range.duration), toDuration: scaledDuration)
                }
            }

            // アスペクトフィット（回転込み）で中央配置
            let natural = srcVideo.naturalSize
            let pref = srcVideo.preferredTransform
            let display = natural.applying(pref)
            let dw = abs(display.width), dh = abs(display.height)
            let s = min(renderSize.width / max(dw, 1), renderSize.height / max(dh, 1))
            var t = pref.concatenating(CGAffineTransform(scaleX: s, y: s))
            t.tx += (renderSize.width - dw * s) / 2
            t.ty += (renderSize.height - dh * s) / 2

            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
            layer.setTransform(t, at: cursor)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: scaledDuration)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)

            cursor = CMTimeAdd(cursor, scaledDuration)
            boundaries.append(cursor)
        }

        guard cursor.seconds > 0.1 else {
            throw NSError(domain: "DigestExport", code: 2, userInfo: [NSLocalizedDescriptionKey: "有効な映像がありませんでした"])
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = instructions

        // 速度切替の境目で短く音量フェード（プチッという切れ目対策）
        let audioMix = AVMutableAudioMix()
        let params = AVMutableAudioMixInputParameters(track: compAudio)
        let fade = 0.12
        for b in boundaries.dropLast() {
            let t0 = CMTime(seconds: max(0, b.seconds - fade), preferredTimescale: 600)
            let t1 = CMTime(seconds: b.seconds + fade, preferredTimescale: 600)
            params.setVolumeRamp(fromStartVolume: 1.0, toEndVolume: 0.35,
                                 timeRange: CMTimeRange(start: t0, end: b))
            params.setVolumeRamp(fromStartVolume: 0.35, toEndVolume: 1.0,
                                 timeRange: CMTimeRange(start: b, end: t1))
        }
        audioMix.inputParameters = [params]

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("DigestExport", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true, attributes: nil)
        let outURL = outDir.appendingPathComponent("digest-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "DigestExport", code: 3, userInfo: [NSLocalizedDescriptionKey: "書き出しセッションを作れませんでした"])
        }
        session.outputURL = outURL
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        session.audioMix = audioMix
        session.audioTimePitchAlgorithm = .varispeed // 倍速部分はチップマンク音声
        session.shouldOptimizeForNetworkUse = true
        exportSession = session

        DispatchQueue.main.async { [weak self] in
            self?.progressTimer?.invalidate()
            self?.progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self = self, let s = self.exportSession else { return }
                self.notifyListeners("progress", data: ["value": Double(s.progress)])
            }
        }

        session.exportAsynchronously { [weak self] in
            DispatchQueue.main.async { self?.progressTimer?.invalidate() }
            switch session.status {
            case .completed:
                call.resolve(["path": outURL.path])
            case .cancelled:
                call.reject("キャンセルされました")
            default:
                call.reject("書き出しに失敗しました: \(session.error?.localizedDescription ?? "不明なエラー")")
            }
            self?.exportSession = nil
        }
    }
}
