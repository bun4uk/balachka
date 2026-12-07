import Accelerate
import AVFAudio
import AVFoundation
import CoreAudio
import Synchronization

public enum MicrophoneError: Error, CustomStringConvertible {
    case noInputDevice
    case engine(String)

    public var description: String {
        switch self {
        case .noInputDevice: "No audio input device"
        case .engine(let reason): "Could not start audio capture: \(reason)"
        }
    }
}

/// A microphone, captured with an `AVAudioSinkNode` (the hardware buffer size, ~10 ms; a tap would hand
/// over 100 ms and more at a time): the system's default input, or a chosen device while it is connected.
/// The microphone is only open between `start` and `stop`.
public final class MicrophoneSource: AudioSource, @unchecked Sendable {
    public let output = RingBuffer(minimumCapacity: 1 << 19)
    public var level: Float { meter.value }
    public private(set) var inputDescription = "no input"

    private let meter = LevelMeter()
    /// Set when the engine no longer matches what it should record from, so it is rebuilt before its next use.
    private let stale = AtomicFlag()
    /// UID of the device to record from; nil follows the system's default input.
    private let preferredUID = Mutex<String?>(nil)
    /// The device the current engine records from; 0 while there is none.
    private let boundDevice = Atomic<AudioObjectID>(0)
    private let deviceQueue = DispatchQueue(label: "balachka.audio-devices", qos: .utility)

    // Only touched from the owner's serial queue.
    private var engine: AVAudioEngine?
    private var sampleRate = 0.0
    /// An engine created before microphone access was granted can keep delivering silence afterwards.
    private var builtWithAccess = false
    private var mixBuffer: UnsafeMutablePointer<Float>?
    private var configurationObserver: NSObjectProtocol?
    private var listeningForDeviceChange = false

    private static let mixCapacity = 16_384

    public init() {}

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        engine?.stop()
        mixBuffer?.deallocate()
    }

    private var hasAccess: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private var needsBuild: Bool {
        engine == nil || stale.isSet || (hasAccess && !builtWithAccess)
    }

    public func selectInput(uid: String?) {
        preferredUID.withLock { $0 = uid }
        reconsiderDevice()
    }

    public func prepare() {
        // Before access is granted there is nothing useful to prepare, and touching the input could prompt.
        guard hasAccess else { return }
        listenForDeviceChange()
        if needsBuild {
            _ = try? build()
        }
    }

    public func start() throws -> Double {
        listenForDeviceChange()
        if needsBuild {
            try build()
        }
        guard let engine else { throw MicrophoneError.noInputDevice }
        do {
            try engine.start()
        } catch {
            // The device may have changed under a prepared engine: retry once from scratch.
            try build()
            guard let rebuilt = self.engine else { throw MicrophoneError.noInputDevice }
            do {
                try rebuilt.start()
            } catch {
                throw MicrophoneError.engine(error.localizedDescription)
            }
        }
        return sampleRate
    }

    public func stop() {
        guard let engine else { return }
        // stop(), not pause(): the input device must be released so the system's microphone indicator goes off.
        engine.stop()
        meter.value = 0
        if stale.isSet {
            _ = try? build()
        } else {
            engine.prepare()
        }
    }

    /// Creates a fresh engine for the device to record from and gets it ready to start.
    private func build() throws {
        tearDown()
        stale.isSet = false
        builtWithAccess = hasAccess

        let wantedUID = preferredUID.withLock { $0 }
        var device = wantedUID.flatMap(AudioInputDevices.find(uid:))
        var made: (engine: AVAudioEngine, format: AVAudioFormat)?
        if let device {
            // A chosen device may refuse to open; the system's default still works then.
            made = try? makeEngine(recordingFrom: device)
        }
        if made == nil {
            device = nil
            made = try makeEngine(recordingFrom: nil)
        }
        guard let (engine, format) = made else { throw MicrophoneError.noInputDevice }

        let stale = stale
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            stale.isSet = true
        }
        self.engine = engine
        sampleRate = format.sampleRate

        let used = device ?? AudioInputDevices.systemDefault
        boundDevice.store(used?.id ?? 0, ordering: .relaxed)
        inputDescription = "\(used?.summary ?? "unknown input"), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
        if wantedUID != nil, device == nil { inputDescription += " (the chosen microphone is not available)" }
    }

    /// An engine that writes `device` (nil: the system's default input) to the ring, prepared but not started.
    private func makeEngine(recordingFrom device: AudioInputDevice?) throws -> (AVAudioEngine, AVAudioFormat) {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        var format: AVAudioFormat
        if let device {
            try input.auAudioUnit.setDeviceID(device.id)
            // The node can still report the format of the device it was created for. Capture has to run
            // at the hardware's own rate, so that is the one to trust.
            let hardware = input.inputFormat(forBus: 0)
            format = input.outputFormat(forBus: 0)
            if format.sampleRate != hardware.sampleRate || format.channelCount != hardware.channelCount,
               let matching = AVAudioFormat(
                standardFormatWithSampleRate: hardware.sampleRate, channels: hardware.channelCount) {
                format = matching
            }
        } else {
            format = input.outputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw MicrophoneError.noInputDevice
        }

        if mixBuffer == nil { mixBuffer = .allocate(capacity: Self.mixCapacity) }
        nonisolated(unsafe) let mix = mixBuffer!
        let ring = output
        let meter = meter

        // Runs on the real-time audio thread: no locks, no allocation, no Swift runtime calls that could block.
        let sink = AVAudioSinkNode { _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
            let frames = Int(frameCount)
            guard frames > 0, let first = buffers.first, let firstData = first.mData else { return noErr }

            if buffers.count == 1, first.mNumberChannels == 1 {
                let samples = firstData.assumingMemoryBound(to: Float.self)
                var peak: Float = 0
                vDSP_maxmgv(samples, 1, &peak, vDSP_Length(frames))
                meter.value = peak
                ring.write(samples, count: frames)
                return noErr
            }

            // Several channels (deinterleaved, or interleaved in one buffer): average them to mono.
            var offset = 0
            var peak: Float = 0
            while offset < frames {
                let count = min(frames - offset, MicrophoneSource.mixCapacity)
                vDSP_vclr(mix, 1, vDSP_Length(count))
                var channels = 0
                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let stride = Int(buffer.mNumberChannels)
                    let samples = data.assumingMemoryBound(to: Float.self)
                    for channel in 0..<stride {
                        vDSP_vadd(mix, 1, samples + offset * stride + channel, vDSP_Stride(stride), mix, 1, vDSP_Length(count))
                        channels += 1
                    }
                }
                if channels > 1 {
                    var scale = 1 / Float(channels)
                    vDSP_vsmul(mix, 1, &scale, mix, 1, vDSP_Length(count))
                }
                var blockPeak: Float = 0
                vDSP_maxmgv(mix, 1, &blockPeak, vDSP_Length(count))
                peak = max(peak, blockPeak)
                ring.write(mix, count: count)
                offset += count
            }
            meter.value = peak
            return noErr
        }

        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        engine.prepare()
        return (engine, format)
    }

    private func tearDown() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine?.stop()
        engine = nil
        boundDevice.store(0, ordering: .relaxed)
    }

    /// A prepared engine is bound to one device. Watch for the moments that device stops being the right
    /// one: the system's default input changes, or the chosen microphone is plugged in or taken away.
    private func listenForDeviceChange() {
        guard !listeningForDeviceChange else { return }
        listeningForDeviceChange = true
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, deviceQueue) {
                [weak self] _, _ in
                self?.reconsiderDevice()
            }
        }
    }

    /// Marks the engine stale when it records from a different device than it should now. The device list
    /// also changes for reasons that do not matter here (the engine's own bookkeeping), hence the comparison.
    private func reconsiderDevice() {
        let wanted = AudioInputDevices.resolve(preferredUID: preferredUID.withLock { $0 })?.id ?? 0
        if wanted != boundDevice.load(ordering: .relaxed) { stale.isSet = true }
    }
}
