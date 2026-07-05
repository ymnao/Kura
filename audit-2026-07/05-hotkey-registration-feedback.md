# 05. ホットキー登録失敗のユーザーフィードバック

- 分類: 堅牢性 (UX) / 優先度: 低 / 規模: 小
- 対象: `Sources/Kura/HotKeyManager.swift`, `PreferencesWindowController.swift`, `PreferencesStore.swift`

## 背景 (なぜ問題か)

`HotKeyManager.registerHotKey` (HotKeyManager.swift:72-93) は `InstallEventHandler` /
`RegisterEventHotKey` の失敗を NSLog に書くだけで、ユーザーへのフィードバック経路がない。
環境設定の HotKeyRecorderView は録音確定時に `PreferencesStore.hotKey` へ保存 →
`.kuraPreferencesDidChange` → `AppDelegate.handlePreferencesDidChange` →
`hotKeyManager.update(...)` と非同期に流れるため、登録に失敗しても
**recorder には新しいキーが表示されたまま**になる。ユーザー視点では
「設定したのに反応しない」で、原因調査の手がかりがない。

発生頻度は低い (Carbon の RegisterEventHotKey は非排他登録なので他アプリとの衝突では
失敗しない。失敗するのは InstallEventHandler 失敗や異常な引数など稀なケース) が、
起きたときのユーザーの詰み方が悪いので、通知 1 本で塞いでおく。

## 実装プラン

方針: **HotKeyManager が失敗時に通知を post し、環境設定ウィンドウが警告表示する**。
既存の通知ベースの疎結合 (`.kuraPreferencesDidChange` の流儀) に合わせる。
戻り値の plumbing (update → AppDelegate → 環境設定) は通知の非同期性と相性が悪いので採らない。

### 1. 通知名の追加 (PreferencesStore.swift の extension Notification.Name)

```swift
/// HotKeyManager がホットキーの OS 登録に失敗したことを通知する。
/// userInfo: ["keyCode": UInt32, "modifiers": UInt32]
/// 環境設定の「ホットキー」タブが購読して警告を表示する。
static let kuraHotKeyRegistrationFailed = Notification.Name("kura.hotKey.registrationFailed")
```

### 2. HotKeyManager.registerHotKey の失敗 2 経路で post

```swift
private func registerHotKey(keyCode: UInt32, modifiers: UInt32) {
    guard Self.installSharedHandlerIfNeeded() else {
        NSLog("[Kura] HotKey register skipped: shared handler not installed (retry on next update)")
        Self.postRegistrationFailed(keyCode: keyCode, modifiers: modifiers)
        return
    }
    ...
    guard status == noErr, let ref = ref else {
        NSLog("[Kura] HotKey register failed status=\(status) keyCode=\(keyCode) modifiers=\(modifiers)")
        Self.postRegistrationFailed(keyCode: keyCode, modifiers: modifiers)
        return
    }
    ...
}

/// 登録失敗を UI (環境設定) へ通知する。HotKeyManager は @MainActor なので post も main 上。
private static func postRegistrationFailed(keyCode: UInt32, modifiers: UInt32) {
    NotificationCenter.default.post(
        name: .kuraHotKeyRegistrationFailed,
        object: nil,
        userInfo: ["keyCode": keyCode, "modifiers": modifiers]
    )
}
```

注意: `init` 経由の登録失敗 (起動時) でも post されるが、その時点で環境設定ウィンドウは
存在しないので誰も受け取らない = 現状と同じ挙動。問題なし。

### 3. 環境設定「ホットキー」タブに警告ラベルを追加

`PreferencesWindowController`:

- プロパティ追加: `private var hotKeyWarningLabel: NSTextField!`
- `buildHotKeyTab()` の stack に警告ラベルを追加 (初期状態は `isHidden = true`):

```swift
let warning = NSTextField(wrappingLabelWithString:
    "⚠ このキーを OS に登録できませんでした。別の組み合わせを試してください。")
warning.font = .systemFont(ofSize: 11)
warning.textColor = .systemOrange
warning.isHidden = true
self.hotKeyWarningLabel = warning
// stack = NSStackView(views: [row, warning, resetButton]) に変更
```

- `convenience init()` の既存 addObserver 群に購読を追加:

```swift
NotificationCenter.default.addObserver(
    self,
    selector: #selector(handleHotKeyRegistrationFailed(_:)),
    name: .kuraHotKeyRegistrationFailed,
    object: nil
)
```

- ハンドラと「成功時に警告を消す」処理:

```swift
@objc private func handleHotKeyRegistrationFailed(_ notification: Notification) {
    hotKeyWarningLabel.isHidden = false
    NSSound.beep()
}
```

警告の解除タイミング: 次にユーザーがキーを録音し直した時。
`buildHotKeyTab` の `recorder.onChange` 内で `PreferencesStore.hotKey = newHotKey` の
**前に** `hotKeyWarningLabel.isHidden = true` を入れる (登録が再失敗すれば通知で再表示される。
成功すれば消えたまま = 正しい状態収束)。
`reloadFromStore` でも `hotKeyWarningLabel?.isHidden = true` にしてウィンドウ再表示で
リセットする。

### 4. 「デフォルトに戻す」との整合

`resetHotKey` は `PreferencesStore.hotKey = .default` → 通知 → update の同経路なので
追加対応不要 (デフォルトキーの登録が失敗すれば同じ警告が出る。それで正しい)。

## 検証手順

失敗を人工的に起こすのが難しいため、検証は一時パッチで行う:

1. `registerHotKey` 冒頭に `#if DEBUG` で強制失敗パスを仮置きし、録音 → 警告表示 →
   録音し直し → 警告が消える、を確認
2. 仮置きを外して通常フロー (録音 → 動作) の回帰確認
3. 起動時失敗 (init 経路) で環境設定を後から開いても警告が出ないこと
   (これは仕様: 起動時失敗は次の update で再試行される設計のため。気になるなら
   将来「ウィンドウを開いた時に hotKeyRef == nil なら警告」を足せるが、
   HotKeyManager の状態を外へ露出する API が要るので今回はやらない)

## リスク・注意点

- HotKeyRecorderView 自体は変更しない (録音 UI の状態機械は v0.8 で固めた部分なので触らない)。
- 通知の userInfo (keyCode/modifiers) は現状ラベル文言に使わないが、
  将来「⌘F1 は登録できませんでした」のような文言にする余地として付けておく。

## 見積もり

45 分。
