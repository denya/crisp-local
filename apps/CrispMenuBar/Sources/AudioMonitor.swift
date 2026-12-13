import AppKit
import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let inChannels: Int
    let outChannels: Int
    let inRate: Int
    let outRate: Int
    let isDefaultInput: Bool
    let isDefaultOutput: Bool
    let isAlive: Bool

    var isPhysical: Bool {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn,
             kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeHDMI:
            return true
        default:
            return false
        }
    }

    var isSupportedInputRate: Bool {
        [8000, 16000, 24000, 32000, 44100, 48000, 88200, 96000, 192000].contains(inRate)
    }

    var isSupportedOutputRate: Bool {
        [8000, 16000, 24000, 32000, 44100, 48000, 88200, 96000, 192000].contains(outRate)
    }

    var isEligibleMic: Bool {
        !uid.isEmpty && isPhysical && isAlive && inChannels > 0 && isSupportedInputRate
    }

    var isEligibleSpeaker: Bool {
        !uid.isEmpty && isPhysical && isAlive && outChannels > 0 && isSupportedOutputRate
    }

    var transportBadge: String {
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "Bluetooth"
        case kAudioDeviceTransportTypeUSB:
            return "USB"
        case kAudioDeviceTransportTypeBuiltIn:
            return "Built-in"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "Display"
        default:
            return "Audio"
        }
    }
}

struct AudioSnapshot: Equatable {
    let devices: [AudioDeviceInfo]
    let hasCrispDriver: Bool
    let hasCrispDriverOnDisk: Bool
    let hasBlackHole2ch: Bool
    let hasBlackHole2chOnDisk: Bool
    let hasBlackHole16ch: Bool
    let hasBlackHole16chOnDisk: Bool
    let hasCrispMicAlias: Bool
    let hasCrispSpeakerAlias: Bool
    let crispMicInUse: Bool
    let crispSpeakerInUse: Bool
    let activeInputAppNames: [String]
    let activeOutputAppNames: [String]
    let defaultInputUID: String?
    let defaultOutputUID: String?

    var eligibleMics: [AudioDeviceInfo] { devices.filter(\.isEligibleMic) }
    var eligibleSpeakers: [AudioDeviceInfo] { devices.filter(\.isEligibleSpeaker) }
}

final class CoreAudioMonitor {
    static let crispDriverMicUID = "app.crisp-local.driver.mic"
    static let crispDriverMicSinkUID = "app.crisp-local.driver.mic-sink"
    static let crispDriverSpeakerUID = "app.crisp-local.driver.speaker"
    static let crispDriverSpeakerTapUID = "app.crisp-local.driver.speaker-tap"
    static let blackHole2chUID = "BlackHole2ch_UID"
    static let blackHole16chUID = "BlackHole16ch_UID"
    static let crispMicAliasUID = "app.crisp-local.blackhole2ch.mic"
    static let crispSpeakerAliasUID = "app.crisp-local.blackhole16ch.speaker"

    private static func getUInt32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, defaultVal: UInt32 = 0) -> UInt32 {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var val = defaultVal
        var sz = UInt32(MemoryLayout<UInt32>.size)
        let st = withUnsafeMutableBytes(of: &val) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, ptr.baseAddress!)
        }
        return st == noErr ? val : defaultVal
    }

    private static func getPID(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> pid_t {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var val: pid_t = 0
        var sz = UInt32(MemoryLayout<pid_t>.size)
        let st = withUnsafeMutableBytes(of: &val) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, ptr.baseAddress!)
        }
        return st == noErr ? val : 0
    }

    private static func getString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cf: Unmanaged<CFString>?
        var sz = UInt32(MemoryLayout<CFString?>.size)
        let st = AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &cf)
        guard st == noErr, let s = cf?.takeRetainedValue() else { return "" }
        return s as String
    }

    private static func getIDs(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz > 0, sz % 4 == 0 else { return [] }
        var arr = [AudioObjectID](repeating: 0, count: Int(sz / 4))
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &arr) == noErr else { return [] }
        return Array(arr.prefix(Int(sz / 4)))
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let string = uid as CFString
        let status = withExtendedLifetime(string) {
            var qualifier = Unmanaged.passUnretained(string)
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                              UInt32(MemoryLayout<CFString>.size), &qualifier, &size, &id)
        }
        return status == noErr && size == MemoryLayout<AudioDeviceID>.size ? id : AudioDeviceID(kAudioObjectUnknown)
    }

    static func includingHelpers(_ visible: [AudioDeviceID], lookup: (String) -> AudioDeviceID) -> [AudioDeviceID] {
        var ids = visible
        for uid in [crispDriverMicSinkUID, crispDriverSpeakerTapUID] {
            let id = lookup(uid)
            if id != kAudioObjectUnknown && !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    static func stillConnected(_ device: AudioDeviceInfo) -> Bool {
        let id = deviceID(forUID: device.uid)
        guard id != AudioDeviceID(kAudioObjectUnknown), id == device.id else { return false }
        return getUInt32(id, kAudioDevicePropertyDeviceIsAlive) != 0
    }

    static func isVirtualSpeakerUID(_ uid: String) -> Bool {
        uid == crispDriverSpeakerUID || uid == crispSpeakerAliasUID || uid == blackHole16chUID
    }

    private static func streamStats(_ id: AudioDeviceID, input: Bool) -> (channels: Int, rate: Int) {
        let scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        let streams = getIDs(id, kAudioDevicePropertyStreams, scope)
        var ch = 0
        var rate = 0
        for s in streams {
            var fmt = AudioStreamBasicDescription()
            var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var addr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(s, &addr, 0, nil, &sz, &fmt) == noErr {
                ch += Int(fmt.mChannelsPerFrame)
                if rate == 0, (1...384000).contains(fmt.mSampleRate) { rate = Int(round(fmt.mSampleRate)) }
            }
        }
        return (ch, rate)
    }

    private static func isDeviceRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        getUInt32(id, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0
    }

    static func driverLoaded(_ devices: [AudioDeviceInfo]) -> Bool {
        let loaded = Set(devices.filter(\.isAlive).map(\.uid))
        return [crispDriverMicUID, crispDriverMicSinkUID, crispDriverSpeakerUID, crispDriverSpeakerTapUID]
            .allSatisfy(loaded.contains)
    }

    static func clientIDs(native: Bool, device: AudioDeviceID, alias: AudioDeviceID, cable: AudioDeviceID) -> [AudioDeviceID] {
        (native ? [device] : [alias, cable]).filter { $0 != 0 }
    }

    static func appName(bundle: String, localized: String?) -> String {
        let id = bundle.lowercased()
        for (prefix, name) in [("com.google.chrome", "Google Chrome"), ("us.zoom.xos", "Zoom"),
                               ("us.zoom.caphost", "Zoom"),
                               ("com.apple.facetime", "FaceTime"), ("com.apple.avconferenced", "FaceTime"),
                               ("com.hnc.discord", "Discord"),
                               ("com.microsoft.teams", "Microsoft Teams"), ("com.microsoft.teams2", "Microsoft Teams"),
                               ("com.tinyspeck.slackmacgap", "Slack"),
                               ("com.apple.safari", "Safari"), ("org.mozilla.firefox", "Firefox"),
                               ("company.thebrowser.browser", "Arc")] {
            if id == prefix || id.hasPrefix(prefix + ".") { return name }
        }
        return localized ?? bundle.split(separator: ".").last.map(String.init) ?? "Call app"
    }

    static func snapshot(excludingPIDs: Set<pid_t>) -> AudioSnapshot {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        let defIn: AudioDeviceID = getUInt32(sys, kAudioHardwarePropertyDefaultInputDevice)
        let defOut: AudioDeviceID = getUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice)
        let rawIDs = includingHelpers(getIDs(sys, kAudioHardwarePropertyDevices), lookup: deviceID(forUID:))

        var devs: [AudioDeviceInfo] = []
        var hasBH2 = false, hasBH16 = false, hasMicAlias = false, hasSpkAlias = false
        var micAliasID: AudioDeviceID = 0, spkAliasID: AudioDeviceID = 0
        var bh2ID: AudioDeviceID = 0, bh16ID: AudioDeviceID = 0
        var defInUID: String?
        var defOutUID: String?

        for id in rawIDs {
            let uid = getString(id, kAudioDevicePropertyDeviceUID)
            let name = getString(id, kAudioObjectPropertyName)
            let transport: UInt32 = getUInt32(id, kAudioDevicePropertyTransportType)
            let alive: UInt32 = getUInt32(id, kAudioDevicePropertyDeviceIsAlive)
            let inSt = streamStats(id, input: true)
            let outSt = streamStats(id, input: false)
            if id == defIn { defInUID = uid }
            if id == defOut { defOutUID = uid }
            if uid == blackHole2chUID { hasBH2 = true; bh2ID = id }
            if uid == blackHole16chUID { hasBH16 = true; bh16ID = id }
            if uid == crispMicAliasUID { hasMicAlias = true; micAliasID = id }
            if uid == crispSpeakerAliasUID { hasSpkAlias = true; spkAliasID = id }

            devs.append(AudioDeviceInfo(
                id: id, uid: uid, name: name, transport: transport,
                inChannels: inSt.channels, outChannels: outSt.channels,
                inRate: inSt.rate, outRate: outSt.rate,
                isDefaultInput: id == defIn, isDefaultOutput: id == defOut,
                isAlive: alive != 0
            ))
        }

        let nativeMic = devs.first { $0.uid == crispDriverMicUID }?.id ?? 0
        let nativeSpeaker = devs.first { $0.uid == crispDriverSpeakerUID }?.id ?? 0
        let native = driverLoaded(devs)
        let micIDs = clientIDs(native: native, device: nativeMic, alias: micAliasID, cable: bh2ID)
        let speakerIDs = clientIDs(native: native, device: nativeSpeaker, alias: spkAliasID, cable: bh16ID)

        // A running browser on a different device is not a Crisp call. Match both
        // direction and device, excluding our own bridge even on the raw cables.
        var activeInputApps: [String] = []
        var activeOutputApps: [String] = []
        let procIDs = getIDs(sys, kAudioHardwarePropertyProcessObjectList)
        for obj in procIDs {
            let pid = getPID(obj, kAudioProcessPropertyPID)
            guard pid > 0, pid != getpid(), !excludingPIDs.contains(pid) else { continue }
            func uses(_ input: Bool, devices: [AudioDeviceID]) -> Bool {
                let running = input ? kAudioProcessPropertyIsRunningInput : kAudioProcessPropertyIsRunningOutput
                guard getUInt32(obj, running) != 0 else { return false }
                let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
                return getIDs(obj, kAudioProcessPropertyDevices, scope)
                    .contains(where: devices.contains)
            }
            let mic = uses(true, devices: micIDs)
            let speaker = uses(false, devices: speakerIDs)
            guard mic || speaker else { continue }
            let bundle = getString(obj, kAudioProcessPropertyBundleID)
            let name = appName(bundle: bundle, localized: NSRunningApplication(processIdentifier: pid)?.localizedName)
            if mic && !activeInputApps.contains(name) { activeInputApps.append(name) }
            if speaker && !activeOutputApps.contains(name) { activeOutputApps.append(name) }
        }
        let crispMicInUse = !activeInputApps.isEmpty || [native ? nativeMic : micAliasID].contains { $0 != 0 && isDeviceRunningSomewhere($0) }
        let crispSpeakerInUse = !activeOutputApps.isEmpty || [native ? nativeSpeaker : spkAliasID].contains { $0 != 0 && isDeviceRunningSomewhere($0) }

        let fm = FileManager.default
        let hasBH2Disk = fm.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver")
        let hasBH16Disk = fm.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/BlackHole16ch.driver")

        return AudioSnapshot(
            devices: devs,
            hasCrispDriver: native,
            hasCrispDriverOnDisk: fm.fileExists(atPath: "/Library/Audio/Plug-Ins/HAL/CrispVirtualAudio.driver"),
            hasBlackHole2ch: hasBH2,
            hasBlackHole2chOnDisk: hasBH2Disk,
            hasBlackHole16ch: hasBH16,
            hasBlackHole16chOnDisk: hasBH16Disk,
            hasCrispMicAlias: hasMicAlias,
            hasCrispSpeakerAlias: hasSpkAlias,
            crispMicInUse: crispMicInUse,
            crispSpeakerInUse: crispSpeakerInUse,
            activeInputAppNames: activeInputApps,
            activeOutputAppNames: activeOutputApps,
            defaultInputUID: defInUID,
            defaultOutputUID: defOutUID
        )
    }
}

final class CoreAudioServiceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.crisp-local.hal-watcher", qos: .userInitiated)
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var block: AudioObjectPropertyListenerBlock?

    func start(_ onRestart: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            removeLocked()
            let listener: AudioObjectPropertyListenerBlock = { _, _ in onRestart() }
            block = listener
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        }
    }

    func stop() {
        queue.async { [self] in removeLocked() }
    }

    private func removeLocked() {
        guard let listener = block else { return }
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        block = nil
    }
}
