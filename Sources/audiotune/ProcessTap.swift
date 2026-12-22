import Foundation
import CoreAudio
import AudioToolbox

/// Holds the mutable gain read by the realtime IO callback. Kept as a plain
/// class (not actor-isolated) so the audio thread can touch it without hopping
/// actors. A torn read of a Float is harmless for a volume knob.
// Deliberately @unchecked Sendable: the audio thread and main thread share this
// via raw pointer; a torn Float read for a volume knob is acceptable.
final class TapRenderContext: @unchecked Sendable {
    var gain: Float = 1.0
    // Index of the tap's buffer in the callback's input list. The aggregate
    // lists the output device's own inputs first (a headset's microphone), then
    // the tap. Set before the IO proc starts, constant afterwards.
    var tapBufferIndex = 0
    // Lightweight instrumentation so we can confirm audio is really flowing.
    var peak: Float = 0
    var frames: UInt64 = 0
    var callbacks: UInt64 = 0
    // One-shot capture of the first callback's buffer layout, for diagnosis.
    var layoutCaptured = false
    var layout = ""
}

/// Realtime IO callback: copy tapped input audio to the aggregate's output,
/// scaled by the current gain. Assumes Float32 samples (Core Audio canonical).
private let renderCallback: AudioDeviceIOProc = {
    (_, _, inInputData, _, outOutputData, _, clientData) -> OSStatus in
    guard let clientData else { return noErr }
    let ctx = Unmanaged<TapRenderContext>.fromOpaque(clientData).takeUnretainedValue()
    let gain = ctx.gain

    let input = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    let output = UnsafeMutableAudioBufferListPointer(outOutputData)

    if !ctx.layoutCaptured {
        var s = "in.buffers=\(input.count)"
        for i in 0..<input.count {
            s += " [in\(i) ch=\(input[i].mNumberChannels) bytes=\(input[i].mDataByteSize)]"
        }
        s += " out.buffers=\(output.count)"
        for i in 0..<output.count {
            s += " [out\(i) ch=\(output[i].mNumberChannels) bytes=\(output[i].mDataByteSize)]"
        }
        ctx.layout = s
        ctx.layoutCaptured = true
    }

    var peak: Float = 0
    var written = 0
    // Only ever render the tap's buffer. If it is missing, play silence rather
    // than fall back to another input, which would be the user's microphone.
    let tapIndex = ctx.tapBufferIndex
    if tapIndex < input.count, output.count > 0,
       let src = input[tapIndex].mData, let dst = output[0].mData {
        let copyBytes = min(input[tapIndex].mDataByteSize, output[0].mDataByteSize)
        let count = Int(copyBytes) / MemoryLayout<Float32>.size
        let s = src.assumingMemoryBound(to: Float32.self)
        let d = dst.assumingMemoryBound(to: Float32.self)
        for n in 0..<count {
            let v = s[n] * gain
            d[n] = v
            let a = v < 0 ? -v : v
            if a > peak { peak = a }
        }
        // If the output buffer is larger than what we filled, silence the rest.
        if output[0].mDataByteSize > copyBytes {
            memset(dst.advanced(by: Int(copyBytes)), 0, Int(output[0].mDataByteSize - copyBytes))
        }
        written = 1
        ctx.frames &+= UInt64(count)
    }
    // Silence any output buffers we didn't fill.
    for i in written..<output.count {
        if let dst = output[i].mData { memset(dst, 0, Int(output[i].mDataByteSize)) }
    }

    if peak > ctx.peak { ctx.peak = peak }
    ctx.callbacks &+= 1
    return noErr
}

/// A per-app tap: mutes the target processes' normal output, captures their
/// audio, and re-renders it through an aggregate device at an adjustable gain.
// @unchecked Sendable: start() runs off the main thread while stop()/deinit may
// run on it. In practice a tap is reserved in the controller before start and
// only torn down after; the residual race window is acceptable for this tool.
final class ProcessTap: @unchecked Sendable {
    let appName: String
    private(set) var gain: Float {
        get { context.gain }
        set { context.gain = newValue }
    }

    private let processObjects: [AudioObjectID]
    private let context = TapRenderContext()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false

    init(appName: String, processObjects: [AudioObjectID], gain: Float = 1.0) {
        self.appName = appName
        self.processObjects = processObjects
        self.context.gain = gain
    }

    func setGain(_ value: Float) { context.gain = value }

    var currentPeak: Float { context.peak }
    func resetPeak() { context.peak = 0 }

    /// Build the tap + aggregate and start rendering. Returns true on success.
    @discardableResult
    func start() -> Bool {
        guard !running else { return true }
        Log.msg("ProcessTap[\(appName)]: starting, process objects =", processObjects)

        // 1) Describe a stereo mixdown tap of the target processes, muting their
        //    normal output so we don't double up once we re-render.
        let desc = CATapDescription(stereoMixdownOfProcesses: processObjects)
        desc.name = "AudioTune-\(appName)"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped

        var status = AudioHardwareCreateProcessTap(desc, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            Log.msg("ProcessTap[\(appName)]: CreateProcessTap FAILED status =", fourCC(status))
            return false
        }
        Log.msg("ProcessTap[\(appName)]: tap created id =", tapID, "uuid =", desc.uuid.uuidString)

        // 2) Build a private aggregate device: the real output device for
        //    playback + the tap as an input source, in one synchronized IOProc.
        guard let outputID = CoreAudioHW.defaultOutputDeviceID(),
              let outputUID = CoreAudioHW.deviceUID(outputID) else {
            Log.msg("ProcessTap[\(appName)]: no default output device UID")
            teardown()
            return false
        }

        let aggUID = "com.zjzack.audiotune.agg.\(desc.uuid.uuidString)"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AudioTune \(appName)",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != kAudioObjectUnknown else {
            Log.msg("ProcessTap[\(appName)]: CreateAggregateDevice FAILED status =", fourCC(status))
            teardown()
            return false
        }
        Log.msg("ProcessTap[\(appName)]: aggregate created id =", aggregateID, "output =", outputUID)

        // Headsets that are one device for both directions (most USB earbuds)
        // put their microphone ahead of the tap in the aggregate's inputs.
        let micStreams = CoreAudioHW.inputStreamCount(outputID)
        context.tapBufferIndex = micStreams

        // 3) Install and start the realtime IO callback.
        let clientData = Unmanaged.passUnretained(context).toOpaque()
        status = AudioDeviceCreateIOProcID(aggregateID, renderCallback, clientData, &ioProcID)
        guard status == noErr, ioProcID != nil else {
            Log.msg("ProcessTap[\(appName)]: CreateIOProcID FAILED status =", fourCC(status))
            teardown()
            return false
        }

        // We never want the microphone, so don't let this IO proc open it.
        if micStreams > 0, let ioProcID {
            let status = CoreAudioHW.disableInputStreams(first: micStreams, of: aggregateID, for: ioProcID)
            Log.msg("ProcessTap[\(appName)]: disabling \(micStreams) mic stream(s), status =", fourCC(status))
        }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            Log.msg("ProcessTap[\(appName)]: AudioDeviceStart FAILED status =", fourCC(status))
            teardown()
            return false
        }

        running = true
        Log.msg("ProcessTap[\(appName)]: RUNNING (passthrough, gain = \(context.gain))")

        // Report activity shortly after start to confirm real audio is flowing.
        let ctx = context
        let name = appName
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
            Log.msg("ProcessTap[\(name)]: callbacks =", ctx.callbacks,
                    "frames =", ctx.frames, "peak =", String(format: "%.4f", ctx.peak))
            Log.msg("ProcessTap[\(name)]: layout =", ctx.layout)
        }
        return true
    }

    func stop() {
        guard running else { teardown(); return }
        teardown()
        Log.msg("ProcessTap[\(appName)]: stopped")
    }

    private func teardown() {
        if let ioProcID {
            if running { AudioDeviceStop(aggregateID, ioProcID) }
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        running = false
    }

    deinit { teardown() }
}

/// Format an OSStatus as its four-char code when printable, else the number.
func fourCC(_ status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let bytes = [UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
        return "'\(String(bytes: bytes, encoding: .ascii) ?? "?")' (\(status))"
    }
    return "\(status)"
}
