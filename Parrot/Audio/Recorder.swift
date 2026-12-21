import AVFoundation
import CoreAudio
import Synchronization

/// Records a microphone as 16 kHz mono Float samples, the format every engine takes.
@MainActor
final class Recorder {
    nonisolated static let sampleRate: Double = 16_000

    private var session: MicSession?
    /// A fresh buffer per recording, so audio that arrives while the last session winds down
    /// can't leak into the next one.
    private var samples = Samples()

    /// Records from `input`, or the system default when it's nil or unplugged.
    func start(from input: AudioInput?) async throws {
        let collected = Samples()
        samples = collected
        session = try await MicSession.open(from: input, preferDirectUSB: true) { chunk, _ in collected.append(chunk) }
    }

    /// Stops recording and returns everything captured since `start()`.
    func stop() -> [Float] {
        session?.stop()
        session = nil
        return samples.finish()
    }

    func snapshot() -> [Float] { samples.snapshot() }

    final class Samples: Sendable {
        private let buffer = Mutex<[Float]>([])
        @MainActor private var prefix: [Float] = []

        func append(_ chunk: [Float]) {
            buffer.withLock { $0.append(contentsOf: chunk) }
        }

        // Only swap the tail under the lock. Joining it to earlier audio (including any
        // copy-on-write from an in-flight preview) must stay off the audio callback.
        @MainActor func snapshot() -> [Float] {
            let tail = take()
            if prefix.isEmpty { prefix = tail } else { prefix.append(contentsOf: tail) }
            return prefix
        }

        @MainActor func finish() -> [Float] {
            defer { prefix = [] }
            return snapshot()
        }

        private func take() -> [Float] {
            buffer.withLock { taken in
                defer { taken = [] }
                return taken
            }
        }
    }
}

/// A single microphone capture, handing 16 kHz mono chunks to `deliver` on the audio thread.
///
/// Core Audio can spin for minutes while a new engine reads the microphone's format, holding
/// whatever thread asked. So a session opens, restarts, and stops on its own queue, never the
/// main thread, and `open` gives up after `timeout`. A stalled session can't be cancelled, but
/// it no longer freezes Parrot, and the next one gets a fresh queue.
final class MicSession: @unchecked Sendable {
    static let timeout: TimeInterval = 5
    /// The second argument is the uptime of the end of the captured audio, on the
    /// same clock as NSEvent.timestamp. Callback delivery itself can be much later.
    typealias Delivery = @Sendable ([Float], TimeInterval) -> Void

    private enum Source {
        case engine(AVAudioEngine)
        case usb(AudioDeviceID, AudioDeviceIOProcID)
    }

    private let queue: DispatchQueue
    /// After initialization only the session queue touches the source and observer.
    private var source: Source?
    private var observer: (any NSObjectProtocol)?

    /// Opens a session off the main thread. Throws `RecorderError.stalled` if it takes longer
    /// than `timeout`; a session that opens after that is stopped.
    static func open(from input: AudioInput?, onLost: (@MainActor @Sendable (String) -> Void)? = nil, preferDirectUSB: Bool = false, deliver: @escaping MicSession.Delivery) async throws -> MicSession {
        let queue = DispatchQueue(label: "dev.parrot.mic", qos: .userInitiated)
        return try await withTimeout(timeout, on: queue) {
            // Keep the engine's route recovery for long-running listeners and as a fallback.
            if preferDirectUSB, let input, let direct = try? MicSession(direct: input, queue: queue, deliver: deliver) {
                return direct
            }
            return try MicSession(from: input, queue: queue, onLost: onLost, deliver: deliver)
        } abandon: { late in
            late.stop()
        }
    }

    /// Opens a session on the calling thread. Prefer `open`.
    /// - Parameter onLost: called when the engine stopped and couldn't start again, usually
    ///   because the microphone was unplugged.
    init(from input: AudioInput?, queue: DispatchQueue = DispatchQueue(label: "dev.parrot.mic", qos: .userInitiated), onLost: (@MainActor @Sendable (String) -> Void)? = nil, deliver: @escaping MicSession.Delivery) throws {
        self.queue = queue
        let engine = AVAudioEngine()
        source = .engine(engine)
        if let input { try AudioInputs.use(input, on: engine) }
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        let sink = try Converter(from: format, deliver: deliver)
        sink.install(on: node, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            node.removeTap(onBus: 0)
            throw error
        }
        // Choosing a device fires a configuration change right after start, and so do routine
        // route changes. Those are harmless while the engine keeps running. When one stops it,
        // start it again; only give up if that fails.
        let operations = OperationQueue()
        operations.underlyingQueue = queue
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: operations) { [weak self] _ in
            guard case .engine(let engine) = self?.source else { return }
            do {
                if let input, !AudioInputs.uses(input, on: engine) {
                    engine.stop()
                    try AudioInputs.use(input, on: engine)
                }
                if !engine.isRunning { try engine.start() }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor in onLost?(message) }
            }
        }
    }

    /// AVAudioEngine.inputNode first configures the Mac's default mic. With AirPods that can
    /// cost over a second before we can use the selected USB mic. Open its input stream directly.
    private init(direct input: AudioInput, queue: DispatchQueue, deliver: @escaping MicSession.Delivery) throws {
        self.queue = queue
        let device = AudioHardwareDevice(id: input.id)
        guard try device.uid == input.uid,
              try device.transportType == kAudioDeviceTransportTypeUSB else { throw RecorderError.noMicrophone }
        let streams = try device.streams
        guard streams.count == 1, let stream = streams.first,
              try stream.direction == .input else { throw RecorderError.noMicrophone }
        var description = try stream.virtualFormat
        let frameBytes = description.mBytesPerFrame
        guard description.mFormatID == kAudioFormatLinearPCM, frameBytes > 0,
              let format = AVAudioFormat(streamDescription: &description),
              format.commonFormat == .pcmFormatFloat32,
              format.isInterleaved || format.channelCount == 1 else { throw RecorderError.noMicrophone }
        let converter = try Converter(from: format, deliver: deliver)
        var proc: AudioDeviceIOProcID?
        // Core Audio dispatches synchronously. Keep callbacks off the queue that stops the device.
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, input.id, Self.callbackQueue) { _, inputData, time, _, _ in
            guard inputData.pointee.mNumberBuffers == 1 else { return }
            let buffer = inputData.pointee.mBuffers
            guard buffer.mNumberChannels == format.channelCount, buffer.mData != nil,
                  buffer.mDataByteSize > 0, buffer.mDataByteSize % frameBytes == 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inputData, deallocator: nil) else { return }
            let stamp = time.pointee
            converter.convert(pcm, hostTime: stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : nil)
        }
        guard status == noErr, let proc else { throw RecorderError.noMicrophone }
        guard AudioDeviceStart(input.id, proc) == noErr else {
            AudioDeviceDestroyIOProcID(input.id, proc)
            throw RecorderError.noMicrophone
        }
        source = .usb(input.id, proc)
    }

    private static let callbackQueue = DispatchQueue(label: "dev.parrot.mic-callback", qos: .userInitiated)

    /// Stops on the session's queue and returns at once. `deliver` may get a last chunk or two.
    func stop() {
        queue.async { [self] in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            switch source {
            case .engine(let engine):
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            case .usb(let device, let proc):
                AudioDeviceStop(device, proc)
                AudioDeviceDestroyIOProcID(device, proc)
            case nil: return
            }
            source = nil
        }
    }
}

/// Runs `work` on `queue` and returns its result, or throws `RecorderError.stalled` after
/// `seconds`. The work can't be interrupted, so a result that arrives late goes to `abandon`.
func withTimeout<T: Sendable>(_ seconds: TimeInterval, on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T, abandon: @escaping @Sendable (T) -> Void) async throws -> T {
    // Whoever settles first resumes the continuation.
    let once = Once()
    return try await withCheckedThrowingContinuation { continuation in
        queue.async {
            let result = Result { try work() }
            if once.claim() {
                continuation.resume(with: result)
            } else if case .success(let late) = result {
                abandon(late)
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            if once.claim() { continuation.resume(throwing: RecorderError.stalled) }
        }
    }
}

/// Turns any audio into 16 kHz mono and hands it on. Lives on the audio thread. It is a plain
/// class, not main-actor isolated, so the tap closure it installs doesn't inherit the main actor
/// and trap when Core Audio calls it.
final class Converter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    private let deliver: MicSession.Delivery

    convenience init(from input: AVAudioFormat, deliver: @escaping @Sendable ([Float]) -> Void) throws {
        try self.init(from: input) { samples, _ in deliver(samples) }
    }

    init(from input: AVAudioFormat, deliver: @escaping MicSession.Delivery) throws {
        guard input.sampleRate > 0,
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Recorder.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output)
        else { throw RecorderError.noMicrophone }
        self.output = output
        self.converter = converter
        self.deliver = deliver
    }

    func install(on node: AVAudioInputNode, format: AVAudioFormat) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { [self] buffer, when in
            convert(buffer, hostTime: when.isHostTimeValid ? when.hostTime : nil)
        }
    }

    func convert(_ buffer: AVAudioPCMBuffer, hostTime: UInt64? = nil) {
        let ratio = output.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = converted.floatChannelData?[0] else { return }
        let end = hostTime.map { AVAudioTime.seconds(forHostTime: $0) + Double(buffer.frameLength) / buffer.format.sampleRate }
        deliver(Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength))), end ?? ProcessInfo.processInfo.systemUptime)
    }
}

/// True for the first caller of `claim()` only.
private final class Once: Sendable {
    private let done = Mutex(false)

    func claim() -> Bool {
        done.withLock { done in
            defer { done = true }
            return !done
        }
    }
}

enum RecorderError: LocalizedError {
    case noMicrophone
    case stalled

    var errorDescription: String? {
        switch self {
        case .noMicrophone: "Parrot couldn't find a microphone to record from."
        case .stalled: "The microphone didn't respond. Try again, or pick another microphone."
        }
    }
}
