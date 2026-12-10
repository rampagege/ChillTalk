import AudioToolbox
import CoreAudio
import Foundation

/// Silences the Mac's sound output while the user dictates, so music or a video doesn't play
/// over them, and puts it back afterwards. Uses the default output device's mute control, or
/// sets its volume to zero when it has none. Leaves alone an output the user muted already.
///
/// What was changed is also written to UserDefaults, so a crash mid-recording is undone at
/// the next launch (`restoreLeftover`).
final class OutputMuter {
    private struct Change: Codable {
        let deviceUID: String
        /// The volume before; nil when the mute control was used.
        let volume: Float32?
    }

    private let defaults: UserDefaults
    private static let defaultsKey = "outputMutedWhileRecording"
    private var current: (device: AudioObjectID, change: Change)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func mute() {
        guard current == nil, let device = Self.defaultOutputDevice(), let uid = Self.uid(of: device) else { return }
        let change: Change
        if Self.isSettable(device, Self.mute) {
            guard Self.read(device, Self.mute, as: UInt32.self) == 0, Self.write(device, Self.mute, UInt32(1)) else { return }
            change = Change(deviceUID: uid, volume: nil)
        } else if Self.isSettable(device, Self.volume) {
            guard let volume = Self.read(device, Self.volume, as: Float32.self), volume > 0,
                  Self.write(device, Self.volume, Float32(0)) else { return }
            change = Change(deviceUID: uid, volume: volume)
        } else {
            return  // e.g. HDMI or a USB DAC without software volume
        }
        current = (device, change)
        defaults.set(try? JSONEncoder().encode(change), forKey: Self.defaultsKey)
    }

    func restore() {
        guard let (device, change) = current else { return }
        current = nil
        Self.undo(change, on: device)
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// The app quit or crashed while the output was muted: unmute it now.
    func restoreLeftover() {
        guard current == nil, let data = defaults.data(forKey: Self.defaultsKey) else { return }
        defaults.removeObject(forKey: Self.defaultsKey)
        guard let change = try? JSONDecoder().decode(Change.self, from: data),
              let device = Self.device(uid: change.deviceUID) else { return }
        Self.undo(change, on: device)
    }

    /// A volume the user has turned up since is theirs to keep.
    private static func undo(_ change: Change, on device: AudioObjectID) {
        if let volume = change.volume {
            if read(device, Self.volume, as: Float32.self) == 0 {
                _ = write(device, Self.volume, volume)
            }
        } else {
            _ = write(device, mute, UInt32(0))
        }
    }

    // MARK: - Core Audio

    private static let mute = address(kAudioDevicePropertyMute)
    private static let volume = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutputDevice() -> AudioObjectID? {
        let device = read(AudioObjectID(kAudioObjectSystemObject),
                          address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal),
                          as: AudioObjectID.self)
        return device == AudioObjectID(kAudioObjectUnknown) ? nil : device
    }

    private static func uid(of device: AudioObjectID) -> String? {
        var address = address(kAudioDevicePropertyDeviceUID, scope: kAudioObjectPropertyScopeGlobal)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private static func device(uid: String) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice, scope: kAudioObjectPropertyScopeGlobal)
        var uid = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &uid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != AudioObjectID(kAudioObjectUnknown) ? device : nil
    }

    private static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(object, &address)
            && AudioObjectIsPropertySettable(object, &address, &settable) == noErr && settable.boolValue
    }

    private static func read<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type) -> T?
        where T: Numeric {
        var address = address
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutableBytes(of: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!)
        }
        return status == noErr ? value : nil
    }

    private static func write<T>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> Bool
        where T: Numeric {
        var address = address
        return withUnsafeBytes(of: value) {
            AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), $0.baseAddress!)
        } == noErr
    }
}
