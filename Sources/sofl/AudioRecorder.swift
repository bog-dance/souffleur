import AudioToolbox
import CoreAudio
import Foundation

struct AudioDeviceInfo {
    let id: AudioDeviceID
    let name: String
    let sampleRate: Double
    let channels: Int
}

/// Records straight from the input device through AUHAL with output disabled.
///
/// AVAudioEngine pairs the mic with the default output in an aggregate device, so every
/// start waited for that output to wake up: about a second with Bluetooth headphones.
class AudioRecorder {
    private let config: AudioConfig
    private var unit: AudioUnit?
    private var deviceID = AudioDeviceID(kAudioObjectUnknown)
    private var renderList: UnsafeMutableAudioBufferListPointer?
    private let renderCapacity: UInt32 = 8192
    private var audioBuffer: [Float] = []
    private let bufferLock = NSLock()
    private var _isRecording = false
    private var capturing = false
    private var startRequested: UInt64 = 0
    private var _firstBufferLatency: Double?
    private var actualSampleRate: Double = 16000
    private var warnedMissingDevice = false
    /// `sofl test --mic-recovery`: this many starts report success and deliver nothing,
    /// as the mic that came back did.
    var silentStarts = 0
    /// Unit work stays off the main thread, so the overlay shows the moment F3 goes down.
    private let queue = DispatchQueue(label: "souffleur.audio", qos: .userInteractive)

    var isRecording: Bool { _isRecording }

    /// Seconds from start() to the first captured buffer of the last recording.
    var firstBufferLatency: Double? {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _firstBufferLatency
    }

    init(config: AudioConfig) {
        self.config = config
        installDeviceListeners()
        // Opening the device takes a while; pay it at launch, not on the first F3.
        queue.async { [self] in _ = prepare() }
    }

    func start() {
        guard !_isRecording else { return }
        _isRecording = true
        let requested = DispatchTime.now().uptimeNanoseconds
        queue.async { [self] in startUnit(requested: requested) }
    }

    private func startIO() -> OSStatus {
        guard let unit else { return -1 }
        if silentStarts > 0 {
            silentStarts -= 1
            return noErr
        }
        return AudioOutputUnitStart(unit)
    }

    private func startUnit(requested: UInt64) {
        bufferLock.lock()
        audioBuffer.removeAll(keepingCapacity: true)
        _firstBufferLatency = nil
        startRequested = requested
        capturing = true
        bufferLock.unlock()

        var status: OSStatus = -1
        if prepare() { status = startIO() }
        if status != noErr {
            // The device can vanish between prepare and start: reopen once.
            teardown()
            if prepare() { status = startIO() }
        }
        if status != noErr {
            bufferLock.lock()
            capturing = false
            bufferLock.unlock()
            print("Audio error: could not start input (\(status))")
            return
        }
        watchForSilence(requested: requested, attempt: 1)
    }

    /// A USB mic that was unplugged and came back can start without an error and never deliver
    /// a buffer (Razer Seiren Mini, 15.12.2026). Reopens it while the key is still held.
    private func watchForSilence(requested: UInt64, attempt: Int) {
        let patience = Self.isBluetooth(deviceID) ? 2.5 : 0.4
        queue.asyncAfter(deadline: .now() + patience) { [weak self] in
            guard let self else { return }
            self.bufferLock.lock()
            let stuck = self.capturing && self.startRequested == requested && self._firstBufferLatency == nil
            self.bufferLock.unlock()
            guard stuck else { return }
            guard attempt <= 3 else {
                print("Audio error: no audio from the input after \(attempt - 1) reopens")
                return
            }
            print("Audio: no audio from the input, reopening (\(attempt))")
            self.teardown()
            if self.prepare() { _ = self.startIO() }
            self.watchForSilence(requested: requested, attempt: attempt + 1)
        }
    }

    func stop() -> (audio: [Float], sampleRate: Double) {
        guard _isRecording else { return ([], actualSampleRate) }
        _isRecording = false
        let result: (audio: [Float], sampleRate: Double) = queue.sync { [self] in
            if let unit { AudioOutputUnitStop(unit) }
            bufferLock.lock()
            capturing = false
            let audio = audioBuffer
            let silent = _firstBufferLatency == nil
            audioBuffer.removeAll()
            bufferLock.unlock()
            let rate = actualSampleRate
            // Nothing came: do not trust this unit for the next F3.
            if silent { teardown() }
            return (audio, rate)
        }
        // A device change during the recording is picked up here, ahead of the next F3.
        queue.async { [self] in _ = prepare() }
        return result
    }

    // MARK: - AUHAL (runs on queue)

    /// Opens the unit on the wanted input device, or keeps the open one when nothing changed.
    private func prepare() -> Bool {
        let wanted = resolveDevice()
        guard wanted != kAudioObjectUnknown else {
            teardown()
            print("Audio error: no input device")
            return false
        }
        if let unit, wanted == deviceID, Self.isAlive(deviceID),
           Self.hardwareRate(unit) == actualSampleRate {
            return true
        }
        teardown()
        return build(device: wanted)
    }

    private func build(device: AudioDeviceID) -> Bool {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            print("Audio error: AUHAL not found")
            return false
        }
        var newUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &newUnit) == noErr, let au = newUnit else {
            print("Audio error: could not create AUHAL")
            return false
        }

        func fail(_ what: String, _ status: OSStatus) -> Bool {
            print("Audio error: \(what) (\(status))")
            AudioComponentInstanceDispose(au)
            return false
        }

        var on: UInt32 = 1
        var off: UInt32 = 0
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32)
        if status != noErr { return fail("enable input", status) }
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32)
        if status != noErr { return fail("disable output", status) }

        var dev = device
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr { return fail("set device", status) }

        // AUHAL does no rate conversion on input: take the device rate, first channel only.
        let rate = Self.hardwareRate(au)
        guard rate > 0 else { return fail("device sample rate", -1) }
        var client = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                      &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        if status != noErr { return fail("set format", status) }
        var channelMap: [Int32] = [0]
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1,
                             &channelMap, UInt32(MemoryLayout<Int32>.size))

        var callback = AURenderCallbackStruct(
            inputProc: audioInputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                      &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        if status != noErr { return fail("set input callback", status) }

        status = AudioUnitInitialize(au)
        if status != noErr { return fail("initialize", status) }

        let list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: renderCapacity * 4,
                              mData: UnsafeMutableRawPointer.allocate(byteCount: Int(renderCapacity) * 4, alignment: 16))
        renderList = list
        unit = au
        deviceID = device
        actualSampleRate = rate
        print("Audio input: \(Self.deviceName(device)) @ \(Int(rate)) Hz")
        return true
    }

    private func teardown() {
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
        deviceID = AudioDeviceID(kAudioObjectUnknown)
        if let list = renderList {
            list[0].mData?.deallocate()
            free(list.unsafeMutablePointer)
            renderList = nil
        }
    }

    /// Called on the HAL I/O thread.
    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ timeStamp: UnsafePointer<AudioTimeStamp>,
                            _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let au = unit, let list = renderList, frames <= renderCapacity else { return noErr }
        list[0].mDataByteSize = frames * 4
        let status = AudioUnitRender(au, flags, timeStamp, bus, frames, list.unsafeMutablePointer)
        guard status == noErr, let data = list[0].mData else { return status }
        let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(frames))
        bufferLock.lock()
        if capturing {
            if _firstBufferLatency == nil {
                _firstBufferLatency = Double(DispatchTime.now().uptimeNanoseconds - startRequested) / 1e9
            }
            audioBuffer.append(contentsOf: samples)
        }
        bufferLock.unlock()
        return noErr
    }

    // MARK: - Devices

    /// `[audio] device` by name, or the system default input (also when the named one is gone).
    private func resolveDevice() -> AudioDeviceID {
        let name = config.device.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty && name.lowercased() != "default" {
            let devices = Self.listDevices()
            if let match = devices.first(where: { $0.name == name })
                ?? devices.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
                warnedMissingDevice = false
                return match.id
            }
            if !warnedMissingDevice {
                print("Audio: device '\(name)' not found, using the default input")
                warnedMissingDevice = true
            }
        }
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    /// Reopens the input when the default input switches or a device comes or goes
    /// (the USB mic can be unplugged), so the next F3 starts on the right device at once.
    private func installDeviceListeners() {
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { [weak self] _, _ in
                guard let self, !self.capturing else { return }
                _ = self.prepare()
            }
        }
    }

    private static func hardwareRate(_ au: AudioUnit) -> Double {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                   &format, &size) == noErr else { return 0 }
        return format.mSampleRate
    }

    private static func isAlive(_ id: AudioDeviceID) -> Bool {
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func deviceName(_ id: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &nameRef)
        return nameRef?.takeRetainedValue() as String? ?? "Unknown"
    }

    static func listDevices() -> [AudioDeviceInfo] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress, 0, nil, &dataSize
        ) == noErr else { return [] }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress, 0, nil, &dataSize, &deviceIDs
        ) == noErr else { return [] }

        var devices: [AudioDeviceInfo] = []
        for id in deviceIDs {
            // Check input channels
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var inputSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &inputAddress, 0, nil, &inputSize) == noErr else { continue }

            let bufferListPtr = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            defer { bufferListPtr.deallocate() }
            guard AudioObjectGetPropertyData(id, &inputAddress, 0, nil, &inputSize, bufferListPtr) == noErr else { continue }

            let channels = Int(bufferListPtr.pointee.mBuffers.mNumberChannels)
            guard channels > 0 else { continue }

            // Get name
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var nameRef: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &nameRef)
            let name = nameRef?.takeRetainedValue() as String? ?? "Unknown"

            // Get sample rate
            var rateAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var sampleRate: Double = 0
            var rateSize = UInt32(MemoryLayout<Double>.size)
            AudioObjectGetPropertyData(id, &rateAddress, 0, nil, &rateSize, &sampleRate)

            devices.append(AudioDeviceInfo(
                id: id,
                name: name as String,
                sampleRate: sampleRate,
                channels: channels
            ))
        }

        return devices
    }
}

private func audioInputCallback(
    _ refCon: UnsafeMutableRawPointer,
    _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ timeStamp: UnsafePointer<AudioTimeStamp>,
    _ bus: UInt32,
    _ frames: UInt32,
    _ data: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    Unmanaged<AudioRecorder>.fromOpaque(refCon).takeUnretainedValue().render(flags, timeStamp, bus, frames)
}
