import SwiftUI
import GPKit

@MainActor
final class PassViewModel: ObservableObject {
    /// 観測地 (GPS 測位)。位置が決まるたびにパスを計算し直す。
    let location = LocationProvider()

    @Published private(set) var data: PassStore.PassData?
    @Published private(set) var error: PassError?
    @Published private(set) var isLoading = false
    @Published private(set) var locationSource: LocationProvider.Source = .unknown

    /// 更新ボタンが押されたときに、位置が決まったら TLE も強制更新する。
    private var pendingForceRefresh = false

    init() {
        location.onResolved = { [weak self] resolved in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.locationSource = resolved.source
                let force = self.pendingForceRefresh
                self.pendingForceRefresh = false
                await self.refresh(force: force)
            }
        }
    }

    /// 起動時: 位置を取得してからパスを計算する。
    func start() {
        pendingForceRefresh = false
        location.requestLocation()
    }

    /// 更新ボタン: 位置を取り直してから TLE も強制更新する。
    func refreshNow() {
        pendingForceRefresh = true
        location.requestLocation()
    }

    private func refresh(force: Bool) async {
        guard let resolved = location.current else { return }
        isLoading = true
        defer { isLoading = false }
        switch await PassStore.refresh(force: force, location: resolved) {
        case .success(let data):
            self.data = data
            self.error = nil
        case .failure(let error):
            // 既に表示できるデータがある場合は残す (古いパスでも無いよりまし)。
            if data == nil {
                self.error = error
            }
        }
    }

    /// 指定時刻の look。パス進行中のリアルタイム表示用。
    func liveLook(at date: Date) -> Look? {
        guard let engine = data?.engine else { return nil }
        return try? engine.look(at: date)
    }
}

struct ContentView: View {
    @StateObject private var model = PassViewModel()

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                List {
                    if let data = model.data {
                        nextPassSection(data: data, now: context.date)
                        upcomingSection(data: data, now: context.date)
                        locationSection(data: data)
                        tleSection(data: data)
                        refreshSection()
                    } else if let error = model.error {
                        Section {
                            Text(error.localizedDescription)
                                .foregroundStyle(.red)
                            Button("再試行") {
                                model.refreshNow()
                            }
                        }
                    } else {
                        ProgressView("パスを計算中…")
                    }
                }
            .navigationTitle("RS-44")
            // ナビゲーションバーを隠し、「次のパス」の上の空白をなくす。
            // 更新ボタンは一覧の下部に置く。
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: PassInfo.self) { pass in
                if let data = model.data {
                    PassDetailView(data: data, pass: pass)
                }
            }
            }
            .task {
                model.start()
            }
        }
    }

    // MARK: - 次のパス

    @ViewBuilder
    private func nextPassSection(data: PassStore.PassData, now: Date) -> some View {
        Section("次のパス") {
            if let pass = data.currentOrNextPass {
                // カード全体をタップするとパス詳細 (天頂図つき) が開く。
                NavigationLink(value: pass) {
                    VStack(alignment: .leading, spacing: 4) {
                        if pass.contains(now) {
                            inProgressView(data: data, pass: pass, now: now)
                        } else {
                            upcomingPassView(pass: pass, now: now)
                        }
                        PassDetailRowsView(pass: pass)
                    }
                }
            } else {
                Text("24 時間以内のパスはありません")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func upcomingPassView(pass: PassInfo, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("AOS まで")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let rise = pass.rise {
                Text(JST.countdown(from: now, to: rise))
                    .font(.system(.title2, design: .monospaced))
            } else {
                Text("—")
            }
        }
    }

    private func inProgressView(data: PassStore.PassData, pass: PassInfo, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("通過中")
                    .font(.headline)
                    .foregroundStyle(.green)
                Spacer()
                if let set = pass.set {
                    Text("LOS まで \(JST.countdown(from: now, to: set))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LiveLookRowsView(look: model.liveLook(at: now))
        }
    }

    // MARK: - 今後のパス一覧

    @ViewBuilder
    private func upcomingSection(data: PassStore.PassData, now: Date) -> some View {
        Section("今後 24 時間") {
            let rest = data.passes.filter { ($0.set ?? .distantFuture) >= now }
            if rest.isEmpty {
                Text("パスはありません")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rest) { pass in
                    NavigationLink(value: pass) {
                        HStack {
                            Text(pass.rise.map(JST.dateTime) ?? JST.dateTime(pass.culmination))
                            Spacer()
                            // TCA 方位を示す矢印。北が上で、方位角だけ時計回りに回す。
                            Image(systemName: "arrow.up")
                                .rotationEffect(.degrees(pass.tcaAzimuth))
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityLabel(String(localized: "TCA 方位 \(Int(pass.tcaAzimuth.rounded()))°"))
                            Text("最大 \(Int(pass.maxElevation.rounded()))°")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 観測地

    @ViewBuilder
    private func locationSection(data: PassStore.PassData) -> some View {
        Section("位置") {
            let loc = data.location
            switch loc.source {
            case .gps:
                LabeledContent("測位", value: "GPS")
                if let coord = loc.coordinate {
                    LabeledContent("緯度", value: String(format: "%.4f°", coord.latitude))
                    LabeledContent("経度", value: String(format: "%.4f°", coord.longitude))
                }
                if let altitude = loc.altitude {
                    LabeledContent("高度", value: "\(Int(altitude.rounded())) m")
                }
                if let accuracy = loc.horizontalAccuracy, accuracy > 0 {
                    LabeledContent("精度", value: "±\(Int(accuracy.rounded())) m")
                }
            case .cached:
                LabeledContent("測位", value: String(localized: "GPS (前回)"))
                if let coord = loc.coordinate {
                    LabeledContent("緯度", value: String(format: "%.4f°", coord.latitude))
                    LabeledContent("経度", value: String(format: "%.4f°", coord.longitude))
                }
                if let at = loc.resolvedAt {
                    LabeledContent("取得", value: JST.dateTime(at))
                }
                Text("現在位置が取れなかったため、前回の測位を使っています。")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            case .fallback:
                LabeledContent("測位", value: String(localized: "川崎 (固定)"))
                Text("位置情報が使えないため、川崎の座標で計算しています。")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            case .unknown:
                Text("位置を確認中…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - TLE 情報

    @ViewBuilder
    private func tleSection(data: PassStore.PassData) -> some View {
        Section("TLE") {
            LabeledContent("取得元", value: tleSourceLabel(data.tleSource))
            LabeledContent("Epoch", value: JST.full(data.engine.epoch))
            LabeledContent("経過", value: String(localized: "\(data.tleAgeDays, specifier: "%.1f") 日"))
            if data.isStale {
                Text("TLE が古くなっています (3 日以上)。更新してください。")
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
        }
    }

    // MARK: - 更新

    private func refreshSection() -> some View {
        Section {
            Button {
                model.refreshNow()
            } label: {
                Label("更新", systemImage: "arrow.clockwise")
            }
            .disabled(model.isLoading)
        }
    }

    private func tleSourceLabel(_ source: PassStore.TLESource) -> String {
        switch source {
        case .fresh: return String(localized: "CelesTrak (今回取得)")
        case .cached: return String(localized: "キャッシュ")
        case .bundled: return String(localized: "組み込み (予備)")
        }
    }
}
