/**
 * [INPUT]: CardGreeAudio 的 16 kHz 单声道样本、CoreAudio 设备清单与默认输入、AVAudioEngine 输出。
 * [OUTPUT]: 把板端样本写入 BlackHole，并在豆包听写期间把系统默认输入切到 BlackHole；停止时仅在输入仍由本桥占用时恢复原设备，同时提供运行、样本块、输入峰值、待播放时长与失败原因诊断。
 * [POS]: DesktopVoice 的板端正文入口；本地识别继续接收原始样本，豆包通过虚拟输入设备接收同一份声音，不保存或上传音频。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

final class BoardAudioBridge {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: EasyInputAudioWire.sampleRate,
                                       channels: 1, interleaved: false)!
    private var bridgeDevice: AudioDeviceID?
    private var previousInput: AudioDeviceID?
    private var attached = false
    private(set) var running = false
    private(set) var failure = ""
    private(set) var blocks = 0
    private(set) var peak: Float = 0
    private let pendingLock = NSLock()
    private var pendingFrames = 0

    var pendingSeconds: TimeInterval {
        pendingLock.lock(); defer { pendingLock.unlock() }
        return TimeInterval(pendingFrames) / EasyInputAudioWire.sampleRate
    }

    var diagnostics: [String: Any] {
        ["running": running, "available": Self.blackHoleDevice() != nil,
         "blocks": blocks, "peak": peak, "pendingSeconds": pendingSeconds, "failure": failure]
    }

    func start() -> Bool {
        guard !running else { return true }
        failure = ""
        guard let blackHole = Self.blackHoleDevice(), let current = Self.defaultInput() else {
            failure = "BlackHole 输入设备不可用"
            return false
        }
        bridgeDevice = blackHole
        // 桥不能把 BlackHole 自己记成“原设备”，否则停止后仍停在虚拟输入上。
        previousInput = current == blackHole ? Self.fallbackInput(excluding: blackHole) : current
        guard Self.setDefaultInput(blackHole) else {
            failure = "无法切换系统默认输入"
            bridgeDevice = nil
            previousInput = nil
            return false
        }
        engine.attach(player)
        attached = true
        engine.connect(player, to: engine.mainMixerNode, format: format)
        var selected = blackHole
        guard let output = engine.outputNode.audioUnit,
              AudioUnitSetProperty(output, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &selected, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
            failure = "无法选择 BlackHole 输出"
            releaseEngine()
            restoreInput()
            return false
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            failure = "BlackHole 音频启动失败"
            releaseEngine()
            restoreInput()
            return false
        }
        player.play()
        running = true
        blocks = 0
        peak = 0
        pendingLock.lock(); pendingFrames = 0; pendingLock.unlock()
        return true
    }

    func append(_ samples: [Float]) {
        guard running, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        pendingLock.lock(); pendingFrames += samples.count; pendingLock.unlock()
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.pendingLock.lock()
            self.pendingFrames = max(0, self.pendingFrames - samples.count)
            self.pendingLock.unlock()
        }
        blocks += 1
        peak = max(peak, samples.reduce(Float(0)) { max($0, abs($1)) })
    }

    func stop() {
        guard running else { return }
        player.stop()
        engine.stop()
        running = false
        pendingLock.lock(); pendingFrames = 0; pendingLock.unlock()
        restoreInput()
        releaseEngine()
        bridgeDevice = nil
        previousInput = nil
    }

    private func releaseEngine() {
        guard attached else { return }
        engine.detach(player)
        attached = false
    }

    private func restoreInput() {
        guard let bridgeDevice, let previousInput, Self.defaultInput() == bridgeDevice else { return }
        _ = Self.setDefaultInput(previousInput)
    }

    private static func defaultInput() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func setDefaultInput(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var selected = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &selected) == noErr
    }

    private static func blackHoleDevice() -> AudioDeviceID? {
        inputDevices().first { device in
            uid(device).contains("BlackHole") && channelCount(device, scope: kAudioDevicePropertyScopeInput) > 0
                && channelCount(device, scope: kAudioDevicePropertyScopeOutput) > 0
        }
    }

    private static func fallbackInput(excluding device: AudioDeviceID) -> AudioDeviceID? {
        inputDevices().first { candidate in
            candidate != device && channelCount(candidate, scope: kAudioDevicePropertyScopeInput) > 0
        }
    }

    private static func inputDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else {
            return []
        }
        return devices
    }

    private static func uid(_ device: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              let value else { return "" }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let data = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { data.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, data) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(data.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
