import Cocoa
import AVFoundation
import CoreMedia
import IOKit.pwr_mgt
import UserNotifications

// MARK: - Settings

enum AudioFormat: String, CaseIterable {
    case wav = "WAV"
    case alac = "ALAC"
    case aac = "AAC"

    var formatID: AudioFormatID {
        switch self {
        case .wav: return kAudioFormatLinearPCM
        case .alac: return kAudioFormatAppleLossless
        case .aac: return kAudioFormatMPEG4AAC
        }
    }

    var fileExtension: String {
        switch self {
        case .wav: return "wav"
        case .alac, .aac: return "m4a"
        }
    }

    var containerType: AVFileType {
        switch self {
        case .wav: return .wav
        case .alac, .aac: return .m4a
        }
    }
}

// Quality options depend on format: sample rate for WAV/ALAC (lossless — bit depth fixed at 24),
// AAC quality tiers for AAC (lossy — bitrate varies).
enum Quality: String, CaseIterable {
    case standard = "Standard (44.1 kHz)"
    case high = "High (48 kHz)"
    case max = "Maximum (96 kHz)"

    var sampleRate: Double {
        switch self {
        case .standard: return 44_100
        case .high: return 48_000
        case .max: return 96_000
        }
    }

    var aacBitrate: Int {
        switch self {
        case .standard: return 128_000
        case .high: return 192_000
        case .max: return 256_000
        }
    }
}

final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    private enum Key {
        static let directory = "recordingsDirectory"
        static let format = "audioFormat"
        static let quality = "audioQuality"
        static let deviceUID = "inputDeviceUID"
        static let normalize = "normalizeEnabled"
        static let autoTrim = "autoTrimEnabled"
    }

    var directory: URL {
        get {
            if let path = defaults.string(forKey: Key.directory) {
                return URL(fileURLWithPath: path)
            }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            return docs.appendingPathComponent("Recordings", isDirectory: true)
        }
        set { defaults.set(newValue.path, forKey: Key.directory) }
    }

    var format: AudioFormat {
        get { AudioFormat(rawValue: defaults.string(forKey: Key.format) ?? "") ?? .wav }
        set { defaults.set(newValue.rawValue, forKey: Key.format) }
    }

    var quality: Quality {
        get { Quality(rawValue: defaults.string(forKey: Key.quality) ?? "") ?? .high }
        set { defaults.set(newValue.rawValue, forKey: Key.quality) }
    }

    var deviceUID: String? {
        get { defaults.string(forKey: Key.deviceUID) }
        set { defaults.set(newValue, forKey: Key.deviceUID) }
    }

    var normalizeEnabled: Bool {
        get { defaults.bool(forKey: Key.normalize) }
        set { defaults.set(newValue, forKey: Key.normalize) }
    }

    var autoTrimEnabled: Bool {
        get { defaults.bool(forKey: Key.autoTrim) }
        set { defaults.set(newValue, forKey: Key.autoTrim) }
    }
}

// MARK: - Sleep prevention

final class SleepBlocker {
    private var assertionID: IOPMAssertionID = 0
    private var active = false

    func start() {
        guard !active else { return }
        let reason = "micro-recorder is recording audio" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        active = (result == kIOReturnSuccess)
    }

    func stop() {
        guard active else { return }
        IOPMAssertionRelease(assertionID)
        active = false
    }
}

// MARK: - Post-processing (clip detection, auto-trim, normalize)

struct PostProcessOutcome {
    let clipped: Bool
}

enum AudioPostProcessor {
    private static let clipThreshold: Float = 0.988553   // ~ -0.1 dBFS
    private static let silenceThreshold: Float = 0.0032  // ~ -50 dBFS
    private static let normalizeTargetDB: Float = -1.0
    private static let chunkSize: AVAudioFrameCount = 65536

    // Single read pass: finds peak level (for clip detection + normalize gain)
    // and the first/last audible frame (for auto-trim). Rewrites the file only
    // if normalize or auto-trim actually changes something.
    static func process(url: URL, formatSettings: [String: Any], normalize: Bool, autoTrim: Bool) -> PostProcessOutcome {
        guard let reader = try? AVAudioFile(forReading: url), reader.length > 0 else {
            return PostProcessOutcome(clipped: false)
        }
        let format = reader.processingFormat
        let channelCount = Int(format.channelCount)
        guard let scanBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize) else {
            return PostProcessOutcome(clipped: false)
        }

        var peak: Float = 0
        var firstAudibleFrame: AVAudioFramePosition?
        var lastAudibleFrame: AVAudioFramePosition = 0
        var framePosition: AVAudioFramePosition = 0

        while true {
            do {
                try reader.read(into: scanBuffer, frameCount: chunkSize)
            } catch {
                break
            }
            guard scanBuffer.frameLength > 0 else { break }
            let n = Int(scanBuffer.frameLength)
            guard let channelData = scanBuffer.floatChannelData else { break }
            for frame in 0..<n {
                var frameMax: Float = 0
                for ch in 0..<channelCount {
                    let sample = abs(channelData[ch][frame])
                    if sample > frameMax { frameMax = sample }
                }
                if frameMax > peak { peak = frameMax }
                if frameMax >= silenceThreshold {
                    if firstAudibleFrame == nil { firstAudibleFrame = framePosition }
                    lastAudibleFrame = framePosition
                }
                framePosition += 1
            }
            if n < Int(chunkSize) { break }
        }

        let clipped = peak >= clipThreshold
        let totalFrames = framePosition
        guard normalize || autoTrim else {
            return PostProcessOutcome(clipped: clipped)
        }

        let shouldTrim = autoTrim && firstAudibleFrame != nil
        let startFrame = shouldTrim ? (firstAudibleFrame ?? 0) : 0
        let endFrame = shouldTrim ? lastAudibleFrame : (totalFrames - 1)
        guard endFrame >= startFrame else {
            return PostProcessOutcome(clipped: clipped)
        }

        let gain: Float = (normalize && peak > 0) ? pow(10, normalizeTargetDB / 20) / peak : 1.0
        let trimNeeded = startFrame > 0 || endFrame < totalFrames - 1
        let gainNeeded = abs(gain - 1.0) > 0.001
        guard trimNeeded || gainNeeded else {
            return PostProcessOutcome(clipped: clipped)
        }

        rewrite(url: url, formatSettings: formatSettings, format: format, channelCount: channelCount,
                startFrame: startFrame, endFrame: endFrame, gain: gain, applyGain: gainNeeded)

        return PostProcessOutcome(clipped: clipped)
    }

    private static func rewrite(url: URL, formatSettings: [String: Any], format: AVAudioFormat, channelCount: Int,
                                 startFrame: AVAudioFramePosition, endFrame: AVAudioFramePosition,
                                 gain: Float, applyGain: Bool) {
        guard let rewindReader = try? AVAudioFile(forReading: url) else { return }
        rewindReader.framePosition = startFrame

        let tempURL = url.deletingLastPathComponent().appendingPathComponent(".tmp-" + url.lastPathComponent)
        var writer: AVAudioFile? = try? AVAudioFile(forWriting: tempURL, settings: formatSettings)
        guard writer != nil, let writeBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize) else {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }

        var remaining = endFrame - startFrame + 1
        var writeFailed = false

        while remaining > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkSize), remaining))
            do {
                try rewindReader.read(into: writeBuffer, frameCount: toRead)
            } catch {
                break
            }
            guard writeBuffer.frameLength > 0 else { break }
            let n = Int(writeBuffer.frameLength)
            if applyGain, let channelData = writeBuffer.floatChannelData {
                for ch in 0..<channelCount {
                    let ptr = channelData[ch]
                    for i in 0..<n { ptr[i] *= gain }
                }
            }
            do {
                try writer?.write(from: writeBuffer)
            } catch {
                writeFailed = true
                break
            }
            remaining -= AVAudioFramePosition(n)
        }

        writer = nil // force flush/close before touching the filesystem

        if writeFailed {
            try? FileManager.default.removeItem(at: tempURL)
        } else {
            do {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
    }
}

// MARK: - Recorder

final class AudioRecorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioFileOutput()
    private var currentInput: AVCaptureDeviceInput?
    private(set) var isRecording = false
    private var lastError: String?
    private var sourceChannelCount = 1
    private var lastOutputSettings: [String: Any] = [:]

    var onStop: ((URL?, String?, Bool) -> Void)?

    override init() {
        super.init()
        session.addOutput(output)
    }

    static func availableDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    // Native sample rate and channel count as reported by the device itself,
    // used both to drive stereo capture and to surface info in the menu.
    static func formatInfo(for device: AVCaptureDevice) -> (sampleRate: Double, channels: Int) {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee else {
            return (0, 1)
        }
        return (asbd.mSampleRate, Int(asbd.mChannelsPerFrame))
    }

    private func selectedDevice() -> AVCaptureDevice? {
        if let uid = Settings.shared.deviceUID,
           let device = AVCaptureDevice(uniqueID: uid) {
            return device
        }
        return AVCaptureDevice.default(for: .audio)
    }

    private func configureInput() -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let existing = currentInput {
            session.removeInput(existing)
            currentInput = nil
        }

        guard let device = selectedDevice() else { return false }
        guard let input = try? AVCaptureDeviceInput(device: device) else { return false }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        currentInput = input
        sourceChannelCount = min(2, max(1, Self.formatInfo(for: device).channels))
        return true
    }

    private func outputSettings() -> [String: Any] {
        let settings = Settings.shared
        switch settings.format {
        case .wav:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: sourceChannelCount,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        case .alac:
            return [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: sourceChannelCount,
                AVEncoderBitDepthHintKey: 24
            ]
        case .aac:
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: sourceChannelCount,
                AVEncoderBitRateKey: settings.quality.aacBitrate
            ]
        }
    }

    @discardableResult
    func start() -> Bool {
        guard !isRecording else { return false }
        guard configureInput() else { return false }

        if !session.isRunning {
            session.startRunning()
        }

        let dir = Settings.shared.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "Recording \(formatter.string(from: Date())).\(Settings.shared.format.fileExtension)"
        let url = dir.appendingPathComponent(name)

        let settings = outputSettings()
        lastOutputSettings = settings
        output.audioSettings = settings
        output.startRecording(to: url, outputFileType: Settings.shared.format.containerType, recordingDelegate: self)
        isRecording = true
        return true
    }

    func stop() {
        guard isRecording else { return }
        output.stopRecording()
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        isRecording = false
        session.stopRunning()
        if let error = error {
            lastError = error.localizedDescription
            onStop?(nil, lastError, false)
            return
        }
        // Runs on AVFoundation's own delegate queue, not the main thread, so
        // this file scan/rewrite doesn't block the UI.
        let outcome = AudioPostProcessor.process(
            url: outputFileURL,
            formatSettings: lastOutputSettings,
            normalize: Settings.shared.normalizeEnabled,
            autoTrim: Settings.shared.autoTrimEnabled
        )
        onStop?(outputFileURL, nil, outcome.clipped)
    }
}

// MARK: - Menu bar controller

final class RecorderController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let recorder = AudioRecorder()
    private let sleepBlocker = SleepBlocker()

    // Default menu bar icon height. The dot is the same size in both states;
    // only the background (none vs. red rounded square) changes.
    private static let canvasSize = NSSize(width: 18, height: 18)
    private static let dotDiameter: CGFloat = 10
    private static let cornerRadius: CGFloat = 5

    private static var dotRect: NSRect {
        let inset = (canvasSize.width - dotDiameter) / 2
        return NSRect(x: inset, y: inset, width: dotDiameter, height: dotDiameter)
    }

    private static let idleImage: NSImage = {
        let image = NSImage(size: canvasSize, flipped: false) { _ in
            NSColor.white.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Not recording"
        return image
    }()

    private static let recordingImage: NSImage = {
        let image = NSImage(size: canvasSize, flipped: false) { rect in
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()

            NSColor.white.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Recording"
        return image
    }()

    override init() {
        super.init()
        statusItem.button?.image = Self.idleImage
        statusItem.button?.target = self
        statusItem.button?.action = #selector(handleClick)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        recorder.onStop = { [weak self] url, error, clipped in
            DispatchQueue.main.async {
                self?.recordingDidStop(url: url, error: error, clipped: clipped)
            }
        }
    }

    @objc private func handleClick() {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.option) == true
        if wantsMenu {
            showMenu()
        } else {
            toggleRecording()
        }
    }

    private func toggleRecording() {
        if recorder.isRecording {
            recorder.stop()
        } else {
            requestMicPermissionIfNeeded { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    if self.recorder.start() {
                        self.sleepBlocker.start()
                        self.statusItem.button?.image = Self.recordingImage
                    } else {
                        self.showAlert("Couldn't start recording", "Check that an input device is available.")
                    }
                } else {
                    self.showAlert("Microphone access denied", "Enable microphone access for micro-recorder in System Settings > Privacy & Security > Microphone.")
                }
            }
        }
    }

    private func recordingDidStop(url: URL?, error: String?, clipped: Bool) {
        sleepBlocker.stop()
        statusItem.button?.image = Self.idleImage
        if let error = error {
            showAlert("Recording error", error)
            return
        }
        if clipped {
            notifyClipping()
        }
    }

    private func notifyClipping() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Recording clipped"
            content.body = "The last recording hit 0 dB. Consider lowering the mixer's output level."
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func requestMicPermissionIfNeeded(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func showAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: Menu

    private func showMenu() {
        let menu = NSMenu()

        let deviceHeader = NSMenuItem(title: "Input Source", action: nil, keyEquivalent: "")
        deviceHeader.isEnabled = false
        menu.addItem(deviceHeader)

        let devices = AudioRecorder.availableDevices()
        let selectedUID = Settings.shared.deviceUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
        for device in devices {
            let info = AudioRecorder.formatInfo(for: device)
            let rateText = info.sampleRate > 0 ? String(format: "%g kHz", info.sampleRate / 1000) : "?"
            let channelText = info.channels >= 2 ? "stereo" : "mono"
            let item = NSMenuItem(title: "\(device.localizedName) — \(rateText) \(channelText)", action: #selector(selectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            item.state = (device.uniqueID == selectedUID) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let formatItem = NSMenuItem(title: "Format", action: nil, keyEquivalent: "")
        formatItem.submenu = formatSubmenu()
        menu.addItem(formatItem)

        let qualityItem = NSMenuItem(title: "Quality", action: nil, keyEquivalent: "")
        qualityItem.submenu = qualitySubmenu()
        menu.addItem(qualityItem)

        let processingItem = NSMenuItem(title: "Processing", action: nil, keyEquivalent: "")
        processingItem.submenu = processingSubmenu()
        menu.addItem(processingItem)

        menu.addItem(NSMenuItem.separator())

        let folderItem = NSMenuItem(title: "Recordings Folder…", action: #selector(chooseFolder), keyEquivalent: "")
        folderItem.target = self
        menu.addItem(folderItem)

        let revealItem = NSMenuItem(title: "Reveal Recordings Folder", action: #selector(revealFolder), keyEquivalent: "")
        revealItem.target = self
        menu.addItem(revealItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func formatSubmenu() -> NSMenu {
        let menu = NSMenu()
        for format in AudioFormat.allCases {
            let item = NSMenuItem(title: format.rawValue, action: #selector(selectFormat(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = format.rawValue
            item.state = (format == Settings.shared.format) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func qualitySubmenu() -> NSMenu {
        let menu = NSMenu()
        let nativeRate = currentDeviceNativeSampleRate()
        for quality in Quality.allCases {
            var title = quality.rawValue
            if let nativeRate = nativeRate, abs(quality.sampleRate - nativeRate) < 1 {
                title += " — native"
            }
            let item = NSMenuItem(title: title, action: #selector(selectQuality(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = quality.rawValue
            item.state = (quality == Settings.shared.quality) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func currentDeviceNativeSampleRate() -> Double? {
        let uid = Settings.shared.deviceUID
        let device = uid.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .audio)
        guard let device = device else { return nil }
        let rate = AudioRecorder.formatInfo(for: device).sampleRate
        return rate > 0 ? rate : nil
    }

    private func processingSubmenu() -> NSMenu {
        let menu = NSMenu()

        let normalizeItem = NSMenuItem(title: "Normalize After Recording", action: #selector(toggleNormalize), keyEquivalent: "")
        normalizeItem.target = self
        normalizeItem.state = Settings.shared.normalizeEnabled ? .on : .off
        menu.addItem(normalizeItem)

        let trimItem = NSMenuItem(title: "Auto-Trim Silence (Start/End)", action: #selector(toggleAutoTrim), keyEquivalent: "")
        trimItem.target = self
        trimItem.state = Settings.shared.autoTrimEnabled ? .on : .off
        menu.addItem(trimItem)

        return menu
    }

    @objc private func selectDevice(_ sender: NSMenuItem) {
        Settings.shared.deviceUID = sender.representedObject as? String
    }

    @objc private func selectFormat(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let format = AudioFormat(rawValue: raw) else { return }
        Settings.shared.format = format
    }

    @objc private func selectQuality(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let quality = Quality(rawValue: raw) else { return }
        Settings.shared.quality = quality
    }

    @objc private func toggleNormalize() {
        Settings.shared.normalizeEnabled.toggle()
    }

    @objc private func toggleAutoTrim() {
        Settings.shared.autoTrimEnabled.toggle()
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = Settings.shared.directory
        panel.prompt = "Choose"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            Settings.shared.directory = url
        }
    }

    @objc private func revealFolder() {
        let dir = Settings.shared.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = RecorderController()
app.run()
