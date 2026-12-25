import AppKit
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
import ServiceManagement
import notify

// MARK: - Logging

func slimLog(_ msg: String) {
    let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SlimShot.log")
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(msg)\n"
    guard let data = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: logURL.path),
       let fh = try? FileHandle(forWritingTo: logURL) {
        fh.seekToEndOfFile()
        fh.write(data)
        try? fh.close()
    } else {
        try? data.write(to: logURL)
    }
}

// MARK: - Preferences & Distributed Sync

final class Prefs {
    static let appID: CFString = "com.gabriel.slimshot" as CFString
    static let changedNotification = Notification.Name("com.gabriel.slimshot.prefsChanged")
    static let audioTestNotification = Notification.Name("com.gabriel.slimshot.daemonAudioTest")

    private func sync() {
        CFPreferencesAppSynchronize(Prefs.appID)
    }

    var fps: Int {
        get {
            sync()
            if let num = CFPreferencesCopyAppValue("fps" as CFString, Prefs.appID) as? NSNumber {
                return (num.intValue == 60) ? 60 : 30
            }
            return 30
        }
        set {
            let v = (newValue == 60) ? 60 : 30
            CFPreferencesSetAppValue("fps" as CFString, v as CFNumber, Prefs.appID)
            sync()
        }
    }

    var recordSystemAudio: Bool {
        get {
            sync()
            if let val = CFPreferencesCopyAppValue("recordSystemAudio" as CFString, Prefs.appID) as? NSNumber {
                return val.boolValue
            }
            return true
        }
        set {
            CFPreferencesSetAppValue("recordSystemAudio" as CFString, newValue as CFBoolean, Prefs.appID)
            sync()
        }
    }

    var audioPreflightDone: Bool {
        get {
            sync()
            if let val = CFPreferencesCopyAppValue("audioPreflightDone" as CFString, Prefs.appID) as? NSNumber {
                return val.boolValue
            }
            return false
        }
        set {
            CFPreferencesSetAppValue("audioPreflightDone" as CFString, newValue as CFBoolean, Prefs.appID)
            sync()
        }
    }

    var suppressLoginPrompt: Bool {
        get {
            sync()
            if let val = CFPreferencesCopyAppValue("suppressLoginPrompt" as CFString, Prefs.appID) as? NSNumber {
                return val.boolValue
            }
            return false
        }
        set {
            CFPreferencesSetAppValue("suppressLoginPrompt" as CFString, newValue as CFBoolean, Prefs.appID)
            sync()
        }
    }

    var enabled: Bool {
        get {
            sync()
            if let val = CFPreferencesCopyAppValue("enabled" as CFString, Prefs.appID) as? NSNumber {
                return val.boolValue
            }
            return true
        }
        set {
            CFPreferencesSetAppValue("enabled" as CFString, newValue as CFBoolean, Prefs.appID)
            sync()
        }
    }

    var copyToClipboard: Bool {
        get {
            sync()
            if let val = CFPreferencesCopyAppValue("copyToClipboard" as CFString, Prefs.appID) as? NSNumber {
                return val.boolValue
            }
            return false
        }
        set {
            CFPreferencesSetAppValue("copyToClipboard" as CFString, newValue as CFBoolean, Prefs.appID)
            sync()
        }
    }

    var crf: Float {
        get {
            sync()
            if let num = CFPreferencesCopyAppValue("crf" as CFString, Prefs.appID) as? NSNumber {
                let v = num.floatValue
                return (v >= 14.0 && v <= 35.0) ? v : 21.5
            }
            return 21.5
        }
        set {
            CFPreferencesSetAppValue("crf" as CFString, newValue as CFNumber, Prefs.appID)
            sync()
        }
    }

    var lastSummary: String? {
        get {
            sync()
            return CFPreferencesCopyAppValue("lastSummary" as CFString, Prefs.appID) as? String
        }
        set {
            CFPreferencesSetAppValue("lastSummary" as CFString, newValue as CFString?, Prefs.appID)
            sync()
        }
    }

    var lastOutputPath: String? {
        get {
            sync()
            return CFPreferencesCopyAppValue("lastOutputPath" as CFString, Prefs.appID) as? String
        }
        set {
            CFPreferencesSetAppValue("lastOutputPath" as CFString, newValue as CFString?, Prefs.appID)
            sync()
        }
    }
}

// MARK: - Extended Attributes Helper

enum XAttr {
    static let screenRecording = "com.apple.metadata:kMDItemIsScreenRecording"
    static let processed = "com.gabriel.slimshot.processed"

    static func has(_ name: String, at path: String) -> Bool {
        return getxattr(path, name, nil, 0, 0, 0) >= 0
    }

    static func get(_ name: String, at path: String) -> Data? {
        let len = getxattr(path, name, nil, 0, 0, 0)
        guard len > 0 else { return nil }
        var data = Data(count: len)
        let readLen = data.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, len, 0, 0)
        }
        return readLen >= 0 ? data : nil
    }

    static func set(_ name: String, data: Data, at path: String) {
        _ = data.withUnsafeBytes { ptr in
            setxattr(path, name, ptr.baseAddress, data.count, 0, 0)
        }
    }
}

// MARK: - Captured System Audio Buffer Metadata

struct CapturedSysAudio {
    let pcmURL: URL
    let sampleRate: Int
    let durationSec: Double
    let startUnixSec: Double
    let stoppedAt: Date
}

// MARK: - WindowServer Helpers for Screenshot.app Detection

enum ScreenshotWindows {
    static let validOwners: Set<String> = ["screencaptureui", "Screenshot", "screencapture"]

    struct ToolbarMatch {
        let cgBounds: CGRect
        let layer: Int
    }

    struct Snapshot {
        let scPID: Int32
        let uiPID: Int32
        let toolbar: ToolbarMatch?
        let hasCanvasOverlay: Bool
        let maxCaptureLayer: Int
        let overlayIsOnScreen: Bool
        let overlayOccludedInZOrder: Bool
    }

    // Fast-gated by 12-microsecond BSD sysctl: NEVER touches WindowServer unless screencapture or screencaptureui is actually running!
    static func inspect(overlayWindowNumber: Int = 0) -> Snapshot {
        var scPID: Int32 = 0
        var uiPID: Int32 = 0
        slimshot_get_screencapture_pids(&scPID, &uiPID)
        if scPID == 0 && uiPID == 0 {
            return Snapshot(
                scPID: 0,
                uiPID: 0,
                toolbar: nil,
                hasCanvasOverlay: false,
                maxCaptureLayer: 0,
                overlayIsOnScreen: false,
                overlayOccludedInZOrder: false
            )
        }

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return Snapshot(
                scPID: scPID,
                uiPID: uiPID,
                toolbar: nil,
                hasCanvasOverlay: false,
                maxCaptureLayer: 0,
                overlayIsOnScreen: false,
                overlayOccludedInZOrder: false
            )
        }

        let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))
        var best: ToolbarMatch?
        var hasOverlay = false
        var maxCapLayer = 0
        var sawOverlay = false
        var sawNonCursorWindowBeforeOverlay = false

        // CGWindowListCopyWindowInfo returns windows in strict front-to-back compositing order.
        for info in list {
            let winNum = (info[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0

            if overlayWindowNumber > 0 {
                if winNum == overlayWindowNumber {
                    sawOverlay = true
                } else if !sawOverlay && alpha > 0.01 && layer < cursorLevel {
                    sawNonCursorWindowBeforeOverlay = true
                }
            }

            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
            guard (scPID > 0 && pid == scPID) || (uiPID > 0 && pid == uiPID) || validOwners.contains(owner) else {
                continue
            }
            guard alpha > 0.05 else { continue }
            if layer > maxCapLayer {
                maxCapLayer = layer
            }
            guard let bDict = info[kCGWindowBounds as String] as? NSDictionary else { continue }
            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(bDict, &rect) else { continue }

            if rect.minY > 40 && rect.width >= 40 && rect.height >= 20 {
                hasOverlay = true
            }

            guard rect.width >= 200, rect.width <= 980,
                  rect.height >= 30, rect.height <= 115,
                  (rect.width / rect.height) >= 2.6,
                  rect.minY > 40 else {
                continue
            }

            if let cur = best {
                if layer > cur.layer || (layer == cur.layer && abs(rect.height - 58) < abs(cur.cgBounds.height - 58)) {
                    best = ToolbarMatch(cgBounds: rect, layer: layer)
                }
            } else {
                best = ToolbarMatch(cgBounds: rect, layer: layer)
            }
        }
        return Snapshot(
            scPID: scPID,
            uiPID: uiPID,
            toolbar: best,
            hasCanvasOverlay: hasOverlay,
            maxCaptureLayer: maxCapLayer,
            overlayIsOnScreen: sawOverlay,
            overlayOccludedInZOrder: sawOverlay && sawNonCursorWindowBeforeOverlay
        )
    }
}

// MARK: - Live System Audio Session Coordinator (Zero Polling Timers via kqueue EVFILT_PROC)

final class SystemAudioCoordinator {
    private let prefs: Prefs
    private let lock = NSLock()
    private var activeRecorder: OpaquePointer?
    private var activePCMURL: URL?
    private var procExitSource: DispatchSourceProcess?
    private var lastCompleted: CapturedSysAudio?
    var onCaptureStopped: (() -> Void)?

    init(prefs: Prefs) {
        self.prefs = prefs
    }

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeRecorder != nil
    }

    func startCaptureForProcess(scPID: Int32) {
        guard prefs.enabled && prefs.recordSystemAudio && scPID > 0 else { return }
        lock.lock()
        if activeRecorder != nil {
            lock.unlock()
            return
        }
        if let old = lastCompleted {
            try? FileManager.default.removeItem(at: old.pcmURL)
            lastCompleted = nil
        }

        let tmpURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("slimshot_sysaudio_\(UUID().uuidString).pcm")
        guard let rec = slimshot_sysaudio_start(tmpURL.path) else {
            lock.unlock()
            slimLog("System audio tap failed to start")
            return
        }
        activeRecorder = rec
        activePCMURL = tmpURL
        lock.unlock()

        slimLog("System audio tap STARTED (scPID=\(scPID))")

        // Attach zero-CPU kernel kqueue process-exit watcher directly to /usr/sbin/screencapture!
        procExitSource?.cancel()
        let src = DispatchSource.makeProcessSource(identifier: pid_t(scPID), eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            self?.procExitSource?.cancel()
            self?.procExitSource = nil
            _ = self?.stopCaptureIfRunning()
        }
        procExitSource = src
        src.resume()

        // Guard against race if process exited right as we attached kqueue
        if kill(pid_t(scPID), 0) != 0 && errno == ESRCH {
            procExitSource?.cancel()
            procExitSource = nil
            _ = stopCaptureIfRunning()
        }
    }

    @discardableResult
    func stopCaptureIfRunning() -> CapturedSysAudio? {
        lock.lock()
        guard let rec = activeRecorder, let url = activePCMURL else {
            let existing = lastCompleted
            lock.unlock()
            return existing
        }
        activeRecorder = nil
        activePCMURL = nil
        lock.unlock()

        procExitSource?.cancel()
        procExitSource = nil

        var sr: Int32 = 0
        var dur: Double = 0.0
        var startUnix: Double = 0.0
        var peak: Float = 0.0
        slimshot_sysaudio_stop(rec, &sr, &dur, &startUnix, &peak)
        let captured = CapturedSysAudio(
            pcmURL: url,
            sampleRate: Int(sr),
            durationSec: dur,
            startUnixSec: startUnix,
            stoppedAt: Date()
        )
        slimLog(String(format: "System audio tap STOPPED (%.2fs @ %dHz, startUnix=%.3f, peak=%.6f)", dur, sr, startUnix, peak))

        lock.lock()
        lastCompleted = captured
        lock.unlock()

        let stoppedCallback = onCaptureStopped
        DispatchQueue.main.async {
            stoppedCallback?()
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90.0) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            if let cur = self.lastCompleted, cur.pcmURL == url {
                try? FileManager.default.removeItem(at: cur.pcmURL)
                self.lastCompleted = nil
            }
            self.lock.unlock()
        }
        return captured
    }

    func runDaemonSelfTest() {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("slimshot_daemon_selftest.pcm")
        guard let r = slimshot_sysaudio_start(tmp.path) else {
            slimLog("DAEMON_AUDIO_TEST: start failed")
            return
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.55) {
            var sr: Int32 = 0
            var dur: Double = 0.0
            var startUnix: Double = 0.0
            var peak: Float = 0.0
            slimshot_sysaudio_stop(r, &sr, &dur, &startUnix, &peak)
            try? FileManager.default.removeItem(at: tmp)
            slimLog(String(format: "DAEMON_AUDIO_TEST: sr=%d dur=%.3fs startUnix=%.3f peak=%.7f", sr, dur, startUnix, peak))
        }
    }

    func consumeCapturedAudioForFinalizedMOV() -> CapturedSysAudio? {
        if isRecording {
            _ = stopCaptureIfRunning()
        }
        lock.lock()
        defer { lock.unlock() }
        guard let cap = lastCompleted else { return nil }
        lastCompleted = nil
        if Date().timeIntervalSince(cap.stoppedAt) <= 90.0 && cap.durationSec > 0.05 && cap.sampleRate > 0 {
            return cap
        }
        try? FileManager.default.removeItem(at: cap.pcmURL)
        return nil
    }
}

// MARK: - Transcode Runner (C Engine + Portable FFmpeg Fallback)

struct CompressionResult {
    let outputURL: URL
    let inputBytes: Int64
    let outputBytes: Int64
    let elapsedSec: Double
    let fps: Int
    let includedSysAudio: Bool
}

enum Transcoder {
    static let inProgressDirName = "slimshot-in-progress"

    static func compressFile(
        at inputURL: URL,
        destinationMP4: URL,
        fps: Int,
        crf: Float,
        sysAudio: CapturedSysAudio?,
        trashOriginal: Bool
    ) throws -> CompressionResult {
        let fm = FileManager.default
        defer {
            if let sa = sysAudio {
                try? fm.removeItem(at: sa.pcmURL)
            }
        }

        let inAttrs = try fm.attributesOfItem(atPath: inputURL.path)
        let inSize = (inAttrs[.size] as? NSNumber)?.int64Value ?? 0
        let creationDate = inAttrs[.creationDate] as? Date
        let modDate = inAttrs[.modificationDate] as? Date
        let srAttr = XAttr.get(XAttr.screenRecording, at: inputURL.path)

        let parentDir = destinationMP4.deletingLastPathComponent()
        let stagingRoot = parentDir.appendingPathComponent(inProgressDirName, isDirectory: true)
        let jobDir = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: jobDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: jobDir)
            if let items = try? fm.contentsOfDirectory(atPath: stagingRoot.path),
               items.filter({ $0 != ".DS_Store" }).isEmpty {
                try? fm.removeItem(at: stagingRoot)
            }
        }

        let workingInputURL: URL
        if trashOriginal && inputURL.deletingLastPathComponent().standardizedFileURL == parentDir.standardizedFileURL {
            let stagedIn = jobDir.appendingPathComponent(inputURL.lastPathComponent)
            try fm.moveItem(at: inputURL, to: stagedIn)
            workingInputURL = stagedIn
        } else {
            workingInputURL = inputURL
        }

        let tempOutURL = jobDir.appendingPathComponent("encoded.mp4")
        let t0 = CFAbsoluteTimeGetCurrent()
        var stats = SlimShotStats()

        var rc: Int32
        if let sa = sysAudio {
            rc = slimshot_transcode(workingInputURL.path, tempOutURL.path, Int32(fps), crf, sa.pcmURL.path, Int32(sa.sampleRate), sa.startUnixSec, &stats)
        } else {
            rc = slimshot_transcode(workingInputURL.path, tempOutURL.path, Int32(fps), crf, nil, 0, 0.0, &stats)
        }

        if rc != 0 {
            rc = runFFmpegFallback(input: workingInputURL.path, output: tempOutURL.path, fps: fps, crf: crf, sysAudio: sysAudio)
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        let outSize = ((try? fm.attributesOfItem(atPath: tempOutURL.path)[.size] as? NSNumber)?.int64Value) ?? 0

        guard rc == 0, outSize > 0 else {
            if workingInputURL != inputURL, !fm.fileExists(atPath: inputURL.path) {
                try? fm.moveItem(at: workingInputURL, to: inputURL)
            }
            XAttr.set(XAttr.processed, data: Data("skip".utf8), at: inputURL.path)
            throw NSError(domain: "SlimShot", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Transcode failed (rc=\(rc))"])
        }

        var newAttrs: [FileAttributeKey: Any] = [:]
        if let c = creationDate { newAttrs[.creationDate] = c }
        if let m = modDate { newAttrs[.modificationDate] = m }
        if !newAttrs.isEmpty {
            try? fm.setAttributes(newAttrs, ofItemAtPath: tempOutURL.path)
        }
        if let sr = srAttr {
            XAttr.set(XAttr.screenRecording, data: sr, at: tempOutURL.path)
        }
        XAttr.set(XAttr.processed, data: Data("1".utf8), at: tempOutURL.path)

        var finalDest = destinationMP4
        if fm.fileExists(atPath: finalDest.path) {
            let base = destinationMP4.deletingPathExtension().lastPathComponent
            finalDest = parentDir.appendingPathComponent("\(base) (slim).mp4")
            try? fm.removeItem(at: finalDest)
        }
        try fm.moveItem(at: tempOutURL, to: finalDest)

        if trashOriginal {
            try? fm.trashItem(at: workingInputURL, resultingItemURL: nil)
        }

        return CompressionResult(
            outputURL: finalDest,
            inputBytes: inSize,
            outputBytes: outSize,
            elapsedSec: stats.elapsed_sec > 0 ? stats.elapsed_sec : elapsed,
            fps: fps,
            includedSysAudio: sysAudio != nil
        )
    }

    private static func findFFmpegBinary() -> String? {
        let fm = FileManager.default
        for path in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"] where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let p = "\(dir)/ffmpeg"
                if fm.isExecutableFile(atPath: p) { return p }
            }
        }
        return nil
    }

    private static func runFFmpegFallback(input: String, output: String, fps: Int, crf: Float, sysAudio: CapturedSysAudio?) -> Int32 {
        guard let ff = findFFmpegBinary() else { return -99 }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ff)
        let vf = "fps=\(fps),scale='if(gt(iw,1600),trunc(iw/4)*2,trunc(iw/2)*2)':'if(gt(iw,1600),trunc(ih/4)*2,trunc(ih/2)*2)'"
        var args = ["-y", "-hide_banner", "-loglevel", "error", "-i", input]
        if let sa = sysAudio {
            args += ["-f", "f32le", "-ar", "\(sa.sampleRate)", "-ac", "2", "-i", sa.pcmURL.path]
            args += ["-map", "0:v:0", "-map", "1:a:0"]
        } else {
            args += ["-map", "0:v:0", "-map", "0:a?"]
        }
        args += [
            "-vf", vf,
            "-c:v", "libx264", "-preset", "veryfast", "-crf", String(format: "%.1f", crf),
            "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "160k",
            "-shortest",
            "-movflags", "+faststart",
            output
        ]
        proc.arguments = args
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -98
        }
    }
}

// MARK: - Notch Ear (Notched Macs) & Top-Bezel Mini-Tab (Un-notched Macs / External Displays)

enum BezelTabStyle: Equatable {
    case notchRightEar(overlap: CGFloat, topFillet: CGFloat)
    case topCenterTab(topFillet: CGFloat)
}

final class ClickThroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Prevent AppKit from ever clamping our top-bezel / notch ear below the menu bar on display or space changes.
        return frameRect
    }
}

final class NotchEarView: NSView {
    var fps: Int = 30 { didSet { needsDisplay = true } }
    var sysAudioOn: Bool = true { didSet { needsDisplay = true } }
    var isEnabled: Bool = true { didSet { needsDisplay = true } }
    var pulseProgress: CGFloat = 0.0 { didSet { needsDisplay = true } }
    var style: BezelTabStyle = .notchRightEar(overlap: 12, topFillet: 8) { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let W = bounds.width
        let H = bounds.height
        guard W > 10, H > 10 else { return }

        let path = NSBezierPath()
        let contentRect: NSRect

        switch style {
        case let .notchRightEar(overlap, topFillet):
            let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            // Window height is notchH + 1pt; inset bottom by 1pt - 0.5px (0.75pt on 2x Retina -> notchH + 0.25pt)
            // to land flush with the physical notch edge after DCP scaled-display resampling.
            let bottomY = max(0.0, 1.0 - (0.5 / scale))
            let effH = H - bottomY
            let bodyRight = W - topFillet
            let bottomR = min(10.0, effH * 0.34)

            path.move(to: NSPoint(x: 0, y: H))
            path.line(to: NSPoint(x: W, y: H))
            path.curve(
                to: NSPoint(x: bodyRight, y: H - topFillet),
                controlPoint1: NSPoint(x: bodyRight + topFillet * 0.18, y: H),
                controlPoint2: NSPoint(x: bodyRight, y: H - topFillet * 0.18)
            )
            path.line(to: NSPoint(x: bodyRight, y: bottomY + bottomR))
            path.curve(
                to: NSPoint(x: bodyRight - bottomR, y: bottomY),
                controlPoint1: NSPoint(x: bodyRight, y: bottomY + bottomR * 0.44),
                controlPoint2: NSPoint(x: bodyRight - bottomR * 0.44, y: bottomY)
            )
            path.line(to: NSPoint(x: 0, y: bottomY))
            path.close()

            contentRect = NSRect(x: overlap, y: bottomY, width: bodyRight - overlap - 2.0, height: effH)

        case let .topCenterTab(topFillet):
            let bodyLeft = topFillet
            let bodyRight = W - topFillet
            let bottomR = min(8.5, H * 0.38)

            path.move(to: NSPoint(x: 0, y: H))
            path.line(to: NSPoint(x: W, y: H))
            path.curve(
                to: NSPoint(x: bodyRight, y: H - topFillet),
                controlPoint1: NSPoint(x: bodyRight + topFillet * 0.18, y: H),
                controlPoint2: NSPoint(x: bodyRight, y: H - topFillet * 0.18)
            )
            path.line(to: NSPoint(x: bodyRight, y: bottomR))
            path.curve(
                to: NSPoint(x: bodyRight - bottomR, y: 0),
                controlPoint1: NSPoint(x: bodyRight, y: bottomR * 0.44),
                controlPoint2: NSPoint(x: bodyRight - bottomR * 0.44, y: 0)
            )
            path.line(to: NSPoint(x: bodyLeft + bottomR, y: 0))
            path.curve(
                to: NSPoint(x: bodyLeft, y: bottomR),
                controlPoint1: NSPoint(x: bodyLeft + bottomR * 0.44, y: 0),
                controlPoint2: NSPoint(x: bodyLeft, y: bottomR * 0.44)
            )
            path.line(to: NSPoint(x: bodyLeft, y: H - topFillet))
            path.curve(
                to: NSPoint(x: 0, y: H),
                controlPoint1: NSPoint(x: bodyLeft, y: H - topFillet * 0.18),
                controlPoint2: NSPoint(x: bodyLeft - topFillet * 0.18, y: H)
            )
            path.close()

            contentRect = NSRect(x: bodyLeft, y: 0, width: bodyRight - bodyLeft, height: H)
        }

        NSColor.black.setFill()
        path.fill()

        if pulseProgress > 0.01 {
            let pillRect = contentRect.insetBy(dx: 5.0, dy: max(3.5, H * 0.16))
            let pill = NSBezierPath(roundedRect: pillRect, xRadius: pillRect.height / 2.0, yRadius: pillRect.height / 2.0)
            NSColor(calibratedWhite: 1.0, alpha: 0.22 * pulseProgress).setFill()
            pill.fill()
        }

        // Layout: [ ⌥ 30 | ⌃ 🔊 ]
        let fontSize: CGFloat = (H >= 28) ? 12.2 : 11.2
        let symSize: CGFloat = (H >= 28) ? 10.8 : 10.0
        let symFont = NSFont.systemFont(ofSize: symSize, weight: .medium)
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)

        let symAlpha: CGFloat = isEnabled ? 0.56 : 0.30
        let numAlpha: CGFloat = isEnabled ? 0.96 : 0.40
        let audAlpha: CGFloat = !isEnabled ? 0.30 : (sysAudioOn ? 0.94 : 0.36)

        let symAttrs: [NSAttributedString.Key: Any] = [
            .font: symFont,
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: symAlpha)
        ]
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: numFont,
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: numAlpha)
        ]
        let ctrlAttrs: [NSAttributedString.Key: Any] = [
            .font: symFont,
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: isEnabled ? (sysAudioOn ? 0.56 : 0.32) : 0.28)
        ]

        let optStr = "⌥" as NSString
        let numStr = (isEnabled ? "\(fps)" : "off") as NSString
        let ctrlStr = "⌃" as NSString

        let optSz = optStr.size(withAttributes: symAttrs)
        let numSz = numStr.size(withAttributes: numAttrs)
        let ctrlSz = ctrlStr.size(withAttributes: ctrlAttrs)
        let iconSide: CGFloat = (H >= 28) ? 12.0 : 11.0

        let pairGap: CGFloat = 3.0
        let sectionGap: CGFloat = 8.5

        let leftW = optSz.width + pairGap + numSz.width
        let rightW = ctrlSz.width + 2.5 + iconSide
        let totalW = leftW + sectionGap + rightW

        var curX = round(contentRect.midX - totalW / 2.0)

        // Draw "⌥ 30"
        optStr.draw(at: NSPoint(x: curX, y: round(contentRect.midY - optSz.height / 2.0 + 0.5)), withAttributes: symAttrs)
        curX += optSz.width + pairGap
        numStr.draw(at: NSPoint(x: curX, y: round(contentRect.midY - numSz.height / 2.0)), withAttributes: numAttrs)
        curX += numSz.width

        // Hairline divider
        let divX = round(curX + sectionGap / 2.0) + 0.5
        let divH: CGFloat = min(11.0, H * 0.38)
        let div = NSBezierPath()
        div.move(to: NSPoint(x: divX, y: contentRect.midY - divH / 2.0))
        div.line(to: NSPoint(x: divX, y: contentRect.midY + divH / 2.0))
        NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
        div.lineWidth = 1.0
        div.stroke()

        curX += sectionGap

        // Draw "⌃" + SF Symbol speaker icon
        ctrlStr.draw(at: NSPoint(x: curX, y: round(contentRect.midY - ctrlSz.height / 2.0 - 0.5)), withAttributes: ctrlAttrs)
        curX += ctrlSz.width + 2.5

        let spkName = sysAudioOn ? "speaker.wave.2.fill" : "speaker.slash.fill"
        let cfg = NSImage.SymbolConfiguration(pointSize: iconSide - 1.5, weight: .semibold)
        if let baseImg = NSImage(systemSymbolName: spkName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            let iconRect = NSRect(
                x: curX,
                y: round(contentRect.midY - iconSide / 2.0),
                width: iconSide,
                height: iconSide
            )
            let tinted = NSImage(size: baseImg.size, flipped: false) { r in
                baseImg.draw(in: r)
                NSColor(calibratedWhite: 1.0, alpha: audAlpha).setFill()
                r.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: iconRect)
        }
    }
}

final class NotchIndicatorController {
    private let prefs: Prefs
    private let audioCoordinator: SystemAudioCoordinator
    var onToolbarClosed: (() -> Void)?
    private var panel: ClickThroughPanel!
    private var earView: NotchEarView!
    private var trackTimer: Timer?
    private var pulseTimer: Timer?
    private var burstDeadline: CFAbsoluteTime = 0
    private var isToolbarVisible = false
    private var sawToolbarSinceWake = false
    private var postToolbarTicks = 0
    private var offScreenVisibleTicks = 0
    private var currentAnchorRect: NSRect = .zero

    private var wasCmdShiftHeld = false
    private var optionTapArmed = false
    private var optionDownTimestamp: CFAbsoluteTime = 0
    private var ctrlTapArmed = false
    private var ctrlDownTimestamp: CFAbsoluteTime = 0

    private var flagsMonitor: Any?
    private var mouseMonitor: Any?
    private var notifyToken1: Int32 = 0
    private var notifyToken2: Int32 = 0

    // Join every Desktop Space, Fullscreen Space, and Stage Manager / active app window set (macOS 13+).
    private static var overlayCollectionBehavior: NSWindow.CollectionBehavior {
        var cb: NSWindow.CollectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .fullScreenDisallowsTiling,
            .stationary,
            .ignoresCycle
        ]
        if #available(macOS 13.0, *) {
            cb.insert(.canJoinAllApplications)
        }
        return cb
    }

    // Float above every app window, menu bar, Control Center HUD (2005), Accessibility overlay (3000),
    // screencapture shield, and CGShieldingWindowLevel(), while staying strictly below WindowServer's hardware cursor.
    private static func topOverlayWindowLevel(above captureLayer: Int = 0) -> NSWindow.Level {
        let cursorLevel = Int(CGWindowLevelForKey(.cursorWindow))
        let shieldPlusOne = Int(CGShieldingWindowLevel()) + 1
        let desired = max(
            Int(CGWindowLevelForKey(.assistiveTechHighWindow)) + 1000,
            shieldPlusOne,
            captureLayer + 1
        )
        let clamped = (cursorLevel > 0) ? min(desired, cursorLevel - 1) : desired
        return NSWindow.Level(rawValue: clamped)
    }

    init(prefs: Prefs, audioCoordinator: SystemAudioCoordinator) {
        self.prefs = prefs
        self.audioCoordinator = audioCoordinator
        setupPanel()
        setupEventMonitors()
    }

    private func setupPanel() {
        let initialRect = NSRect(x: 0, y: 0, width: 104, height: 32)
        let p = ClickThroughPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isFloatingPanel = true
        p.worksWhenModal = true
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.sharingType = .none
        p.collectionBehavior = Self.overlayCollectionBehavior
        p.level = Self.topOverlayWindowLevel()

        let v = NotchEarView(frame: NSRect(origin: .zero, size: initialRect.size))
        v.fps = prefs.fps
        v.sysAudioOn = prefs.recordSystemAudio
        v.isEnabled = prefs.enabled
        p.contentView = v

        self.panel = p
        self.earView = v
    }

    private func rebuildPanelOnActiveSpace() {
        let prevStyle = earView?.style ?? .notchRightEar(overlap: 12, topFillet: 8)
        panel?.orderOut(nil)
        currentAnchorRect = .zero
        offScreenVisibleTicks = 0
        setupPanel()
        earView.style = prevStyle
    }

    func syncView(animatePulse: Bool = false) {
        earView.fps = prefs.fps
        earView.sysAudioOn = prefs.recordSystemAudio
        earView.isEnabled = prefs.enabled
        if animatePulse {
            triggerPulse()
        }
    }

    private func triggerPulse() {
        pulseTimer?.invalidate()
        earView.pulseProgress = 1.0
        pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            let next = self.earView.pulseProgress - 0.085
            if next <= 0 {
                self.earView.pulseProgress = 0.0
                timer.invalidate()
            } else {
                self.earView.pulseProgress = next
            }
        }
    }

    private func handleModifierSample(cmd: Bool, shift: Bool, opt: Bool, ctrl: Bool, mouseDown: Bool) {
        let nowCmdShift = cmd && shift
        if nowCmdShift || wasCmdShiftHeld {
            // 3.5s window is still 0.0% CPU because inspect() short-circuits in 12µs via sysctl when screencapture isn't running!
            wakeTrackingBurst(duration: 3.5)
        }
        wasCmdShiftHeld = nowCmdShift

        guard isToolbarVisible else {
            optionTapArmed = false
            ctrlTapArmed = false
            return
        }

        if mouseDown {
            optionTapArmed = false
            ctrlTapArmed = false
            return
        }

        let onlyOption = opt && !cmd && !shift && !ctrl
        let onlyCtrl = ctrl && !cmd && !shift && !opt
        let noMods = !opt && !cmd && !shift && !ctrl

        if onlyOption {
            ctrlTapArmed = false
            if !optionTapArmed {
                optionTapArmed = true
                optionDownTimestamp = CFAbsoluteTimeGetCurrent()
            }
        } else if onlyCtrl {
            optionTapArmed = false
            if !ctrlTapArmed {
                ctrlTapArmed = true
                ctrlDownTimestamp = CFAbsoluteTimeGetCurrent()
            }
        } else if noMods {
            if optionTapArmed {
                optionTapArmed = false
                if CFAbsoluteTimeGetCurrent() - optionDownTimestamp < 0.50 {
                    toggleFPS()
                }
            }
            if ctrlTapArmed {
                ctrlTapArmed = false
                if CFAbsoluteTimeGetCurrent() - ctrlDownTimestamp < 0.50 {
                    toggleSystemAudio()
                }
            }
        } else {
            optionTapArmed = false
            ctrlTapArmed = false
        }
    }

    private func pollHIDModifierState() {
        let cgFlags = CGEventSource.flagsState(.hidSystemState)
        handleModifierSample(
            cmd: cgFlags.contains(.maskCommand),
            shift: cgFlags.contains(.maskShift),
            opt: cgFlags.contains(.maskAlternate),
            ctrl: cgFlags.contains(.maskControl),
            mouseDown: NSEvent.pressedMouseButtons != 0
        )
    }

    private func setupEventMonitors() {
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self = self else { return }
            let f = event.modifierFlags
            self.handleModifierSample(
                cmd: f.contains(.command),
                shift: f.contains(.shift),
                opt: f.contains(.option),
                ctrl: f.contains(.control),
                mouseDown: NSEvent.pressedMouseButtons != 0
            )
        }

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseDragged]) { [weak self] _ in
            self?.optionTapArmed = false
            self?.ctrlTapArmed = false
        }

        let wsNC = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            wsNC.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   let bid = app.bundleIdentifier,
                   bid.contains("screencapture") || bid.contains("screenshot") {
                    self?.wakeTrackingBurst(duration: 4.0)
                }
            }
        }

        wsNC.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.isToolbarVisible else { return }
            self.currentAnchorRect = .zero
            self.wakeTrackingBurst(duration: 1.5)
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.currentAnchorRect = .zero
            if self.isToolbarVisible {
                self.wakeTrackingBurst(duration: 1.5)
            }
        }

        notify_register_dispatch("com.apple.screencapture.interactive", &notifyToken1, .main) { [weak self] _ in
            self?.wakeTrackingBurst(duration: 4.0)
        }
        notify_register_dispatch("com.apple.screencapture.invoke", &notifyToken2, .main) { [weak self] _ in
            self?.wakeTrackingBurst(duration: 4.0)
        }

        wakeTrackingBurst(duration: 1.5)
    }

    private func toggleFPS() {
        if !prefs.enabled { prefs.enabled = true }
        prefs.fps = (prefs.fps == 60) ? 30 : 60
        syncView(animatePulse: true)
    }

    private func toggleSystemAudio() {
        if !prefs.enabled { prefs.enabled = true }
        prefs.recordSystemAudio.toggle()
        syncView(animatePulse: true)
        if prefs.recordSystemAudio && !prefs.audioPreflightDone {
            DispatchQueue.global(qos: .userInitiated).async {
                if slimshot_sysaudio_preflight() {
                    self.prefs.audioPreflightDone = true
                }
            }
        }
    }

    func wakeTrackingBurst(duration: TimeInterval) {
        let deadline = CFAbsoluteTimeGetCurrent() + duration
        if deadline > burstDeadline { burstDeadline = deadline }
        if trackTimer == nil {
            pollToolbarOnce()
            trackTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                self?.pollToolbarOnce()
            }
        }
    }

    private func computeBezelGeometry(for screen: NSScreen) -> (frame: NSRect, hiddenFrame: NSRect, style: BezelTabStyle) {
        let notchH = screen.safeAreaInsets.top
        if notchH >= 16.0, let auxR = screen.auxiliaryTopRightArea, auxR.width > 90 {
            let earH = notchH + 1.0
            let overlap: CGFloat = 12.0
            let visibleW: CGFloat = 86.0
            let topFillet: CGFloat = 8.0
            let totalW = overlap + visibleW + topFillet
            let x = round(auxR.minX - overlap)
            let y = round(screen.frame.maxY - earH)
            let shown = NSRect(x: x, y: y, width: totalW, height: earH)
            let hidden = NSRect(x: x - 24.0, y: y, width: totalW, height: earH)
            return (shown, hidden, .notchRightEar(overlap: overlap, topFillet: topFillet))
        } else {
            let rawMenuH = screen.frame.maxY - screen.visibleFrame.maxY
            let tabH: CGFloat = (rawMenuH >= 20.0 && rawMenuH <= 40.0) ? rawMenuH : 24.0
            let topFillet: CGFloat = 7.0
            let bodyW: CGFloat = 90.0
            let totalW = bodyW + topFillet * 2.0
            let x = round(screen.frame.midX - totalW / 2.0)
            let y = round(screen.frame.maxY - tabH)
            let shown = NSRect(x: x, y: y, width: totalW, height: tabH)
            let hidden = NSRect(x: x, y: y + tabH * 0.5, width: totalW, height: tabH)
            return (shown, hidden, .topCenterTab(topFillet: topFillet))
        }
    }

    private func pollToolbarOnce() {
        let overlayWinNum = panel.isVisible ? panel.windowNumber : 0
        let snap = ScreenshotWindows.inspect(overlayWindowNumber: overlayWinNum)

        // Keep burst alive while screencapture/screencaptureui is warming up its toolbar window (~200ms after Cmd+Shift+5)
        if snap.scPID > 0 || snap.uiPID > 0 {
            if isToolbarVisible || !sawToolbarSinceWake {
                let keep = CFAbsoluteTimeGetCurrent() + 1.0
                if keep > burstDeadline { burstDeadline = keep }
            }
        }

        if let match = snap.toolbar {
            isToolbarVisible = true
            sawToolbarSinceWake = true
            postToolbarTicks = 0
            showOrUpdateIndicator(for: match, snapshot: snap)
            pollHIDModifierState()
            return
        }

        if isToolbarVisible {
            isToolbarVisible = false
            optionTapArmed = false
            ctrlTapArmed = false
            hideIndicator()
            onToolbarClosed?()
            postToolbarTicks = 0
            let extend = CFAbsoluteTimeGetCurrent() + 1.0
            if extend > burstDeadline { burstDeadline = extend }
        }

        // ONLY start recording audio AFTER the Cmd+Shift+5 toolbar was visible and then closed while /usr/sbin/screencapture stays alive!
        if sawToolbarSinceWake && !isToolbarVisible {
            if snap.scPID > 0 && !snap.hasCanvasOverlay && !audioCoordinator.isRecording {
                postToolbarTicks += 1
                if postToolbarTicks >= 2 {
                    sawToolbarSinceWake = false
                    postToolbarTicks = 0
                    audioCoordinator.startCaptureForProcess(scPID: snap.scPID)
                    trackTimer?.invalidate()
                    trackTimer = nil
                    return
                }
            } else if snap.scPID == 0 {
                sawToolbarSinceWake = false
                postToolbarTicks = 0
            }
        }

        if CFAbsoluteTimeGetCurrent() > burstDeadline {
            sawToolbarSinceWake = false
            postToolbarTicks = 0
            trackTimer?.invalidate()
            trackTimer = nil
        }
    }

    private func resolveTargetScreen(for cgRect: CGRect, primary: NSScreen) -> NSScreen {
        let primaryTop = primary.frame.maxY
        let cocoaRect = NSRect(
            x: cgRect.minX,
            y: primaryTop - cgRect.maxY,
            width: cgRect.width,
            height: cgRect.height
        )
        let cocoaCenter = NSPoint(x: cocoaRect.midX, y: cocoaRect.midY)
        if let exact = NSScreen.screens.first(where: { $0.frame.contains(cocoaCenter) }) {
            return exact
        }
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for scr in NSScreen.screens {
            let inter = scr.frame.intersection(cocoaRect)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestScreen = scr
                }
            }
        }
        return bestScreen ?? NSScreen.main ?? primary
    }

    private func showOrUpdateIndicator(for match: ScreenshotWindows.ToolbarMatch, snapshot: ScreenshotWindows.Snapshot) {
        guard let primary = NSScreen.screens.first else { return }

        // Self-heal if SkyLight ever strands a reused CGSWindowID on an old Space when entering a new Fullscreen Space.
        if panel.isVisible && currentAnchorRect != .zero {
            if !snapshot.overlayIsOnScreen {
                offScreenVisibleTicks += 1
                if offScreenVisibleTicks >= 2 {
                    rebuildPanelOnActiveSpace()
                }
            } else {
                offScreenVisibleTicks = 0
            }
        }

        let targetScreen = resolveTargetScreen(for: match.cgBounds, primary: primary)
        let geom = computeBezelGeometry(for: targetScreen)
        let targetLevel = Self.topOverlayWindowLevel(above: max(match.layer, snapshot.maxCaptureLayer))

        if earView.style != geom.style {
            earView.style = geom.style
        }

        if !panel.isVisible || currentAnchorRect != geom.frame {
            let wasVisible = panel.isVisible
            currentAnchorRect = geom.frame
            offScreenVisibleTicks = 0
            earView.frame = NSRect(origin: .zero, size: geom.frame.size)
            syncView()

            // Re-assert space membership & top window level right before ordering front across any Space / Display.
            panel.collectionBehavior = Self.overlayCollectionBehavior
            panel.level = targetLevel

            if !wasVisible {
                panel.alphaValue = 0.0
                panel.setFrame(geom.hiddenFrame, display: true)
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(geom.frame, display: true)
                    panel.animator().alphaValue = 1.0
                }
            } else {
                panel.setFrame(geom.frame, display: true)
                panel.alphaValue = 1.0
                panel.orderFrontRegardless()
            }
        } else if panel.level != targetLevel || snapshot.overlayOccludedInZOrder {
            panel.collectionBehavior = Self.overlayCollectionBehavior
            panel.level = targetLevel
            panel.orderFrontRegardless()
        }
    }

    private func hideIndicator() {
        guard panel.isVisible else { return }
        currentAnchorRect = .zero
        offScreenVisibleTicks = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.0
            panel.animator().alphaValue = 0.0
        }
        panel.orderOut(nil)
    }
}

// MARK: - Background Daemon

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let prefs = Prefs()
    private var audioCoordinator: SystemAudioCoordinator!
    private var indicator: NotchIndicatorController!
    private var watchedDirPath: String = ""
    private var dirSource: DispatchSourceFileSystemObject?
    private var locNotifyToken: Int32 = 0
    private let workQueue = DispatchQueue(label: "com.gabriel.slimshot.worker", qos: .userInteractive)
    private let startupTime = Date()
    private var inFlight = Set<String>()
    private let inFlightLock = NSLock()

    func applicationDidFinishLaunching(_ notification: Notification) {
        audioCoordinator = SystemAudioCoordinator(prefs: prefs)
        indicator = NotchIndicatorController(prefs: prefs, audioCoordinator: audioCoordinator)
        indicator.onToolbarClosed = { [weak self] in
            self?.refreshWatchedDirectory()
        }
        audioCoordinator.onCaptureStopped = { [weak self] in
            self?.refreshWatchedDirectory()
            self?.triggerDirectoryScans()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.promptLoginItemIfNeeded()
        }

        // One-time preflight on launch if system audio is enabled so macOS prompts "Allow audio capture" upfront instead of mid-recording!
        if prefs.recordSystemAudio && !prefs.audioPreflightDone {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if slimshot_sysaudio_preflight() {
                    self?.prefs.audioPreflightDone = true
                    slimLog("System audio tap preflight OK")
                } else {
                    slimLog("System audio tap preflight returned false (awaiting permission or unsupported OS)")
                }
            }
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleExternalPrefsChange),
            name: Prefs.changedNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDaemonAudioTest),
            name: Prefs.audioTestNotification,
            object: nil
        )

        refreshWatchedDirectory()
        // Zero-polling Darwin notification if user ever changes Screenshot.app save folder in Cmd+Shift+5 -> Options
        notify_register_dispatch("com.apple.screencaptureui.location", &locNotifyToken, .main) { [weak self] _ in
            self?.refreshWatchedDirectory()
        }
    }

    private func promptLoginItemIfNeeded() {
        guard !prefs.suppressLoginPrompt else { return }
        guard SMAppService.mainApp.status != .enabled else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Open SlimShot at Login"
        alert.informativeText = "SlimShot is meant to open at login and run in the background. Clicking Continue automatically adds it to your Login Items (System Settings → General → Login Items & Extensions)."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't show again"

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            prefs.suppressLoginPrompt = true
        }
        if response == .alertFirstButtonReturn {
            do {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
                slimLog("Registered SlimShot login item (status: \(SMAppService.mainApp.status.rawValue))")
            } catch {
                slimLog("Failed to register SlimShot login item: \(error.localizedDescription)")
            }
        }
    }

    @objc private func handleExternalPrefsChange() {
        DispatchQueue.main.async {
            self.indicator.syncView(animatePulse: true)
        }
    }

    @objc private func handleDaemonAudioTest() {
        audioCoordinator.runDaemonSelfTest()
    }

    private func resolveScreencaptureDirectory() -> String {
        let domain = "com.apple.screencapture" as CFString
        CFPreferencesAppSynchronize(domain)
        if let rawLoc = CFPreferencesCopyAppValue("location" as CFString, domain) as? String, !rawLoc.isEmpty {
            let expanded = (rawLoc as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: expanded).standardizedFileURL.path
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop").standardizedFileURL.path
    }

    private func refreshWatchedDirectory() {
        let target = resolveScreencaptureDirectory()
        guard target != watchedDirPath || dirSource == nil else { return }

        dirSource?.cancel()
        dirSource = nil
        watchedDirPath = target

        let fd = open(target, O_EVTONLY)
        guard fd >= 0 else { return }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .attrib],
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        src.setEventHandler { [weak self] in
            self?.triggerDirectoryScans()
        }
        src.setCancelHandler {
            close(fd)
        }
        dirSource = src
        src.resume()
        slimLog("Watching directory: \(target)")
        do {
            let count = try FileManager.default.contentsOfDirectory(atPath: target).count
            slimLog("Initial directory read OK (\(count) items)")
        } catch {
            slimLog("Directory read error: \(error.localizedDescription)")
        }
    }

    private func triggerDirectoryScans() {
        scanWatchedDirectory()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.scanWatchedDirectory()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.scanWatchedDirectory()
        }
    }

    private func scanWatchedDirectory() {
        guard prefs.enabled else { return }
        let dir = watchedDirPath
        guard !dir.isEmpty else { return }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { return }

        for name in entries {
            if name.hasPrefix(".") || name == Transcoder.inProgressDirName { continue }
            guard name.lowercased().hasSuffix(".mov") else { continue }

            let fullPath = (dir as NSString).appendingPathComponent(name)
            guard XAttr.has(XAttr.screenRecording, at: fullPath) else { continue }
            guard !XAttr.has(XAttr.processed, at: fullPath) else { continue }

            guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                  let modDate = attrs[.modificationDate] as? Date,
                  modDate >= startupTime.addingTimeInterval(-3.0) else {
                continue
            }

            inFlightLock.lock()
            let already = inFlight.contains(fullPath)
            if !already { inFlight.insert(fullPath) }
            inFlightLock.unlock()
            if already { continue }

            workQueue.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                self?.processCandidate(path: fullPath)
            }
        }
    }

    private func processCandidate(path: String) {
        defer {
            inFlightLock.lock()
            inFlight.remove(path)
            inFlightLock.unlock()
        }
        guard prefs.enabled else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: path),
              let a1 = try? fm.attributesOfItem(atPath: path),
              let s1 = (a1[.size] as? NSNumber)?.int64Value, s1 > 1024 else {
            return
        }
        Thread.sleep(forTimeInterval: 0.15)
        guard fm.fileExists(atPath: path),
              let a2 = try? fm.attributesOfItem(atPath: path),
              let s2 = (a2[.size] as? NSNumber)?.int64Value, s2 == s1 else {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.scanWatchedDirectory()
            }
            return
        }

        let capturedAudio = prefs.recordSystemAudio ? audioCoordinator.consumeCapturedAudioForFinalizedMOV() : nil
        let inputURL = URL(fileURLWithPath: path)
        let destMP4 = inputURL.deletingPathExtension().appendingPathExtension("mp4")

        do {
            let res = try Transcoder.compressFile(
                at: inputURL,
                destinationMP4: destMP4,
                fps: prefs.fps,
                crf: prefs.crf,
                sysAudio: capturedAudio,
                trashOriginal: true
            )
            let inMB = Double(res.inputBytes) / 1_048_576.0
            let outMB = Double(res.outputBytes) / 1_048_576.0
            let pct = res.inputBytes > 0 ? Int(round((1.0 - Double(res.outputBytes) / Double(res.inputBytes)) * 100.0)) : 0
            let audTag = res.includedSysAudio ? " + sysaudio" : ""
            let summary = String(format: "%.1f MB → %.1f MB (-%d%% in %.2fs @ %dfps%@)", inMB, outMB, pct, res.elapsedSec, res.fps, audTag)
            prefs.lastSummary = summary
            prefs.lastOutputPath = res.outputURL.path
            slimLog("Compressed \(inputURL.lastPathComponent): \(summary)")

            if prefs.copyToClipboard {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([res.outputURL as NSURL])
            }
        } catch {
            slimLog("Compression error for \(inputURL.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

// MARK: - CLI & Entry Point

func printUsage() {
    print("""
    SlimShot — Zero-Clutter Screen Recording Compressor + System Audio

    In Screenshot.app (Cmd+Shift+5):
      Tap Option (⌥)  -> Toggle 30 FPS ↔ 60 FPS
      Tap Control (⌃) -> Toggle System Audio ON (🔊) ↔ Muted (🔇)

    CLI Usage:
      slimshot                   Show current mode & status
      slimshot 30 | 60 | toggle  Set or toggle FPS mode
      slimshot audio [on|off]    Toggle or set system audio capture
      slimshot on | off          Enable or pause auto-compression
      slimshot <file.mov>        Compress a specific video file to .mp4 (keeps original)
    """)
}

func notifyDaemon() {
    DistributedNotificationCenter.default().postNotificationName(
        Prefs.changedNotification,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
}

let args = Array(CommandLine.arguments.dropFirst())
if !args.isEmpty && !args[0].hasPrefix("-psn_") {
    let prefs = Prefs()
    let cmd = args[0]
    switch cmd {
    case "30":
        prefs.fps = 30
        notifyDaemon()
        print("SlimShot FPS: 30 FPS (Sub-1s Turbo)")
        exit(0)
    case "60":
        prefs.fps = 60
        notifyDaemon()
        print("SlimShot FPS: 60 FPS (Full Smooth)")
        exit(0)
    case "toggle":
        prefs.fps = (prefs.fps == 60) ? 30 : 60
        notifyDaemon()
        print("SlimShot FPS toggled to: \(prefs.fps) FPS")
        exit(0)
    case "audio":
        if args.count >= 2 {
            switch args[1].lowercased() {
            case "on", "1", "true": prefs.recordSystemAudio = true
            case "off", "0", "false", "mute": prefs.recordSystemAudio = false
            default: prefs.recordSystemAudio.toggle()
            }
        } else {
            prefs.recordSystemAudio.toggle()
        }
        notifyDaemon()
        print("SlimShot System Audio: \(prefs.recordSystemAudio ? "ON" : "MUTED")")
        exit(0)
    case "audio-check":
        let ok = slimshot_sysaudio_preflight()
        if ok { prefs.audioPreflightDone = true }
        print("System audio tap check: \(ok ? "OK" : "FAILED (grant Audio Capture permission in System Settings -> Privacy & Security)")")
        exit(ok ? 0 : 1)
    case "daemon-audio-test":
        DistributedNotificationCenter.default().postNotificationName(
            Prefs.audioTestNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        print("Triggered daemon audio self-test.")
        exit(0)
    case "on", "enable", "resume":
        prefs.enabled = true
        notifyDaemon()
        print("SlimShot auto-compression: ENABLED (\(prefs.fps) FPS, System Audio: \(prefs.recordSystemAudio ? "ON" : "MUTED"))")
        exit(0)
    case "off", "disable", "pause":
        prefs.enabled = false
        notifyDaemon()
        print("SlimShot auto-compression: PAUSED")
        exit(0)
    case "status":
        let state = prefs.enabled ? "ACTIVE" : "PAUSED"
        let aud = prefs.recordSystemAudio ? "ON" : "MUTED"
        print("SlimShot: \(state) | FPS: \(prefs.fps) | System Audio: \(aud) | Clipboard: \(prefs.copyToClipboard ? "ON" : "OFF")")
        if let last = prefs.lastSummary {
            print("Last run: \(last)")
        }
        exit(0)
    case "-h", "--help", "help":
        printUsage()
        exit(0)
    default:
        let inURL = URL(fileURLWithPath: (cmd as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: inURL.path) else {
            fputs("Unknown command or missing file: \(cmd)\n", stderr)
            printUsage()
            exit(1)
        }
        var fps = prefs.fps
        if args.count >= 3 && args[1] == "--fps", let f = Int(args[2]) {
            fps = (f >= 50) ? 60 : 30
        }
        let outURL = inURL.deletingPathExtension().appendingPathExtension("mp4")
        do {
            let res = try Transcoder.compressFile(
                at: inURL,
                destinationMP4: outURL,
                fps: fps,
                crf: prefs.crf,
                sysAudio: nil,
                trashOriginal: false
            )
            let inMB = Double(res.inputBytes) / 1_048_576.0
            let outMB = Double(res.outputBytes) / 1_048_576.0
            let pct = res.inputBytes > 0 ? Int(round((1.0 - Double(res.outputBytes) / Double(res.inputBytes)) * 100.0)) : 0
            print(String(format: "✓ %@ (%.2f MB → %.2f MB, -%d%% in %.3fs @ %dfps)",
                         res.outputURL.path, inMB, outMB, pct, res.elapsedSec, res.fps))
            exit(0)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
