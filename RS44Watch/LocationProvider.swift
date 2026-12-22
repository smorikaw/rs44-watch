import Foundation
import CoreLocation
import GPKit

/// 観測地の取得 (GPS 測位)。
///
/// 位置を 1 回だけ取得する (常時追跡はしないので電池への負担は小さい)。
/// 取得できればその座標でパスを計算し、取得できなければ前回の測位
/// (24 時間以内) を使い、それもなければ川崎 (固定) で計算する。
@MainActor
final class LocationProvider: NSObject, ObservableObject {

    enum Source {
        /// まだ決まっていない (取得中)。
        case unknown
        /// 今回の GPS 測位。
        case gps
        /// 前回の GPS 測位 (今回は取れなかった)。
        case cached
        /// GPS が使えないので川崎 (固定)。
        case fallback
    }

    struct ResolvedLocation {
        let observer: Observer
        let source: Source
        /// GPS / 前回測位の座標。川崎 (固定) の場合は nil。
        let coordinate: CLLocationCoordinate2D?
        /// 高度 (m)。川崎 (固定) の場合は nil。
        let altitude: Double?
        /// 水平精度 (m)。GPS の場合のみ。
        let horizontalAccuracy: Double?
        /// 測位した時刻。川崎 (固定) の場合は nil。
        let resolvedAt: Date?
    }

    /// 川崎 (自宅付近)。GPS が使えないときのフォールバック。高さは楕円体上 5 m。
    static let fallbackObserver = Observer(latitude: 35.5356, longitude: 139.7129, height: 5)

    /// 川崎 (固定) の決着。
    static let fallbackLocation = ResolvedLocation(
        observer: fallbackObserver, source: .fallback,
        coordinate: nil, altitude: nil, horizontalAccuracy: nil, resolvedAt: nil
    )

    /// 前回の測位を有効とみなす期間。
    static let cacheValidFor: TimeInterval = 24 * 3600

    @Published private(set) var current: ResolvedLocation?

    /// 位置が決まったときに呼ばれる (GPS / 前回測位 / 川崎のいずれか)。
    var onResolved: ((ResolvedLocation) -> Void)?

    private let manager = CLLocationManager()
    private let defaults = UserDefaults.standard

    private let lastLatitudeKey = "rs44.lastLatitude"
    private let lastLongitudeKey = "rs44.lastLongitude"
    private let lastAltitudeKey = "rs44.lastAltitude"
    private let lastLocationAtKey = "rs44.lastLocationAt"

    override init() {
        super.init()
        manager.delegate = self
        // パス計算には 100 m 精度で十分。粗めにして測位を速くする。
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// 位置を 1 回だけ取得する。結果は onResolved で返す。
    func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined:
            // 許可ダイアログの結果は delegate で受け、許可されれば測位する。
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            resolveWithoutGPS()
        @unknown default:
            resolveWithoutGPS()
        }
    }

    // MARK: - 決着

    private func resolve(_ location: ResolvedLocation) {
        current = location
        onResolved?(location)
    }

    private func resolveGPS(_ location: CLLocation) {
        // 高度が明らかにおかしいときは 5 m とする (パス計算への影響は無視できる)。
        let altitude = (location.altitude.isFinite && location.altitude > -1_000 && location.altitude < 10_000)
            ? location.altitude : 5
        let observer = Observer(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            height: altitude
        )
        let resolved = ResolvedLocation(
            observer: observer, source: .gps,
            coordinate: location.coordinate, altitude: altitude,
            horizontalAccuracy: location.horizontalAccuracy,
            resolvedAt: Date()
        )
        // 次回、GPS が取れなかったときのために保存する。
        defaults.set(location.coordinate.latitude, forKey: lastLatitudeKey)
        defaults.set(location.coordinate.longitude, forKey: lastLongitudeKey)
        defaults.set(altitude, forKey: lastAltitudeKey)
        defaults.set(Date(), forKey: lastLocationAtKey)
        resolve(resolved)
    }

    /// GPS が使えないとき: 前回の測位 (24 時間以内) があれば使い、なければ川崎。
    private func resolveWithoutGPS() {
        if let cached = cachedLocation() {
            resolve(cached)
        } else {
            resolve(Self.fallbackLocation)
        }
    }

    private func cachedLocation() -> ResolvedLocation? {
        let latitude = defaults.double(forKey: lastLatitudeKey)
        let longitude = defaults.double(forKey: lastLongitudeKey)
        guard latitude != 0 || longitude != 0,
              let at = defaults.object(forKey: lastLocationAtKey) as? Date,
              Date().timeIntervalSince(at) < Self.cacheValidFor else {
            return nil
        }
        let altitude = defaults.double(forKey: lastAltitudeKey)
        return ResolvedLocation(
            observer: Observer(latitude: latitude, longitude: longitude, height: altitude),
            source: .cached,
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: nil,
            resolvedAt: at
        )
    }
}

// MARK: - CLLocationManagerDelegate

extension LocationProvider: CLLocationManagerDelegate {

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            resolveWithoutGPS()
        case .notDetermined:
            break
        @unknown default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        resolveGPS(location)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        resolveWithoutGPS()
    }
}
