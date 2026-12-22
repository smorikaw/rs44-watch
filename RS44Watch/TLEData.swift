import Foundation

/// RS-44 (NORAD 44909) の TLE と定数。
/// このファイルは Watch App ターゲットと Widget 拡張ターゲットの両方に含まれる。
enum TLEData {

    /// 組み込みの予備 TLE。2026-12-21 のパス計算で使ったものと同じセット。
    /// Epoch: 2026-12-20 09:16:29 UTC (day 26354.386)。
    /// ネットワークもキャッシュも使えないときの最終手段。
    static let bundled = """
        RS-44
        1 44909U 19096E   26354.38644111  .00000034  00000+0  82760-4 0  9992
        2 44909  82.5203 215.9713 0218425  69.0991 293.3342 12.79750877326169
        """

    static let catalogNumber = 44909
    static let name = "RS-44"

    /// CelesTrak の GP データ (TLE 形式)。1 衛星ぶんの 3 行 (名前 + 2 行) が返る。
    static let celestrakURL = URL(string: "https://celestrak.org/NORAD/elements/gp.php?CATNR=44909&FORMAT=TLE")!
}
