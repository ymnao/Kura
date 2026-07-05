# 07. アプリ切替通知の購読スコープ化

- 分類: パフォーマンス (アイドルコストゼロ化) / 優先度: 低 / 規模: 小
- 対象: `Sources/Kura/AppDelegate.swift`

## 背景 (なぜ問題か)

`NSWorkspace.didActivateApplicationNotification` の購読が
`applicationDidFinishLaunching` (AppDelegate.swift:122-127) で常時登録されている。
この通知の用途は「popover 表示中に Cmd+Tab 等で他アプリへフォーカスが移ったら閉じる」
(`handleOtherAppActivated`) だけなのに、**popover が閉じている間もアプリ切替のたびに
callback が走る**。

`popover.isShown` guard で即 return するためコストは µs 級で実害はない。ただし
同じ目的・同じライフサイクルの `outsideClickMonitor` (外クリック監視) は
`popoverDidShow` / `popoverDidClose` で付け外しする設計になっており (AppDelegate.swift:591-617)、
**一貫性がない**。ARCHITECTURE.md が掲げる「アイドル CPU = 0%」の設計思想に合わせ、
popover のライフサイクルに購読を閉じ込める。

## 実装プラン

### 1. 起動時の常時購読を削除

`applicationDidFinishLaunching` から以下を削除 (AppDelegate.swift:122-127):

```swift
NSWorkspace.shared.notificationCenter.addObserver(
    self,
    selector: #selector(handleOtherAppActivated(_:)),
    name: NSWorkspace.didActivateApplicationNotification,
    object: nil
)
```

### 2. popover 表示中だけ購読する

`startOutsideClickMonitor` / `stopOutsideClickMonitor` (AppDelegate.swift:599-617) を
「popover 監視一式」の開始/停止に拡張する。メソッド名も実態に合わせて変える:

```swift
func popoverDidShow(_ notification: Notification) {
    startPopoverDismissMonitors()
}

func popoverDidClose(_ notification: Notification) {
    stopPopoverDismissMonitors()
}

/// popover を閉じるための監視一式 (外クリック + 他アプリ activate) を開始する。
/// popover が開いている間だけ生きる。アイドル時 (popover 閉) のコストをゼロにするため
/// applicationDidFinishLaunching では登録しない。
private func startPopoverDismissMonitors() {
    guard outsideClickMonitor == nil else { return }
    outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
        matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    ) { [weak self] _ in
        Task { @MainActor [weak self] in
            self?.dismissPopover(reason: "outside click")
        }
    }
    // 他アプリへのフォーカス移動 (Cmd+Tab 等、マウス経由でない切替) を拾う。
    // global monitor と同じライフサイクルで付け外しする。
    NSWorkspace.shared.notificationCenter.addObserver(
        self,
        selector: #selector(handleOtherAppActivated(_:)),
        name: NSWorkspace.didActivateApplicationNotification,
        object: nil
    )
}

private func stopPopoverDismissMonitors() {
    if let monitor = outsideClickMonitor {
        NSEvent.removeMonitor(monitor)
        outsideClickMonitor = nil
    }
    NSWorkspace.shared.notificationCenter.removeObserver(
        self,
        name: NSWorkspace.didActivateApplicationNotification,
        object: nil
    )
}
```

ポイント:

- **二重登録防止**: `guard outsideClickMonitor == nil` が実質的な二重登録ガードを兼ねる
  (monitor と observer は必ずペアで登録/解除されるため)。selector ベースの addObserver は
  同一 (observer, selector, name) でも重複登録されるので、このガードに乗せることが重要。
- `removeObserver(self, name:object:)` は登録がない状態で呼んでも安全 (no-op)。
- `handleOtherAppActivated` 本体 (AppDelegate.swift:621-625) は変更不要。
  `dismissPopover` 内の `popover.isShown` guard も残す (popover close 直後の
  in-flight 通知に対する防御として引き続き有効)。

## 検証手順

1. popover を開く → 他アプリのウィンドウをクリック → 閉じる (外クリック経路)
2. popover を開く → Cmd+Tab で他アプリへ → 閉じる (activate 経路)
3. popover を開く → 蔵アイコン再クリック → 閉じる → その後 Cmd+Tab を繰り返しても
   `dismiss popover` ログが一切出ないこと (購読が外れている確認)
4. 開閉を高速に繰り返して (連打)、monitor/observer のリーク・二重発火がないこと
5. D&D (アイコン並び替え) 後に他アプリへフォーカス → 閉じること
   (`.applicationDefined` + 手動 close 制御にした本来の動機の回帰確認)

## リスク・注意点

- `popoverDidShow` / `popoverDidClose` は NSPopoverDelegate 経由で必ず対で呼ばれる想定
  だが、万一 close 経路が飛んだ場合でも次の `startPopoverDismissMonitors` の guard で
  二重登録は起きない (observer が残留する可能性はあるが、残留時の挙動 = 現状の常時購読と
  同じなので劣化にはならない)。
- 実測効果はほぼゼロ (µs 級 × アプリ切替頻度)。これは「思想の一貫性」のための変更なので、
  他の修正のついで (fix/minor-quality PR) に含める位置づけが適切。

## 見積もり

20 分。
