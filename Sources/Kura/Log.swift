import os

/// 統合ログへの出力。NSLog と違い privacy 指定で他アプリ由来の文字列をマスクできる。
/// category はログの絞り込み単位 (log stream --predicate 'subsystem == "io.github.ymnao.kura"')。
///
/// privacy ポリシー:
/// - 他アプリのメニュー項目タイトル → `.private` 必須 (予定・アカウント名等が入り得る)
/// - bundleId / インデックス / 状態フラグ / 数値・計測値 → `.public` (デバッグに必須、機微情報なし)
/// - String 補間はデフォルトが `.private` なので、公開したい String には明示的に `.public` を付ける
enum Log {
    static let app     = Logger(subsystem: "io.github.ymnao.kura", category: "app")
    static let scan    = Logger(subsystem: "io.github.ymnao.kura", category: "scan")
    static let fold    = Logger(subsystem: "io.github.ymnao.kura", category: "fold")
    static let hotKey  = Logger(subsystem: "io.github.ymnao.kura", category: "hotkey")
    static let ui      = Logger(subsystem: "io.github.ymnao.kura", category: "ui")
}
