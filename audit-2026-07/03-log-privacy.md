# 03. ログのプライバシー対策 (NSLog → os.Logger 移行)

- 分類: セキュリティ (プライバシー) / 優先度: 中 / 規模: 中 (機械的置換が主)
- 対象: `Sources/Kura/` 全体 (NSLog 呼び出し全箇所)

## 背景 (なぜ問題か)

現状すべてのログが `NSLog` で、内容が**無加工で統合ログ (unified log) に残る**。
統合ログは同一 Mac の管理者が `log show` で閲覧でき、sysdiagnose にも同梱される
(Apple にフィードバック送信すると渡る)。

特に問題なのは**他アプリのメニュー項目タイトル**を含む行:

- `KuraViewController.swift:386` — `NSLog("[Kura] menu activate: %@", item.title)`
- `MenuBarDispatcher.swift:12` — `NSLog("[Kura] press: \"%@\" ...", item.title)`

メニューバーアプリのメニューには、アカウント名 / メールアドレス (同期系アプリ)、
VPN の接続先、カレンダーの予定タイトル、クリップボード履歴の断片などが含まれ得る。
Kura は AX 権限で他アプリの内部を覗く立場なので、覗いた内容をログに書き残すことには
特に慎重であるべき (「画面録画しない」を売りにするアプリの姿勢としても一貫させたい)。

`os.Logger` に移行すると、`\(value, privacy: .private)` を付けた補間値はログ上
`<private>` にマスクされる (開発時は `log config` や Console.app の設定で表示可能)。

## 実装プラン

### 1. Logger 定義を 1 ファイルに集約

新規ファイル `Sources/Kura/Log.swift`:

```swift
import os

/// 統合ログへの出力。NSLog と違い privacy 指定で他アプリ由来の文字列をマスクできる。
/// category はログの絞り込み単位 (log stream --predicate 'subsystem == "io.github.ymnao.kura"')。
enum Log {
    static let app     = Logger(subsystem: "io.github.ymnao.kura", category: "app")
    static let scan    = Logger(subsystem: "io.github.ymnao.kura", category: "scan")
    static let fold    = Logger(subsystem: "io.github.ymnao.kura", category: "fold")
    static let hotKey  = Logger(subsystem: "io.github.ymnao.kura", category: "hotkey")
    static let ui      = Logger(subsystem: "io.github.ymnao.kura", category: "ui")
}
```

### 2. privacy ポリシーを決めて置換

ポリシー (このリポジトリでの判断基準として明文化する):

| データ | privacy | 理由 |
|---|---|---|
| **他アプリのメニュー項目タイトル** | `.private` | 他アプリの内部情報。予定・アカウント名等が入り得る |
| bundleId / アプリ数 / インデックス | `.public` | デバッグに必須。インストール済みアプリ名程度の情報量で、popover の不具合調査に不可欠 |
| 計測値 (foldTiming の ms)・状態フラグ | `.public` | 機微情報なし |
| ホットキーの keyCode / modifiers | `.public` | キーの組み合わせ自体は機微でない (入力内容ではない) |

置換対象の全箇所 (grep -n "NSLog" で確認、v1.0.0 時点):

**タイトルを含む行 (→ `.private` 必須):**

```swift
// KuraViewController.swift:386
Log.ui.info("menu activate: \(item.title, privacy: .private)")

// MenuBarDispatcher.swift:12
Log.ui.info("press: \(item.title, privacy: .private) usingStatusItem=\(usingStatusItem) err=\(err.rawValue)")
```

**それ以外 (→ 補間はデフォルトで private になるため、public にしたい値へ明示的に `.public` を付ける):**

`os.Logger` は**文字列補間のデフォルトが `.private`** なので、bundleId 等を読みたい行は
明示的に `.public` を付ける必要がある点に注意。

```swift
// AppDelegate.swift:99
Log.app.info("launch: AXIsProcessTrusted=\(AccessibilityPermission.requestIfNeeded())")

// AppDelegate.swift:193 (updateStatusIcon フォールバック)
Log.app.warning("updateStatusIcon: SF Symbol unavailable — fallback to text")

// AppDelegate.swift:227 (foldOnLaunch skipped)
Log.fold.info("foldOnLaunch skipped (folded=\(self.isFolded) leftOfMain=\(self.isSeparatorOnLeftOfMain))")

// AppDelegate.swift:393 (applyScanResult)
Log.scan.info("applyScanResult result=\(summary, privacy: .public) lastScanResult=\(self.lastScanResult.count)")

// AppDelegate.swift:534 (foldTiming)
Log.fold.info("foldTiming \(triggerLabel, privacy: .public) \(resultLabel, privacy: .public) layout=\(layoutMs)ms detail=\(detailMs)ms")

// AppDelegate.swift:571 (commitFold)
Log.fold.info("commitFold sepLen=\(self.separatorItem.length) lastScanResult=\(self.lastScanResult.count)")

// AppDelegate.swift:630 (dismiss popover)
Log.ui.debug("dismiss popover: \(reason, privacy: .public)")

// KuraViewController.swift:402 (reorder applied) / 780 (dnd reorder)
Log.ui.info("reorder applied \(oldIndex)→\(newIndex)")
Log.ui.info("dnd reorder \(bundleId, privacy: .public) \(oldIndex)→\(clamped)")

// MenuBarScanner.swift:15, 21, 27, 70 (scan 失敗 / drift / 件数)
Log.scan.error("scan: \(bundleId, privacy: .public) AXExtrasMenuBar fail")
Log.scan.error("scan: \(bundleId, privacy: .public) AXChildren fail")
Log.scan.error("scan: \(bundleId, privacy: .public) layout drift expected=\(app.menuBarItemCount) actual=\(children.count)")
Log.scan.info("scan: \(bundleId, privacy: .public) statusItems=\(items.count) topLevel=\(topLevel.count)")

// HotKeyManager.swift:77, 88, 92, 99, 116 (登録/解除)
Log.hotKey.warning("register skipped: shared handler not installed (retry on next update)")
Log.hotKey.error("register failed status=\(status) keyCode=\(keyCode) modifiers=\(modifiers)")
Log.hotKey.info("registered keyCode=\(keyCode) modifiers=\(modifiers)")
Log.hotKey.error("unregister failed status=\(status)")
Log.hotKey.error("InstallEventHandler failed status=\(status)")

// PreferencesStore.swift:121 (launchAtLogin 失敗)
Log.app.error("launchAtLogin set(\(newValue)) failed: \(String(describing: error), privacy: .public)")
```

`[Kura]` プレフィックスは subsystem で代替されるので削除する。

### 3. レベルの使い分け

- `.debug` — dismiss popover 等の高頻度・調査時のみ必要な行 (デフォルトではディスクに永続化されない)
- `.info` — 通常の動作トレース
- `.warning` / `.error` — フォールバック発動・失敗系

### 4. 数値の補間について

Int / Double / Bool の補間はデフォルト public なので privacy 指定不要。
`String` 補間だけがデフォルト private になる。上記の書き分けはこれを前提にしている。

## 検証手順

1. ビルドして起動後:
   ```bash
   log stream --predicate 'subsystem == "io.github.ymnao.kura"' --level debug
   ```
   で各カテゴリのログが流れること。
2. popover からメニュー項目を発火し、`menu activate: <private>` とマスクされること。
3. `log show --last 5m --predicate 'subsystem == "io.github.ymnao.kura"'` でも同様に
   タイトルが `<private>` であること (stream と show で挙動が同じか念のため両方見る)。
4. ARCHITECTURE.md に os.Logger 移行と privacy ポリシー表を追記する
   (今後ログを足す人が同じ基準で書けるように)。

## リスク・注意点

- **デバッグ時にタイトルが見えなくなる**。開発中に必要なら
  `sudo log config --subsystem io.github.ymnao.kura --mode "private_data:on"`
  で一時的に解除できる (macOS 14 では profile なしでは効かない場合がある。
  その場合は開発ビルドでのみ `.private` を外すのではなく、Console.app で
  「Include Info/Debug Messages」を有効にした上で必要箇所に一時ログを足す運用にする。
  恒久コードの privacy を緩めないこと)。
- `Logger` の補間はコンパイル時に os_log フォーマットへ変換されるため、
  `String(format:)` の事前組み立てを挟むと privacy 指定が効かなくなる。
  **必ず補間で直接書く**こと。
- @MainActor 外 (Task.detached 内 / MenuBarScanner 等) からも Logger は安全に呼べる
  (os.Logger は Sendable)。

## 見積もり

1〜1.5 時間 (置換 + 動作確認)。
