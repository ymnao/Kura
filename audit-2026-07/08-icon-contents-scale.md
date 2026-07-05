# 08. IconView の contentsScale をディスプレイに追従させる

- 分類: パフォーマンス (描画品質) / 優先度: 低 / 規模: 極小
- 対象: `Sources/Kura/KuraViewController.swift` (IconView)

## 背景 (なぜ問題か)

`IconView.setupSubviews` (KuraViewController.swift:462) でアイコン描画 layer の
スケールを init 時に固定している:

```swift
iconLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
```

問題点が 2 つ:

1. **`NSScreen.main` は「蔵アイコンがあるスクリーン」ではない** — `NSScreen.main` は
   キーウィンドウのあるスクリーン。popover が表示されるスクリーンと一致する保証がない。
2. **一度決めたら追従しない** — Retina (2x) と非 Retina (1x) の外部ディスプレイが混在する
   環境で、popover を表示するディスプレイが変わっても scale が古いまま。
   1x で作った layer を 2x ディスプレイで表示するとアイコンがぼやける。

CALayer 直描画 (NSImageView 不使用) はカーソル制御の難所を解決するための意図的な設計
(ARCHITECTURE.md 参照) なので維持する。NSImageView なら AppKit が自動でやってくれる
backing scale 追従だけを、AppKit 標準のフック `viewDidChangeBackingProperties` で
自前実装する。

## 実装プラン

### 1. init 時の固定値を「暫定値」に格下げし、window 追従の override を追加

`IconView` (KuraViewController.swift:419-632) に追加:

```swift
// setupSubviews 内 — init 時点では window が無いので暫定値。
// 実際の scale は viewDidChangeBackingProperties / viewDidMoveToWindow で window から取り直す。
iconLayer.contentsScale = 2.0

/// window の backing scale (Retina 1x/2x) が変わった時に layer のスケールを追従させる。
/// CALayer 直描画 (NSImageView 不使用) のため、AppKit が自動でやる backing 追従を自前で行う。
/// これがないと 1x ディスプレイで作られた layer が 2x ディスプレイでぼやける (逆も然り)。
override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateIconLayerScale()
}

private func updateIconLayerScale() {
    guard let scale = window?.backingScaleFactor else { return }
    if iconLayer.contentsScale != scale {
        iconLayer.contentsScale = scale
    }
}
```

### 2. viewDidMoveToWindow でも呼ぶ

既存の `viewDidMoveToWindow` override (KuraViewController.swift:517-520,
cursor rect 用) に 1 行足す:

```swift
override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    window?.invalidateCursorRects(for: self)
    updateIconLayerScale()   // 追加: window 決定時点で実際の backing scale を反映
}
```

`viewDidChangeBackingProperties` は「window に載った後の scale 変化」しか拾わない
ケースがあるため、初回は `viewDidMoveToWindow` で確実に反映する。

## 検証手順

Retina + 非 Retina の 2 ディスプレイ環境で:

1. 蔵アイコンを Retina 側メニューバーに置いて popover を開き、アイコンがシャープなこと
2. (macOS の「ディスプレイの配置」でメインを切り替えるなどして) 非 Retina 側で popover を
   開き直し、その後 Retina 側に戻してもぼやけないこと
3. 単一ディスプレイ環境での回帰がないこと (見た目変化なし)

Retina 混在環境がない場合は、システム設定 → ディスプレイの解像度スケーリング変更で
`viewDidChangeBackingProperties` が発火することをログで確認する程度でよい
(低リスク変更なのでそこまでで十分)。

## リスク・注意点

- `contentsScale` の変更は `CALayer.contents` に NSImage を入れている場合、
  layer が適切な representation を選び直すトリガーになる。NSImage (multi-rep) を
  そのまま contents に入れている現状の構造で機能する。
- ほぼゼロリスクの変更。fix/minor-quality PR に含める。

## 見積もり

15 分。
