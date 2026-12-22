import SwiftUI
import GPKit

// MARK: - パス詳細の共通行

/// パスの詳細行 (AOS / TCA / LOS / 最大仰角 / TCA 方位 / 継続時間)。
struct PassDetailRowsView: View {
    let pass: PassInfo

    var body: some View {
        LabeledContent("AOS", value: pass.rise.map(JST.time) ?? "—")
        LabeledContent("TCA", value: JST.time(pass.culmination))
        LabeledContent("LOS", value: pass.set.map(JST.time) ?? "—")
        LabeledContent("最大仰角", value: "\(Int(pass.maxElevation.rounded()))°")
        LabeledContent("TCA 方位", value: "\(Int(pass.tcaAzimuth.rounded()))°")
        if let duration = pass.duration {
            LabeledContent("継続時間", value: JST.durationString(duration))
        }
    }
}

/// リアルタイムの look 行 (仰角・方位角とドップラー補正済み周波数)。
struct LiveLookRowsView: View {
    let look: Look?

    var body: some View {
        if let look {
            Text("仰角 \(Int(look.elevation.rounded()))°　方位 \(Int(look.azimuth.rounded()))°")
                .font(.system(.body, design: .monospaced))
            Text("↓ \(JST.mhz(look.received(from: PassStore.downlinkHz)))")
                .font(.system(.body, design: .monospaced))
            Text("↑ \(JST.mhz(look.transmit(toBeReceivedAt: PassStore.uplinkHz)))")
                .font(.system(.body, design: .monospaced))
        }
    }
}

// MARK: - 天頂から見たパスの図

/// 1 回のパスの軌跡 (方位角・仰角のサンプル列) と AOS / TCA / LOS の位置。
/// パス詳細画面で一度だけ計算し、描画のたびに再計算しない。
struct SkyTrack {
    /// 軌跡 (AOS 側から LOS 側へ)。
    let points: [(azimuth: Double, elevation: Double)]
    let aos: (azimuth: Double, elevation: Double)?
    let tca: (azimuth: Double, elevation: Double)
    let los: (azimuth: Double, elevation: Double)?

    init(engine: PassEngine, pass: PassInfo, windowStart: Date, windowEnd: Date) {
        let start = pass.rise ?? windowStart
        let end = pass.set ?? windowEnd
        var points: [(azimuth: Double, elevation: Double)] = []
        if end > start {
            // 30 秒刻み、最大 90 点。
            let step = max(30, end.timeIntervalSince(start) / 90)
            var t = start
            while t < end {
                if let look = try? engine.look(at: t) {
                    points.append((look.azimuth, look.elevation))
                }
                t = t.addingTimeInterval(step)
            }
            if let look = try? engine.look(at: end) {
                points.append((look.azimuth, look.elevation))
            }
        }
        self.points = points
        if let rise = pass.rise, let look = try? engine.look(at: rise) {
            self.aos = (look.azimuth, look.elevation)
        } else {
            self.aos = nil
        }
        if let look = try? engine.look(at: pass.culmination) {
            self.tca = (look.azimuth, look.elevation)
        } else {
            self.tca = (pass.tcaAzimuth, pass.maxElevation)
        }
        if let set = pass.set, let look = try? engine.look(at: set) {
            self.los = (look.azimuth, look.elevation)
        } else {
            self.los = nil
        }
    }
}

/// 天頂から見たパスの図 (極座標プロット)。
/// 中心が天頂、外周が地平線 (仰角 0°)。同心円は仰角 30° / 60°。北が上。
struct SkyPlotView: View {
    let track: SkyTrack
    let engine: PassEngine
    let pass: PassInfo
    /// 現在時刻 (パス進行中の衛星位置表示用)。
    let now: Date

    var body: some View {
        // GeometryReader で正方形のサイズを明示する。Canvas だけに高さを与えると
        // List のレイアウト次第で幅が 0 になることがあり、その場合 radius が
        // 負になって図が何も描かれないため。
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = max(0, min(size.width, size.height) / 2 - 6)
                guard radius > 0 else { return }
                drawGraticule(context: &context, center: center, radius: radius)
                drawTrack(context: &context, center: center, radius: radius)
                drawMarkers(context: &context, center: center, radius: radius)
                drawLivePosition(context: &context, center: center, radius: radius)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 190)
    }

    /// 極座標 (方位角・仰角) を図上の点に変換する。北が上、時計回り。
    private func point(azimuth: Double, elevation: Double, center: CGPoint, radius: CGFloat) -> CGPoint {
        let r = radius * (90 - elevation) / 90
        let a = azimuth * .pi / 180
        return CGPoint(x: center.x + r * CGFloat(sin(a)), y: center.y - r * CGFloat(cos(a)))
    }

    /// 地平線・仰角リング・十字線・方位ラベル。
    private func drawGraticule(context: inout GraphicsContext, center: CGPoint, radius: CGFloat) {
        for el in [0.0, 30.0, 60.0] {
            let r = radius * (90 - el) / 90
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(.gray.opacity(el == 0 ? 0.8 : 0.4)),
                lineWidth: el == 0 ? 1 : 0.5
            )
        }
        // 十字線 (N-S / E-W)。
        context.stroke(
            Path { p in
                p.move(to: CGPoint(x: center.x, y: center.y - radius))
                p.addLine(to: CGPoint(x: center.x, y: center.y + radius))
                p.move(to: CGPoint(x: center.x - radius, y: center.y))
                p.addLine(to: CGPoint(x: center.x + radius, y: center.y))
            },
            with: .color(.gray.opacity(0.3)),
            lineWidth: 0.5
        )
        // 方位ラベル (地平線の外側)。
        for (label, az) in [("N", 0.0), ("E", 90.0), ("S", 180.0), ("W", 270.0)] {
            let p = point(azimuth: az, elevation: -8, center: center, radius: radius)
            context.draw(Text(label).font(.caption2).foregroundStyle(.secondary), at: p)
        }
        // 仰角リングのラベル。
        for el in [30.0, 60.0] {
            let p = point(azimuth: 0, elevation: el, center: center, radius: radius)
            context.draw(
                Text("\(Int(el))°").font(.caption2).foregroundStyle(.secondary),
                at: CGPoint(x: p.x + 16, y: p.y)
            )
        }
    }

    /// 軌跡。
    private func drawTrack(context: inout GraphicsContext, center: CGPoint, radius: CGFloat) {
        guard track.points.count > 1 else { return }
        var path = Path()
        path.move(to: point(azimuth: track.points[0].azimuth, elevation: track.points[0].elevation, center: center, radius: radius))
        for pt in track.points.dropFirst() {
            path.addLine(to: point(azimuth: pt.azimuth, elevation: pt.elevation, center: center, radius: radius))
        }
        context.stroke(path, with: .color(.cyan), lineWidth: 2)
    }

    /// AOS / TCA / LOS のマーカーとラベル。
    private func drawMarkers(context: inout GraphicsContext, center: CGPoint, radius: CGFloat) {
        if let aos = track.aos {
            drawMarker(context: &context, at: point(azimuth: aos.azimuth, elevation: aos.elevation, center: center, radius: radius), label: "AOS", color: .green)
        }
        drawMarker(context: &context, at: point(azimuth: track.tca.azimuth, elevation: track.tca.elevation, center: center, radius: radius), label: "TCA", color: .orange)
        if let los = track.los {
            drawMarker(context: &context, at: point(azimuth: los.azimuth, elevation: los.elevation, center: center, radius: radius), label: "LOS", color: .red)
        }
    }

    private func drawMarker(context: inout GraphicsContext, at p: CGPoint, label: String, color: Color) {
        let r: CGFloat = 4
        context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(color))
        context.draw(
            Text(label).font(.caption2).foregroundStyle(.secondary),
            at: CGPoint(x: p.x + 10, y: p.y - 8)
        )
    }

    /// パス進行中の現在の衛星位置。
    private func drawLivePosition(context: inout GraphicsContext, center: CGPoint, radius: CGFloat) {
        guard pass.contains(now), let look = try? engine.look(at: now) else { return }
        let p = point(azimuth: look.azimuth, elevation: look.elevation, center: center, radius: radius)
        let r: CGFloat = 5
        context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(.white))
        context.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)), with: .color(.cyan), lineWidth: 1.5)
    }
}

// MARK: - パス詳細画面

/// 1 回のパスの詳細。24 時間一覧の行をタップすると開く。
/// 上に天頂から見たパスの図、下に AOS / TCA / LOS などの詳細。
/// パス進行中は現在の仰角・方位角とドップラー補正済み周波数も 1 秒ごとに更新する。
struct PassDetailView: View {
    let data: PassStore.PassData
    let pass: PassInfo
    /// 軌跡は画面を開いたときに一度だけ計算する。
    let track: SkyTrack

    init(data: PassStore.PassData, pass: PassInfo) {
        self.data = data
        self.pass = pass
        self.track = SkyTrack(
            engine: data.engine, pass: pass,
            windowStart: data.computedAt,
            windowEnd: data.computedAt.addingTimeInterval(86_400)
        )
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            List {
                Section {
                    SkyPlotView(track: track, engine: data.engine, pass: pass, now: now)
                }
                Section("詳細") {
                    PassDetailRowsView(pass: pass)
                }
                if pass.contains(now) {
                    Section("通過中") {
                        LiveLookRowsView(look: try? data.engine.look(at: now))
                    }
                }
            }
            .navigationTitle(String(localized: "パスの詳細"))
        }
    }
}
