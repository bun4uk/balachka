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

/// What an engine is built to record: a device, and whether that device was chosen or is simply the
/// system's default input. The two are different engines even for one and the same device: an engine for
/// the default follows the default when it changes, an engine for a chosen device stays with that device.
struct CaptureTarget: Equatable {
    var device: AudioObjectID
    var chosen: Bool

    static let none = CaptureTarget(device: 0, chosen: false)

    /// The target for a preference: the device with this UID while it is connected, else the default.
    static func wanted(preferredUID: String?) -> (target: CaptureTarget, device: AudioInputDevice?) {
        if let preferredUID, let chosen = AudioInputDevices.find(uid: preferredUID) {
            return (CaptureTarget(device: chosen.id, chosen: true), chosen)
        }
        let fallback = AudioInputDevices.systemDefault
        return (CaptureTarget(device: fallback?.id ?? 0, chosen: false), fallback)
    }
}

/// What an engine's input says about itself: the device it reads and that device's format.
struct CaptureSetup: Equatable {
    var device: AudioObjectID
    var sampleRate: Double
    var channels: AVAudioChannelCount
}

/// A microphone, captured with an `AVAudioSinkNode` (the hardware buffer size, ~10 ms; a tap would hand
/// over 100 ms and more at a time): the system's default input, or a chosen device while it is connected.
/// The microphone is only open between `start` and `stop`.
///
/// An engine is kept ready between takes, because building one takes a couple of hundred milliseconds.
/// It is rebuilt when the device to record from changes, and that is done between takes: the owner is
/// asked (`onNeedsPreparing`) to call `prepare`.
public final class MicrophoneSource: AudioSource, @unchecked Sendable {
    public let output = RingBuffer(minimumCapacity: 1 << 19)
    public var level: Float { meter.value }
    public private(set) var inputDescription = "no input"

    private let meter = LevelMeter()
    /// Set when the engine no longer matches what it should record from, so it is rebuilt before its next use.
    private let stale = AtomicFlag()
    /// Set when the engine has reported a configuration change that has not been looked at yet.
    private let configurationChanged = AtomicFlag()
    /// UID of the device to record from; nil follows the system's default input.
    private let preferredUID = Mutex<String?>(nil)
    /// What the current engine was built for. `stale` is only cleared while this is held, so a change
    /// noticed during a build is not lost.
    private let boundTarget = Mutex<CaptureTarget>(.none)
    private let needsPreparing = Mutex<(@Sendable () -> Void)?>(nil)
    private let deviceQueue = DispatchQueue(label: "balachka.audio-devices", qos: .utility)

    // Only touched from the owner's serial queue.
    private var engine: AVAudioEngine?
    private var sampleRate = 0.0
    /// What the engine's input reported when the engine was built.
    private var built: CaptureSetup?
    /// The device and format being recorded, for logs.
    private var summary = "no input"
    /// An engine created before microphone access was granted can keep delivering silence afterwards.
    private var builtWithAccess = false
    /// The chosen microphone is connected but would not open, so the engine records from the system's
    /// default instead. The chosen one is tried again after each take and before the next.
    private var fellBack = false
    /// The engine reported a different device or format than it was built for.
    private var unsettled = false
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
        engine == nil || stale.isSet || fellBack || (hasAccess && !builtWithAccess)
    }

    /// Why `needsBuild` holds, for logs.
    private var reasonToBuild: String {
        if engine == nil { return "none was ready" }
        if unsettled { return "the device's format changed" }
        if stale.isSet { return "the input device changed" }
        if fellBack { return "the chosen microphone would not open earlier" }
        return "microphone access was granted"
    }

    public func selectInput(uid: String?) {
        preferredUID.withLock { $0 = uid }
        reconsiderDevice()
    }

    public func onNeedsPreparing(_ handler: @escaping @Sendable () -> Void) {
        needsPreparing.withLock { $0 = handler }
    }

    private func askToBePrepared() {
        needsPreparing.withLock { $0 }?()
    }

    public func prepare() {
        // Before access is granted there is nothing useful to prepare, and touching the input could prompt.
        guard hasAccess else { return }
        listenForDeviceChange()
        let reported = settleConfigurationChange()
        if needsBuild {
            _ = try? build()
        } else if reported {
            // An engine can let go of what it had set up when it reports a change.
            engine?.prepare()
        }
    }

    public func start() throws -> Double {
        listenForDeviceChange()
        settleConfigurationChange()
        // Building here costs the start of the take; the log says when it happened and why.
        var builtBecause: String?
        if needsBuild {
            builtBecause = reasonToBuild
            try build()
        }
        guard let engine else { throw MicrophoneError.noInputDevice }
        do {
            try engine.start()
        } catch {
            // The device may have changed under a prepared engine: retry once from scratch.
            builtBecause = "the one that was ready would not start"
            try build()
            guard let rebuilt = self.engine else { throw MicrophoneError.noInputDevice }
            do {
                try rebuilt.start()
            } catch {
                throw MicrophoneError.engine(error.localizedDescription)
            }
        }
        inputDescription = builtBecause.map { "\(summary); audio engine built at the hotkey: \($0)" } ?? summary
        return sampleRate
    }

    public func stop() {
        guard let engine else { return }
        // stop(), not pause(): the input device must be released so the system's microphone indicator goes off.
        engine.stop()
        meter.value = 0
        settleConfigurationChange()
        if needsBuild {
            // Whoever stopped the take is waiting to hand it to the recogniser, and building an engine
            // takes a couple of hundred milliseconds: it is left for the owner's next `prepare`.
            askToBePrepared()
        } else {
            engine.prepare()
        }
    }

    /// Looks at a configuration change the engine has reported.
    ///
    /// An engine reports one when its device changes format, and also a moment after it has been pointed
    /// at a chosen device: an echo of that very `setDeviceID`, with nothing changed. Taking the echo for a
    /// change would rebuild the engine before and after every take. So the engine counts as stale only if
    /// its input now reports another device or format than it was built for.
    /// Returns whether there was a report to look at.
    @discardableResult
    private func settleConfigurationChange() -> Bool {
        guard configurationChanged.isSet else { return false }
        configurationChanged.isSet = false
        if let engine, let built, setup(of: engine) != built {
            stale.isSet = true
            unsettled = true
        }
        return true
    }

    private func setup(of engine: AVAudioEngine) -> CaptureSetup {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        return CaptureSetup(
            device: input.auAudioUnit.deviceID, sampleRate: hardware.sampleRate, channels: hardware.channelCount)
    }

    /// Creates a fresh engine for the device to record from and gets it ready to start.
    private func build() throws {
        tearDown()
        configurationChanged.isSet = false
        builtWithAccess = hasAccess
        // An engine that replaces one whose device did not hold its format does not ask to be looked at
        // again by itself: a device that never settles would otherwise have engines built without end.
        // It is looked at when the next take starts instead.
        let replacesUnsettled = unsettled
        unsettled = false

        let wantedUID = preferredUID.withLock { $0 }
        let (target, wanted) = CaptureTarget.wanted(preferredUID: wantedUID)
        let chosen = target.chosen ? wanted : nil

        let made: (engine: AVAudioEngine, format: AVAudioFormat)
        do {
            // A chosen device may refuse to open; the system's default still works then.
            if let chosen, let fromChosen = try? makeEngine(recordingFrom: chosen) {
                made = fromChosen
                fellBack = false
            } else {
                made = try makeEngine(recordingFrom: nil)
                fellBack = chosen != nil
            }
        } catch {
            // Nothing to record from right now. The next `start` tries again; until then only a change
            // of the wanted device asks for another try.
            summary = "no input"
            inputDescription = summary
            boundTarget.withLock {
                $0 = target
                stale.isSet = false
            }
            throw error
        }
        let (engine, format) = made

        let changed = configurationChanged
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            changed.isSet = true
            if !replacesUnsettled { self?.askToBePrepared() }
        }
        self.engine = engine
        sampleRate = format.sampleRate
        built = setup(of: engine)

        let used = fellBack ? AudioInputDevices.systemDefault : wanted
        summary = "\(used?.summary ?? "unknown input"), \(Int(format.sampleRate)) Hz, \(format.channelCount) ch"
        if wantedUID != nil, chosen == nil || fellBack { summary += " (the chosen microphone is not available)" }
        inputDescription = summary

        boundTarget.withLock {
            $0 = target
            stale.isSet = false
        }
        // The device to record from may have changed while this engine was being built.
        reconsiderDevice()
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
        built = nil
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

    /// Marks the engine stale when it was built for something else than what is to be recorded now, and
    /// asks the owner to prepare a new one. The device list also changes for reasons that do not matter
    /// here (the engine's own bookkeeping), hence the comparison.
    private func reconsiderDevice() {
        let wanted = CaptureTarget.wanted(preferredUID: preferredUID.withLock { $0 }).target
        let changed = boundTarget.withLock { bound in
            guard wanted != bound else { return false }
            stale.isSet = true
            return true
        }
        if changed { askToBePrepared() }
    }
}
