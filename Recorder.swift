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

// Where audio comes from: a microphone/line input, or whatever the Mac is
// playing through one of its output devices (a Core Audio process tap).
enum CaptureMode: String {
    case input
    case systemOutput
}

final class Settings {
    static let shared = Settings()
    private let defaults = UserDefaults.standard

    private enum Key {
        static let directory = "recordingsDirectory"
        static let format = "audioFormat"
        static let quality = "audioQuality"
        static let deviceUID = "inputDeviceUID"
        static let captureMode = "captureMode"
        static let outputDeviceUID = "outputDeviceUID"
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

    var captureMode: CaptureMode {
        get { CaptureMode(rawValue: defaults.string(forKey: Key.captureMode) ?? "") ?? .input }
        set { defaults.set(newValue.rawValue, forKey: Key.captureMode) }
    }

    // nil means "whatever the default output device is when recording starts".
    var outputDeviceUID: String? {
        get { defaults.string(forKey: Key.outputDeviceUID) }
        set { defaults.set(newValue, forKey: Key.outputDeviceUID) }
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
        ).devices.filter { $0.localizedName != SystemAudioRecorder.aggregateName }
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

    static func outputSettings(channels: Int) -> [String: Any] {
        let settings = Settings.shared
        switch settings.format {
        case .wav:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
        case .alac:
            return [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitDepthHintKey: 24
            ]
        case .aac:
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: settings.quality.sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: settings.quality.aacBitrate
            ]
        }
    }

    // Creates the recordings folder if needed and returns a fresh timestamped file URL.
    static func newRecordingURL() -> URL {
        let dir = Settings.shared.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "Recording \(formatter.string(from: Date())).\(Settings.shared.format.fileExtension)"
        return dir.appendingPathComponent(name)
    }

    @discardableResult
    func start() -> Bool {
        guard !isRecording else { return false }
        guard configureInput() else { return false }

        if !session.isRunning {
            session.startRunning()
        }

        let url = Self.newRecordingURL()

        let settings = Self.outputSettings(channels: sourceChannelCount)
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

// MARK: - Output devices (Core Audio)

struct OutputDevice {
    let uid: String
    let name: String
    let sampleRate: Double
}

enum OutputDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func outputChannelCount(_ object: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func sampleRate(_ object: AudioObjectID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &rate) == noErr else { return 0 }
        return rate
    }

    static func all() -> [OutputDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { id in
            guard outputChannelCount(id) > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName),
                  name != SystemAudioRecorder.aggregateName else { return nil }
            return OutputDevice(uid: uid, name: name, sampleRate: sampleRate(id))
        }
    }

    static func defaultUID() -> String? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    // The device the recorder will actually tap: the chosen one, or the current default.
    static func resolved(uid: String?) -> OutputDevice? {
        let devices = all()
        if let uid = uid, let match = devices.first(where: { $0.uid == uid }) { return match }
        guard let defaultUID = defaultUID() else { return nil }
        return devices.first(where: { $0.uid == defaultUID })
    }
}

// MARK: - System audio recorder (Core Audio process tap)

// Records everything the Mac plays through one output device, e.g. a Swift
// synth / MIDI engine rendering to the speakers. The tap sits on the device's
// stream, so it captures the audio digitally and does not need a loopback
// driver. It does not mute the device: you keep hearing what you record.
// Requires macOS 14.2+ and the "System Audio Recording" permission.
final class SystemAudioRecorder {
    // Name of the private aggregate device we create while recording. It's visible
    // inside our own process, so the device menus filter it out by this name.
    static let aggregateName = "micro-recorder tap"
    private(set) var isRecording = false
    var onStop: ((URL?, String?, Bool) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?

    // Everything below is touched only on writeQueue once recording starts.
    private let writeQueue = DispatchQueue(label: "micro-recorder.system-audio-writer")
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var fileURL: URL?
    private var fileSettings: [String: Any] = [:]
    private var writeError: String?

    // Returns nil on success, or a message describing why recording could not start.
    func start(outputUID: String?) -> String? {
        guard !isRecording else { return nil }
        guard let device = OutputDevices.resolved(uid: outputUID) else {
            return "The selected output device isn't available."
        }

        let tap = CATapDescription(excludingProcesses: [], deviceUID: device.uid, stream: 0)
        tap.name = "micro-recorder"
        tap.isPrivate = true
        tap.isMixdown = true      // always stereo, even for multichannel interfaces
        tap.isMono = false
        tap.muteBehavior = .unmuted

        var status = AudioHardwareCreateProcessTap(tap, &tapID)
        guard status == noErr else {
            teardown()
            return "Couldn't create the audio tap (error \(status)). System audio capture needs macOS 14.2 or later."
        }

        var formatAddr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &formatAddr, 0, nil, &asbdSize, &asbd)
        guard status == noErr, let reportedFormat = AVAudioFormat(streamDescription: &asbd) else {
            teardown()
            return "Couldn't read the tap's audio format (error \(status))."
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: Self.aggregateName,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tap.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr else {
            teardown()
            return "Couldn't create the capture device (error \(status))."
        }

        // The tap's reported format can disagree with the rate the aggregate device
        // actually delivers (e.g. tap says 48 kHz while the output device runs at
        // 44.1 kHz). Trust the aggregate's clock, or the audio plays back too fast/high.
        var tapFormat = reportedFormat
        var rateAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var deviceRate = Float64(0)
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        if AudioObjectGetPropertyData(aggregateID, &rateAddr, 0, nil, &rateSize, &deviceRate) == noErr,
           deviceRate > 0, abs(deviceRate - tapFormat.sampleRate) > 1 {
            asbd.mSampleRate = deviceRate
            if let corrected = AVAudioFormat(streamDescription: &asbd) { tapFormat = corrected }
        }

        let url = AudioRecorder.newRecordingURL()
        let settings = AudioRecorder.outputSettings(channels: Int(tapFormat.channelCount))
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let converter = AVAudioConverter(from: tapFormat, to: file.processingFormat) else {
            teardown()
            return "Couldn't create the recording file."
        }
        writeQueue.sync {
            self.file = file
            self.converter = converter
            self.inputFormat = tapFormat
            self.fileURL = url
            self.fileSettings = settings
            self.writeError = nil
        }

        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) { [weak self] _, inputData, _, _, _ in
            self?.handle(inputData)
        }
        guard status == noErr, ioProcID != nil else {
            teardown()
            discardFile()
            return "Couldn't start reading system audio (error \(status))."
        }
        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            teardown()
            discardFile()
            return "Couldn't start capturing system audio (error \(status))."
        }

        isRecording = true
        return nil
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        teardown()   // stops the IO proc first, so no more buffers arrive after this

        writeQueue.async { [self] in
            drainConverter()
            file = nil   // closes the file
            let url = fileURL
            let error = writeError
            let settings = fileSettings
            converter = nil
            inputFormat = nil
            fileURL = nil

            guard let url = url else { onStop?(nil, error ?? "No recording file.", false); return }
            if let error = error { onStop?(nil, error, false); return }

            let outcome = AudioPostProcessor.process(
                url: url,
                formatSettings: settings,
                normalize: Settings.shared.normalizeEnabled,
                autoTrim: Settings.shared.autoTrimEnabled
            )
            onStop?(url, nil, outcome.clipped)
        }
    }

    // Runs on Core Audio's real-time thread: copy the samples out and hand them
    // to the write queue. No file or converter work happens here.
    private func handle(_ inputData: UnsafePointer<AudioBufferList>) {
        guard let format = inputFormat else { return }
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, let first = source.first else { return }
        let frames = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        guard frames > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        copy.frameLength = frames

        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for i in 0..<min(source.count, destination.count) {
            guard let src = source[i].mData, let dst = destination[i].mData else { continue }
            memcpy(dst, src, min(Int(source[i].mDataByteSize), Int(destination[i].mDataByteSize)))
        }

        writeQueue.async { [self] in write(copy) }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        guard writeError == nil, let converter = converter, let file = file else { return }
        convert(buffer, with: converter, into: file, endOfStream: false)
    }

    private func drainConverter() {
        guard writeError == nil, let converter = converter, let file = file,
              let format = inputFormat,
              let empty = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1) else { return }
        convert(empty, with: converter, into: file, endOfStream: true)
    }

    private func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter,
                         into file: AVAudioFile, endOfStream: Bool) {
        let outFormat = file.processingFormat
        let ratio = outFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }

        var supplied = false
        var convertError: NSError?
        let status = converter.convert(to: output, error: &convertError) { _, outStatus in
            if endOfStream {
                outStatus.pointee = .endOfStream
                return nil
            }
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error {
            writeError = convertError?.localizedDescription ?? "Audio conversion failed."
            return
        }
        guard output.frameLength > 0 else { return }
        do {
            try file.write(from: output)
        } catch {
            writeError = error.localizedDescription
        }
    }

    private func discardFile() {
        writeQueue.sync {
            file = nil
            converter = nil
            inputFormat = nil
            if let url = fileURL { try? FileManager.default.removeItem(at: url) }
            fileURL = nil
        }
    }

    private func teardown() {
        if let proc = ioProcID {
            AudioDeviceStop(aggregateID, proc)
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

// MARK: - Menu bar controller

final class RecorderController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let recorder = AudioRecorder()
    private let systemRecorder = SystemAudioRecorder()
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

        let stopHandler: (URL?, String?, Bool) -> Void = { [weak self] url, error, clipped in
            DispatchQueue.main.async {
                self?.recordingDidStop(url: url, error: error, clipped: clipped)
            }
        }
        recorder.onStop = stopHandler
        systemRecorder.onStop = stopHandler
    }

    private var isRecording: Bool {
        recorder.isRecording || systemRecorder.isRecording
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
        if isRecording {
            recorder.stop()
            systemRecorder.stop()
        } else if Settings.shared.captureMode == .systemOutput {
            // System audio capture has its own permission, which macOS asks for
            // the first time the tap is created. No microphone access is needed.
            if let problem = systemRecorder.start(outputUID: Settings.shared.outputDeviceUID) {
                showAlert("Couldn't start recording", problem)
            } else {
                sleepBlocker.start()
                statusItem.button?.image = Self.recordingImage
            }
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
        let inputMode = Settings.shared.captureMode == .input
        let selectedUID = Settings.shared.deviceUID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
        for device in devices {
            let info = AudioRecorder.formatInfo(for: device)
            let rateText = info.sampleRate > 0 ? String(format: "%g kHz", info.sampleRate / 1000) : "?"
            let channelText = info.channels >= 2 ? "stereo" : "mono"
            let item = NSMenuItem(title: "\(device.localizedName) — \(rateText) \(channelText)", action: #selector(selectDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            item.state = (inputMode && device.uniqueID == selectedUID) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let outputHeader = NSMenuItem(title: "System Output (records what this Mac plays)", action: nil, keyEquivalent: "")
        outputHeader.isEnabled = false
        menu.addItem(outputHeader)

        let outputMode = Settings.shared.captureMode == .systemOutput
        let chosenOutputUID = Settings.shared.outputDeviceUID

        let defaultName = OutputDevices.resolved(uid: nil)?.name
        let defaultItem = NSMenuItem(title: defaultName.map { "Default Output — \($0)" } ?? "Default Output",
                                     action: #selector(selectOutputDevice(_:)), keyEquivalent: "")
        defaultItem.target = self
        defaultItem.state = (outputMode && chosenOutputUID == nil) ? .on : .off
        menu.addItem(defaultItem)

        for device in OutputDevices.all() {
            let rateText = device.sampleRate > 0 ? String(format: " — %g kHz", device.sampleRate / 1000) : ""
            let item = NSMenuItem(title: "\(device.name)\(rateText)", action: #selector(selectOutputDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = (outputMode && device.uid == chosenOutputUID) ? .on : .off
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
        if Settings.shared.captureMode == .systemOutput {
            let rate = OutputDevices.resolved(uid: Settings.shared.outputDeviceUID)?.sampleRate ?? 0
            return rate > 0 ? rate : nil
        }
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
        Settings.shared.captureMode = .input
        Settings.shared.deviceUID = sender.representedObject as? String
    }

    // representedObject is nil for the "Default Output" entry.
    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        Settings.shared.captureMode = .systemOutput
        Settings.shared.outputDeviceUID = sender.representedObject as? String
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
