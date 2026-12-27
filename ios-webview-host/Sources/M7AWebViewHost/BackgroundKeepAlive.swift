import Foundation
import UIKit
import AVFoundation
import CoreLocation

// 后台保活的两条"正规"通道，可单独开关：
//   1) 无声音频：AVAudioSession(.playback, mixWithOthers) + 循环播放内存生成的静音 WAV —— 需要 UIBackgroundModes: audio
//   2) 粗定位：CLLocationManager 以 3km 精度持续 startUpdatingLocation —— 需要 UIBackgroundModes: location + 位置权限
// 二者都与 PiP 互相独立，可以叠加使用；只要有一条通道还活着，App 进程在后台就不会被立刻挂起。

final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private var silentPlayer: AVAudioPlayer?
    private var interruptionObserver: NSObjectProtocol?

    private(set) var audioRequested = false
    private(set) var silentAudioPlaying = false
    private(set) var locationRequested = false
    private(set) var locationUpdatesRunning = false
    private(set) var lastLocationAt: Date?
    private(set) var lastLocationAccuracy: Double?
    private(set) var lastLocationError: String = ""
    private(set) var audioError: String = ""

    private var desiredAccuracyMeters: Double = 3000

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.activityType = .other
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    }

    // MARK: - Start / Stop

    func start(config: HostConfig) {
        if config.silentAudioKeepAlive {
            audioRequested = true
            startSilentAudio()
        } else if config.pipKeepAlive {
            // 没开静音音频时也要为画中画激活 playback 会话；AVSampleBufferDisplayLayer PiP 需要它。
            configureAudioSession()
        }
        if config.locationKeepAlive {
            locationRequested = true
            startCoarseLocation(accuracyMeters: config.locationAccuracyMeters, showIndicator: config.locationIndicator)
        }
    }

    func stop() {
        stopSilentAudio()
        stopLocation()
    }

    // MARK: - Silent audio

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            // mixWithOthers：不打断用户正在放的音乐/视频，也便于和其它音频共存
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            audioError = error.localizedDescription
            NSLog("[m7a-ios-keepalive] audio session error: %@", String(describing: error))
        }
    }

    private func startSilentAudio() {
        configureAudioSession()
        if let p = silentPlayer {
            if !p.isPlaying { p.play() }
            silentAudioPlaying = p.isPlaying
            return
        }
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self else { return }
                let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
                let type = AVAudioSession.InterruptionType(rawValue: raw)
                if type == .ended {
                    self.configureAudioSession()
                    self.silentPlayer?.play()
                    self.silentAudioPlaying = self.silentPlayer?.isPlaying ?? false
                }
            }
        }
        let data = Self.makeSilentWAV(seconds: 1.0)
        do {
            let p = try AVAudioPlayer(data: data)
            p.numberOfLoops = -1
            p.volume = 0.0
            p.prepareToPlay()
            let ok = p.play()
            silentPlayer = p
            silentAudioPlaying = ok
            NSLog("[m7a-ios-keepalive] silent audio started (play=%@)", ok ? "true" : "false")
        } catch {
            audioError = error.localizedDescription
            NSLog("[m7a-ios-keepalive] silent audio error: %@", String(describing: error))
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        silentPlayer = nil
        silentAudioPlaying = false
    }

    // MARK: - Coarse location

    private func backgroundLocationAllowed() -> Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    private func startCoarseLocation(accuracyMeters: Double, showIndicator: Bool) {
        desiredAccuracyMeters = accuracyMeters
        switch accuracyMeters {
        case ..<10: locationManager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        case ..<100: locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        case ..<1000: locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
        default: locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        }
        if backgroundLocationAllowed() {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = showIndicator
        } else {
            NSLog("[m7a-ios-keepalive] WARNING: Info.plist 缺少 UIBackgroundModes: location，仅前台定位")
        }

        switch locationManager.authorizationStatus {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            locationManager.requestAlwaysAuthorization()
            beginLocationUpdatesIfAuthorized()
        case .authorizedAlways:
            beginLocationUpdatesIfAuthorized()
        case .denied, .restricted:
            lastLocationError = "location_permission_denied"
        @unknown default:
            break
        }
    }

    private func beginLocationUpdatesIfAuthorized() {
        let status = locationManager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else { return }
        guard !locationUpdatesRunning else { return }
        locationManager.startUpdatingLocation()
        locationUpdatesRunning = true
        NSLog("[m7a-ios-keepalive] coarse location updates started (accuracy=%.0fm, auth=%d)", locationManager.desiredAccuracy, status.rawValue)
    }

    private func stopLocation() {
        if locationUpdatesRunning {
            locationManager.stopUpdatingLocation()
            locationUpdatesRunning = false
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if locationRequested {
            if status == .authorizedWhenInUse {
                manager.requestAlwaysAuthorization()
                beginLocationUpdatesIfAuthorized()
            } else if status == .authorizedAlways {
                beginLocationUpdatesIfAuthorized()
            } else if status == .denied || status == .restricted {
                lastLocationError = "location_permission_denied"
            }
        }
        NSLog("[m7a-ios-keepalive] location auth changed: %d", status.rawValue)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        lastLocationAt = Date()
        lastLocationAccuracy = loc.horizontalAccuracy
        lastLocationError = ""
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        lastLocationError = error.localizedDescription
    }

    // MARK: - Status

    func status() -> [String: Any] {
        var dict: [String: Any] = [
            "audioRequested": audioRequested,
            "silentAudioPlaying": silentAudioPlaying,
            "audioError": audioError,
            "locationRequested": locationRequested,
            "locationUpdatesRunning": locationUpdatesRunning,
            "locationAuth": Self.authName(locationManager.authorizationStatus),
            "locationAccuracyTarget": desiredAccuracyMeters,
            "locationBackgroundAllowed": backgroundLocationAllowed(),
            "lastLocationError": lastLocationError,
        ]
        if let at = lastLocationAt {
            dict["lastLocationAge"] = Int(Date().timeIntervalSince(at))
        }
        if let acc = lastLocationAccuracy {
            dict["lastLocationAccuracyMeters"] = acc
        }
        return dict
    }

    private static func authName(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "whenInUse"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func makeSilentWAV(seconds: Double) -> Data {
        let sampleRate = 44100
        let channels = 1
        let bitsPerSample = 16
        let numSamples = Int(Double(sampleRate) * seconds)
        let dataSize = numSamples * channels * bitsPerSample / 8
        var data = Data()
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        appendU32(UInt32(36 + dataSize))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendU32(16)
        appendU16(1)
        appendU16(UInt16(channels))
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * channels * bitsPerSample / 8))
        appendU16(UInt16(channels * bitsPerSample / 8))
        appendU16(UInt16(bitsPerSample))
        data.append(contentsOf: Array("data".utf8))
        appendU32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        return data
    }
}