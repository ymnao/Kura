# 04. AX 権限付与のイベント駆動検知

- 分類: 堅牢性 / 優先度: 中 / 規模: 小
- 対象: `Sources/Kura/AppDelegate.swift` (+ `AccessibilityPermission.swift`)

## 背景 (なぜ問題か)

warmup scan は `AppDelegate.applicationDidFinishLaunching` (AppDelegate.swift:134) で
0.1 / 2 / 5 / 10 秒後の **4 回で打ち切り**。ユーザーが AX 権限プロンプトを放置して
10 秒より後に許可した場合:

- ユーザーが popover を開く / 右クリックメニューを出すまで scan が一切走らない
- `pendingFoldOnLaunch` (起動時 fold) は初回 scan 成功時に消化される設計なので、
  権限許可が遅れると**永久に消化されない** (次回起動までリトライされない)
- popover を開けば `togglePopover` → `startScan` で回復するが、「許可したのに
  何も起きない」時間が生まれ、初回セットアップの一番大事な瞬間の UX が悪い

macOS は TCC のアクセシビリティ設定が変化したとき、分散通知
`com.apple.accessibility.api` を **DistributedNotificationCenter** に post する。
これを購読すれば「権限が付与された瞬間」をイベント駆動で拾える
(ARCHITECTURE.md の「ポーリングしない」原則とも整合する)。

## 実装プラン

### 1. AppDelegate で分散通知を購読

`applicationDidFinishLaunching` の既存 addObserver 群 (AppDelegate.swift:110-127) の後に追加:

```swift
// TCC のアクセシビリティ設定変更で post される分散通知。
// warmup scan (0.1/2/5/10s) を過ぎてから権限を許可したユーザーでも、popover を
// 開かずに scan / foldOnLaunch 消化が走るようにする (イベント駆動、ポーリングなし)。
// 注意:
// - 非公開通知名 (ドキュメント化されていないが Sonoma 時点で広く利用実績あり)。
//   将来の macOS で廃止されても warmup 4 回 + popover 開時 scan のフォールバックが
//   あるため機能欠損にはならない、という前提で採用する。
// - この通知は「どのアプリの権限が変わったか」を含まず、他アプリの変更でも飛んでくる。
//   また通知到達直後は AXIsProcessTrusted() が古い値を返すことがあるため、
//   少し遅らせてから確認する。
DistributedNotificationCenter.default().addObserver(
    self,
    selector: #selector(handleAccessibilityAPIChanged),
    name: NSNotification.Name("com.apple.accessibility.api"),
    object: nil
)
```

### 2. ハンドラ実装

AppDelegate に追加:

```swift
/// TCC アクセシビリティ設定の変更通知。自プロセスへの付与とは限らないので
/// isTrusted を確認し、未完了なら warmup と同じ経路 (startScan) に流す。
///
/// **必ず `nonisolated` で受けること**: DistributedNotificationCenter の selector 配送は
/// メインスレッド保証がない。AppDelegate は @MainActor なので、隔離されたままの
/// @objc メソッドを非メインスレッドから selector 呼び出しされると、Swift 6 の動的隔離
/// チェック (dispatch assertion) でクラッシュし得る。nonisolated で受けてから
/// `DispatchQueue.main` + `MainActor.assumeIsolated` で MainActor に戻す
/// (`HotKeyManager.dispatchHotKeyEvent` の Carbon callback と同じ、このリポジトリの既存パターン)。
///
/// 通知直後は AXIsProcessTrusted() の反映が遅れることがあるため 0.5 秒遅らせる
/// (main への hop と遅延を asyncAfter 1 回で兼ねる)。
@objc nonisolated private func handleAccessibilityAPIChanged() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        MainActor.assumeIsolated {
            guard let self = self,
                  !self.didCompleteAuthorizedScan,
                  AccessibilityPermission.isTrusted else { return }
            NSLog("[Kura] accessibility permission granted — kicking scan")  // 03 適用後は Log.scan.info
            self.startScan()
        }
    }
}
```

ポイント:

- **`didCompleteAuthorizedScan` ガード**は warmup と同じ意味 (初回成功後は何もしない)。
  権限の**取り消し**通知が来ても `isTrusted == false` で弾かれる
  (取り消し後の挙動は現状維持: 次の scan が `.unauthorized` を返し cache 保護される)。
- scan 成功 → `applyScanResult` → `consumeFoldOnLaunchIfNeeded` の既存経路がそのまま
  動くため、**foldOnLaunch の遅延消化もこの 1 本で直る**。
- `AccessibilityPermission.isTrusted` (AXIsProcessTrusted) はスレッド安全だが、
  `didCompleteAuthorizedScan` と `startScan()` は MainActor 隔離プロパティ/メソッドなので
  `assumeIsolated` ブロックの中で触ること (コンパイラが強制するはずだが、ブロックの外に
  出すリファクタをしないこと)。

### 3. popover の権限バナーも追従させる (小さなおまけ)

`KuraViewController.updatePermissionBanner` は `viewWillAppear` / `setTargets` でしか
呼ばれないため、popover を開いたまま権限を許可してもバナーが残る。
scan 成功時に `setTargets` が呼ばれてバナーは消えるので、(2) の実装だけで実質解消する。
追加対応は不要 (確認項目としてだけ挙げておく)。

### 4. 購読解除

AppDelegate はプロセス寿命と同じなので removeObserver 不要 (既存の
NSWorkspace / NotificationCenter 購読と同じ扱い)。

## 検証手順

1. システム設定 → プライバシーとセキュリティ → アクセシビリティ から Kura を OFF にして起動
2. **15 秒以上待って** (warmup 全滅を確認) からシステム設定で ON にする
3. popover を開かずに、以下を確認:
   - ログに scan kick と `applyScanResult result=items(...)` が出る
   - `foldOnLaunch` を ON にしていた場合、自動で折りたたまれる
4. 逆方向 (ON → OFF) にして何も起きないこと (ログにも kick が出ないこと)
5. 権限プロンプト経由 (tccutil reset 後の初回起動) でも 2〜3 と同様に動くこと

## リスク・注意点

- **非公開 API 名への依存**が唯一のリスク。挙動が変わっても既存の warmup /
  popover 開時 scan がフォールバックとして残るため、劣化しても現状と同じになるだけ。
  この性質 (fail-safe 側に倒れる) を実装コメントに明記しておく。
- 通知は他アプリの権限変更でも飛ぶが、ハンドラは `isTrusted` チェックだけなので
  コストは無視できる (`AXIsProcessTrusted` は軽量)。
- App Store 審査は無関係 (Kura は AX 前提なのでそもそも Mac App Store 外配布)。

## 見積もり

30 分 + 検証 30 分。
