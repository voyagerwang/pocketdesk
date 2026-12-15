/**
 * [INPUT]: CoreAudio 输入设备清单、内置输入设备、只采集输入的 AUHAL、AVAudioConverter、进程输入状态与系统麦克风授权状态；样本率统一到 EasyInputAudioWire.sampleRate。
 * [OUTPUT]: 16 kHz 单声道 Float32 样本块（主线程回调）、授权/启动失败原因与内置收音设备诊断、豆包是否实际收音；只给本进程选择内置输入，不写文件、不上传、不改系统默认输入设置。
 * [POS]: 键盘未连接时的兜底收音源，只供 DesktopVoice 装配；不占用键盘 BLE 会话，不声称能替代键盘的全部能力。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import AppKit

final class SystemMicrophoneAudio {
    var onSamples: (([Float]) -> Void)?
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    private var inputUnit: AudioUnit?
    private var inputFormat: AVAudioFormat?
    private var targetFormat: AVAudioFormat?
    private var inputConverter: AVAudioConverter?
    private let callbackLock = NSLock()
    private var callbacks = 0
    private var renderFailures = 0
    private var lastRenderStatus: OSStatus = noErr
    private var lastRenderBus: UInt32 = 0
    private var lastRenderFrames: UInt32 = 0
    private var running = false
    private var starting = false
    private var asked = false
    private var requested = false
    private var generation = 0
    private var blocks = 0
    private var startedAt: TimeInterval = 0
    private var selectedDevice = "未选择"
    private var selectionFailure = ""
    private(set) var phase = "idle"
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// 兜底源只要没在收音，就不该让状态栏说“正在用电脑麦克风”。
    var diagnostics: [String: Any] {
        callbackLock.lock(); defer { callbackLock.unlock() }
        return ["phase": phase, "running": running, "blocks": blocks,
         "authorization": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
         "seconds": running ? now - startedAt : 0,
         "selectedDevice": selectedDevice, "selectionFailure": selectionFailure,
         "inputSampleRate": inputFormat?.sampleRate ?? 0, "callbacks": callbacks,
         "renderFailures": renderFailures, "lastRenderStatus": lastRenderStatus,
         "lastRenderBus": lastRenderBus, "lastRenderFrames": lastRenderFrames]
    }

    static var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    static func dictationRunning() -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: VoiceInputGuide.bundleID) {
            var pid = app.processIdentifier
            var object = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                    UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object) == noErr else { return nil }
            guard object != kAudioObjectUnknown else { continue }
            address.mSelector = kAudioProcessPropertyIsRunningInput
            var active: UInt32 = 0
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &active) == noErr else { return nil }
            if active != 0 { return true }
        }
        return false
    }

    func start() {
        requested = true
        guard !running, !starting else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            begin()
        case .notDetermined:
            // 只问一次；用户拒绝后不再反复弹窗，状态里明确说去哪儿开。
            guard !asked else { phase = "denied"; onFailure?("麦克风未授权，键盘连回来后会自动用键盘收音。"); return }
            asked = true; starting = true; phase = "asking"
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.starting = false
                    guard self.requested else { return }
                    if granted { self.begin() }
                    else { self.phase = "denied"; self.onFailure?("麦克风未授权，键盘连回来后会自动用键盘收音。") }
                }
            }
        default:
            phase = "denied"
            onFailure?("系统没有允许 PocketDesk 使用麦克风，请在隐私设置里打开。")
        }
    }

    private func begin() {
        selectionFailure = ""
        guard let deviceID = Self.builtInInputDevice() else {
            selectedDevice = "系统默认输入"
            selectionFailure = "没有找到内置输入设备"
            phase = "unavailable"; onFailure?("没有可用的电脑麦克风，键盘连回来后会自动用键盘收音。"); return
        }
        guard let unit = makeInputUnit(deviceID: deviceID) else {
            phase = "failed"; onFailure?("电脑麦克风启动失败，键盘连回来后会自动用键盘收音。"); return
        }
        var deviceFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                                &deviceFormat, &formatSize)
        guard formatStatus == noErr, deviceFormat.mSampleRate > 0, deviceFormat.mChannelsPerFrame > 0 else {
            selectionFailure = "读取内置输入格式失败（\(formatStatus)）"
            disposeInputUnit(); phase = "failed"
            onFailure?("电脑麦克风启动失败，键盘连回来后会自动用键盘收音。"); return
        }

        // AUHAL 的内置转换器要求客户端格式沿用设备采样率；16 kHz 在回调外单独转换。
        var clientFormat = AudioStreamBasicDescription()
        clientFormat.mSampleRate = deviceFormat.mSampleRate
        clientFormat.mFormatID = kAudioFormatLinearPCM
        clientFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved
        clientFormat.mBitsPerChannel = 32
        clientFormat.mChannelsPerFrame = 1
        clientFormat.mFramesPerPacket = 1
        clientFormat.mBytesPerFrame = 4
        clientFormat.mBytesPerPacket = 4
        let clientStatus = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                                &clientFormat, formatSize)
        guard clientStatus == noErr,
              let format = AVAudioFormat(streamDescription: &clientFormat),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: EasyInputAudioWire.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            selectionFailure = "设置内置输入格式失败（\(clientStatus)）"
            disposeInputUnit(); phase = "failed"
            onFailure?("电脑麦克风启动失败，键盘连回来后会自动用键盘收音。"); return
        }

        var callback = AURenderCallbackStruct(inputProc: Self.inputCallback,
                                              inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        let callbackStatus = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback,
                                                  kAudioUnitScope_Global, 0, &callback,
                                                  UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        let initializeStatus = callbackStatus == noErr ? AudioUnitInitialize(unit) : callbackStatus
        let startStatus = initializeStatus == noErr ? AudioOutputUnitStart(unit) : initializeStatus
        guard startStatus == noErr else {
            selectionFailure = "启动内置输入失败（\(startStatus)）"
            disposeInputUnit(); phase = "failed"
            onFailure?("电脑麦克风启动失败，键盘连回来后会自动用键盘收音。"); return
        }
        inputUnit = unit; inputFormat = format; targetFormat = target; inputConverter = converter
        generation += 1
        running = true; startedAt = now; phase = "capturing"
        selectedDevice = "CoreAudio 内置输入设备"
        onStatus?("正在用电脑麦克风收音")
    }

    /// 蓝牙音箱常被系统同时当作默认输入，但它离人远且带降噪，唤醒名很容易只剩一个字。
    /// AUHAL 只启用输入、关闭输出，输入与蓝牙输出不必共享全双工时钟；系统默认设备保持原样。
    private func makeInputUnit(deviceID: AudioDeviceID) -> AudioUnit? {
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                     componentSubType: kAudioUnitSubType_HALOutput,
                                                     componentManufacturer: kAudioUnitManufacturer_Apple,
                                                     componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return nil }
        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let unit else { return nil }
        inputUnit = unit
        var enabled: UInt32 = 1
        let size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &enabled, size) == noErr else { disposeInputUnit(); return nil }
        enabled = 0
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                   &enabled, size) == noErr else { disposeInputUnit(); return nil }
        var selected = deviceID
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &selected, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            selectionFailure = "选择内置输入失败（\(status)）"
            disposeInputUnit(); return nil
        }
        return unit
    }

    private static let inputCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
        return Unmanaged<SystemMicrophoneAudio>.fromOpaque(refCon).takeUnretainedValue()
            .render(flags: flags, timestamp: timestamp, bus: bus, frames: frames)
    }

    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        timestamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32) -> OSStatus {
        callbackLock.lock(); callbacks += 1; callbackLock.unlock()
        guard let unit = inputUnit, let format = inputFormat, let target = targetFormat,
              let converter = inputConverter else {
            return kAudioUnitErr_Uninitialized
        }
        // AVAudioPCMBuffer 的隐式 AudioBufferList 没有给 AUHAL 可写字节数，AudioUnitRender 会报 -50。
        // 按客户端格式显式分配输入缓冲，渲染成功后再复制进 AVAudioPCMBuffer 做重采样。
        let byteCount = Int(frames) * MemoryLayout<Float>.size
        let samples = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<Float>.alignment)
        defer { samples.deallocate() }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(byteCount), mData: samples)
        )
        let status = withUnsafeMutablePointer(to: &list) {
            AudioUnitRender(unit, flags, timestamp, bus, frames, $0)
        }
        callbackLock.lock()
        lastRenderStatus = status; lastRenderBus = bus; lastRenderFrames = frames
        if status != noErr { renderFailures += 1 }
        callbackLock.unlock()
        guard status == noErr else { return status }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else { return kAudioUnitErr_FailedInitialization }
        buffer.frameLength = frames
        channel.update(from: samples.assumingMemoryBound(to: Float.self), count: Int(frames))
        consume(buffer, target: target, converter: converter, generation: generation)
        return noErr
    }

    private func disposeInputUnit() {
        guard let unit = inputUnit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        inputUnit = nil; inputFormat = nil; targetFormat = nil; inputConverter = nil
    }

    private static func builtInInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else {
            return nil
        }
        for device in devices where inputChannelCount(of: device) > 0 {
            var transportAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                              mScope: kAudioObjectPropertyScopeGlobal,
                                                              mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(device, &transportAddress, 0, nil, &transportSize, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBuiltIn else { continue }
            return device
        }
        return nil
    }

    private static func inputChannelCount(of device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let data = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { data.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, data) == noErr else { return 0 }
        let list = data.assumingMemoryBound(to: AudioBufferList.self)
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, target: AVAudioFormat, converter: AVAudioConverter, generation: Int) {
        guard buffer.frameLength > 0 else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var failure: NSError?
        converter.convert(to: out, error: &failure) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
        }
        guard failure == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else { return }
        let block = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        // 采集回调在音频线程上；协调层只认主线程状态，样本统一回到主线程。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running, self.generation == generation else { return }
            self.blocks += 1
            self.onSamples?(block)
        }
    }

    func stop() {
        requested = false
        guard running || starting else { return }
        generation += 1
        disposeInputUnit()
        running = false; phase = "stopped"
    }
}
