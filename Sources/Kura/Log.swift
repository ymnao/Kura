import os

/// 統合ログへの出力。NSLog と違い privacy 指定で他アプリ由来の文字列をマスクできる。
/// category はログの絞り込み単位 (log stream --predicate 'subsystem == "io.github.ymnao.kura"')。
///
/// privacy ポリシー:
/// - 他アプリのメニュー項目タイトル → `.private` 必須 (予定・アカウント名等が入り得る)
/// - bundleId / インデックス / 状態フラグ / 数値・計測値 → `.public` (デバッグに必須、機微情報なし)
/// - String 補間はデフォルトが `.private` なので、公開したい String には明示的に `.public` を付ける
///
/// レベル別ポリシー (os_log の永続化挙動と直接対応する):
/// - `.debug` / `.info` → メモリのみ (persist されない)。`log show` は `--info`/`--debug`
///   を付けても稼働中のログしか出さず、再起動や時間経過で消える。開発時の詳細トレース用。
/// - `.notice` → ディスクに persist される。**事後に `log show` で追跡したい計測ログ**
///   (foldTiming など) はこのレベルを使う。
/// - `.warning` / `.error` / `.fault` → ディスク persist + Console.app デフォルト表示。
///   異常系のみ。
enum Log {
    private static let subsystem = "io.github.ymnao.kura"

    static let app    = Logger(subsystem: subsystem, category: "app")
    static let scan   = Logger(subsystem: subsystem, category: "scan")
    static let fold   = Logger(subsystem: subsystem, category: "fold")
    static let hotkey = Logger(subsystem: subsystem, category: "hotkey")
    static let ui     = Logger(subsystem: subsystem, category: "ui")
}
