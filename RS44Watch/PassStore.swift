import Foundation
import GPKit

// MARK: - モデル

/// 1 回のパス。時刻はすべて Date (内部は UTC)。表示は JST に変換する。
struct PassInfo: Identifiable, Hashable {
    /// AOS (仰角 6° に上がる時刻)。パス開始時にすでに上がっている場合は nil。
    let rise: Date?
    /// TCA (最大仰角の時刻)。
    let culmination: Date
    /// LOS (仰角 6° に下がる時刻)。パス終了時にまだ上がっている場合は nil。
    let set: Date?
    /// 最大仰角 (度)。
    let maxElevation: Double
    /// TCA での方位角 (度、北を 0 とする時計回り)。
    let tcaAzimuth: Double

    var id: Date { culmination }

    var duration: TimeInterval? {
        guard let rise, let set else { return nil }
        return set.timeIntervalSince(rise)
    }

    /// 指定時刻がこのパスの中 (AOS〜LOS) か。
    func contains(_ date: Date) -> Bool {
        let start = rise ?? .distantPast
        let end = set ?? .distantFuture
        return date >= start && date <= end
    }
}

enum PassError: Error, LocalizedError {
    case networkFailed
    case noElementSet

    var errorDescription: String? {
        switch self {
        case .networkFailed:
            return String(localized: "TLE の取得に失敗しました")
        case .noElementSet:
            return String(localized: "TLE を読み込めませんでした")
        }
    }
}

// MARK: - 計算エンジン

/// 1 つの TLE からパスと look を計算する。GPKit (SGP4) を使う。
struct PassEngine {
    let propagator: Propagator
    /// TLE の epoch (UTC)。
    let epoch: Date
    /// 観測地。
    let observer: Observer

    init(tleText: String, observer: Observer) throws {
        let file = try ElementSets.read(tleText, as: .tle)
        guard let set = file.elementSets.first else { throw PassError.noElementSet }
        self.propagator = try Propagator(set)
        self.epoch = set.epoch.date
        self.observer = observer
    }

    /// 指定時刻から 24 時間のパス (仰角 6° 以上)。
    func passes(from now: Date) -> [PassInfo] {
        guard let start = try? Epoch(now) else { return [] }
        let found = propagator.passes(
            over: observer,
            from: start,
            for: .seconds(86_400),
            above: PassStore.minElevation
        )
        return found.map { pass in
            PassInfo(
                rise: pass.rise?.time.date,
                culmination: pass.culmination.time.date,
                set: pass.set?.time.date,
                maxElevation: pass.culmination.look.elevation,
                tcaAzimuth: pass.culmination.look.azimuth
            )
        }
    }

    /// 指定時刻の look (方位角・仰角・距離・距離変化率)。
    func look(at date: Date) throws -> Look {
        try propagator.look(from: observer, at: Epoch(date))
    }
}

// MARK: - TLE 取得・キャッシュ・パス計算

/// App と Widget で共有する処理。
/// App Group は使わない: App と Widget はそれぞれ自分の UserDefaults に
/// TLE をキャッシュし、必要に応じて自分で CelesTrak から取得する。
/// (App Group を使うと開発者アカウントでの追加設定が必要になるため、v1 では避けた。)
enum PassStore {

    /// 6° 以下のパスは表示しない (ユーザーのルール)。
    static let minElevation = 6.0

    /// RS-44 の FT4 運用周波数 (ドップラー補正の基準、Hz)。
    /// 反転トランスポンダー: アップリンク + ダウンリンク = 581.605 MHz。
    /// FT4 はダウンリンク帯域の下端あたり (435.612 MHz) を使う。
    static let downlinkHz = 435_612_000.0
    static let uplinkHz = 145_993_000.0

    /// TLE epoch がこれより古いと「古い TLE」警告を出す。
    static let staleAfterDays = 3.0

    /// キャッシュを「新しい」とみなす期間。この間はネットワークに出ない。
    static let cacheFreshFor: TimeInterval = 6 * 3600

    private static let tleTextKey = "rs44.tleText"
    private static let tleFetchedAtKey = "rs44.tleFetchedAt"

    enum TLESource {
        case fresh    // 今回 CelesTrak から取得
        case cached   // UserDefaults のキャッシュ
        case bundled  // アプリ内蔵の予備 TLE
    }

    struct PassData {
        let engine: PassEngine
        let passes: [PassInfo]
        let tleSource: TLESource
        let tleFetchedAt: Date?
        let computedAt: Date
        /// 計算に使った観測地 (GPS / 前回測位 / 川崎)。
        let location: LocationProvider.ResolvedLocation

        /// TLE epoch からの経過日数。
        var tleAgeDays: Double {
            Date().timeIntervalSince(engine.epoch) / 86_400
        }

        var isStale: Bool { tleAgeDays > PassStore.staleAfterDays }

        /// 次のパス (進行中のものを含む)。
        var currentOrNextPass: PassInfo? {
            let now = Date()
            return passes.first { ($0.set ?? .distantFuture) >= now }
        }

        /// 現在進行中のパス。
        var currentPass: PassInfo? {
            passes.first { $0.contains(Date()) }
        }
    }

    /// TLE を取得して 24 時間分のパスを計算する。
    /// force が false のとき、6 時間以内に取得したキャッシュがあればネットワークに出ない。
    /// ネットワーク失敗時はキャッシュ、なければ組み込み TLE を使う。
    /// location は計算に使う観測地 (GPS 測位済みのもの)。
    static func refresh(force: Bool, location: LocationProvider.ResolvedLocation) async -> Result<PassData, PassError> {
        let now = Date()
        let defaults = UserDefaults.standard

        var load: (text: String, source: TLESource, fetchedAt: Date?)?
        if !force,
           let cached = defaults.string(forKey: tleTextKey),
           let fetchedAt = defaults.object(forKey: tleFetchedAtKey) as? Date,
           now.timeIntervalSince(fetchedAt) < cacheFreshFor {
            load = (cached, .cached, fetchedAt)
        }

        if load == nil {
            if let fetched = await fetchTLE() {
                defaults.set(fetched, forKey: tleTextKey)
                defaults.set(now, forKey: tleFetchedAtKey)
                load = (fetched, .fresh, now)
            } else if let cached = defaults.string(forKey: tleTextKey) {
                let fetchedAt = defaults.object(forKey: tleFetchedAtKey) as? Date
                load = (cached, .cached, fetchedAt)
            } else {
                load = (TLEData.bundled, .bundled, nil)
            }
        }

        guard let load else { return .failure(.networkFailed) }
        do {
            let engine = try PassEngine(tleText: load.text, observer: location.observer)
            return .success(PassData(
                engine: engine,
                passes: engine.passes(from: now),
                tleSource: load.source,
                tleFetchedAt: load.fetchedAt,
                computedAt: now,
                location: location
            ))
        } catch {
            // 読み込めない TLE (壊れたキャッシュ等) は捨てて組み込み TLE で再試行する。
            if load.source != .bundled {
                defaults.removeObject(forKey: tleTextKey)
                defaults.removeObject(forKey: tleFetchedAtKey)
                if let engine = try? PassEngine(tleText: TLEData.bundled, observer: location.observer) {
                    return .success(PassData(
                        engine: engine,
                        passes: engine.passes(from: now),
                        tleSource: .bundled,
                        tleFetchedAt: nil,
                        computedAt: now,
                        location: location
                    ))
                }
            }
            return .failure(.noElementSet)
        }
    }

    /// 同期で組み込み TLE だけから計算する (Widget のスナップショット用)。
    static func bundledPasses(
        from now: Date = Date(),
        location: LocationProvider.ResolvedLocation = LocationProvider.fallbackLocation
    ) -> PassData? {
        guard let engine = try? PassEngine(tleText: TLEData.bundled, observer: location.observer) else { return nil }
        return PassData(
            engine: engine,
            passes: engine.passes(from: now),
            tleSource: .bundled,
            tleFetchedAt: nil,
            computedAt: now,
            location: location
        )
    }

    private static func fetchTLE() async -> String? {
        var request = URLRequest(url: TLEData.celestrakURL)
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.contains("44909") else {
                return nil
            }
            return text
        } catch {
            return nil
        }
    }
}

// MARK: - JST 表示

enum JST {
    static let timeZone = TimeZone(identifier: "Asia/Tokyo")!

    private static func formatter(dateFormat: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.timeZone = timeZone
        formatter.dateFormat = dateFormat
        return formatter
    }

    /// "19:13:15"
    static func time(_ date: Date) -> String {
        formatter(dateFormat: "HH:mm:ss").string(from: date)
    }

    /// "19:13"
    static func shortTime(_ date: Date) -> String {
        formatter(dateFormat: "HH:mm").string(from: date)
    }

    /// "12/21 19:13"
    static func dateTime(_ date: Date) -> String {
        formatter(dateFormat: "M/d HH:mm").string(from: date)
    }

    /// "12/21 19:13:15"
    static func full(_ date: Date) -> String {
        formatter(dateFormat: "M/d HH:mm:ss").string(from: date)
    }

    /// "01:23:45" (HH:MM:SS)。負の値は 00:00:00。
    static func countdown(from now: Date, to target: Date) -> String {
        let seconds = max(0, Int(target.timeIntervalSince(now)))
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    /// "15分12秒"
    static func durationString(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(localized: "\(total / 60)分\(total % 60)秒")
    }

    /// "435.6120 MHz" (100 Hz 刻み。ドップラーは最大 ~50 Hz/s で変わる)
    static func mhz(_ hz: Double) -> String {
        String(format: "%.4f MHz", hz / 1_000_000)
    }
}
