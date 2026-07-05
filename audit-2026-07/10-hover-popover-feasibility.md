# 10. 【機能調査】蔵アイコンのホバーで popover を開くオプション

- 分類: 機能追加の技術調査 (監査指摘ではない) / 規模: 中
- 対象: `Sources/Kura/AppDelegate.swift`, `PreferencesStore.swift`, `PreferencesWindowController.swift`,
  (一部 `KuraViewController.swift`)

## 結論: **技術的に可能。追加権限も不要で、既存設計 (イベント駆動・ポーリングなし) とも両立する**

- NSStatusItem の button (`NSStatusBarButton`) は**自プロセスが所有する window 上の view**
  なので、`NSTrackingArea` を直接貼れば `mouseEntered` / `mouseExited` が取れる。
  アクセシビリティ権限も画面録画権限も不要 (自分の view の話なので TCC 対象外)。
- `.activeAlways` オプションを付ければ Kura が非アクティブ (accessory app の通常状態) でも
  hover イベントが届く。
- 同種機能の先行実装が存在する (Ice の "show on hover" 等)。方式は同じ tracking area ベース。

難しいのは「開く」より**「閉じる」側の UX 設計**と、既存の手動 close 制御 /
popover 内 D&D / カーソル制御 (ARCHITECTURE.md の難所) との干渉回避。以下で全て潰す。

## 方式比較 (採用: A)

| 方式 | 権限 | アイドルコスト | 判定 |
|---|---|---|---|
| **A. `NSTrackingArea` を statusItem.button に貼る** | 不要 | ゼロ (AppKit がイベント配送) | **採用** |
| B. `NSEvent.addGlobalMonitorForEvents(.mouseMoved)` で座標監視 | 不要 (mouseMoved は AX 不要) | ポインタ移動のたびに callback = 常時イベント洪水 | 却下 — 「ポーリングしない / アイドル CPU 0%」の設計原則に反する |
| C. `NSStatusItem` の非公開 API | — | — | 却下 — 論外 |

## UX 設計 (実装前に決めるべきこと)

1. **オプトイン設定**: デフォルト OFF。環境設定「一般」タブにチェックボックス
   「アイコンにポインタを乗せたときにポップオーバーを開く」を追加。
2. **開く側に意図遅延 (hover intent delay)**: メニューバーは「右上の Wi-Fi を触りに行く途中で
   蔵の上を通過する」場所なので、**250ms 程度ホバーが継続したら開く**。通過では開かない。
3. **閉じる側**: ホバーで開いた場合のみ「ボタンからも popover からもマウスが離れて
   500ms 経過」で自動 close。**クリックで開いた場合は現行挙動のまま** (外クリック等でのみ close)。
   → 「ちょっと見るだけ」はホバーで完結し、「操作したい」ならクリックで固定できる、
   という 2 モードが自然に共存する。
4. **フォーカスを奪わない**: ホバーで開くときは現行 `togglePopover` の
   `window?.makeKey()` (AppDelegate.swift:425) を**呼ばない**。ユーザーが他アプリで
   入力中にメニューバーへポインタが掠っただけでキーフォーカスが飛ぶのは致命的な UX 破壊。
   popover 内をクリックすれば AppKit が必要に応じて key にする。

## 実装プラン

### 1. PreferencesStore に `openOnHover` を追加

既存の `foldOnLaunch` (PreferencesStore.swift:95-102) と完全に同型:

```swift
private enum Keys {
    ...
    static let openOnHover = "kura.openOnHover"
}

/// 蔵アイコンへのホバーで popover を開くか。default false (クリックで開く従来動作)。
static var openOnHover: Bool {
    get { UserDefaults.standard.bool(forKey: Keys.openOnHover) }
    set {
        guard newValue != openOnHover else { return }
        UserDefaults.standard.set(newValue, forKey: Keys.openOnHover)
        NotificationCenter.default.post(name: .kuraPreferencesDidChange, object: nil)
    }
}
```

### 2. 環境設定「一般」タブにチェックボックス追加

`PreferencesWindowController.buildGeneralTab` の stack に `foldOnLaunchCheckbox` と
同型のチェックボックスを 1 個追加し、`reloadFromStore` にも 1 行足す。

### 3. AppDelegate に hover 監視を追加

```swift
/// openOnHover 有効時のみ statusItem.button に貼る tracking area。
/// 設定 OFF では貼らない = ホバー経路のコストが完全にゼロ。
private var hoverTrackingArea: NSTrackingArea?
/// hover intent (開く側 250ms) / close grace (閉じる側 500ms) の遅延タスク。
private var hoverOpenWork: DispatchWorkItem?
private var hoverCloseWork: DispatchWorkItem?
/// 現在の popover がホバー起点で開いたか。クリック起点なら自動 close しない。
private var popoverOpenedByHover = false

/// applicationDidFinishLaunching (setupStatusItem 後) と handlePreferencesDidChange から呼ぶ。
private func updateHoverTracking() {
    guard let button = statusItem.button else { return }
    if let area = hoverTrackingArea {
        button.removeTrackingArea(area)
        hoverTrackingArea = nil
    }
    guard PreferencesStore.openOnHover else { return }
    // .inVisibleRect: fold 状態でアイコン (title/image) が変わって button 幅が変化しても追従。
    // owner = self: NSTrackingArea の owner は NSResponder である必要はなく、
    // mouseEntered/mouseExited を実装した NSObject でよい (AppDelegate に @objc で実装)。
    let area = NSTrackingArea(
        rect: .zero,
        options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
        owner: self,
        userInfo: nil
    )
    button.addTrackingArea(area)
    hoverTrackingArea = area
}
```

イベントハンドラ:

```swift
@objc func mouseEntered(with event: NSEvent) {
    hoverCloseWork?.cancel()   // popover → button に戻ってきたケースで close をキャンセル
    guard !popover.isShown else { return }
    // 通過で開かないための意図遅延。250ms 後もまだ hover していれば開く。
    // (mouseExited が来たら cancel されるので「まだ hover している」は自動的に保証される)
    let work = DispatchWorkItem { [weak self] in
        guard let self = self, !self.popover.isShown,
              let button = self.statusItem.button else { return }
        self.popoverOpenedByHover = true
        self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // makeKey() は呼ばない: 他アプリで入力中のユーザーからフォーカスを奪わない。
        if let vc = self.popover.contentViewController as? KuraViewController {
            vc.setTargets(self.visibleApps)
            if !self.isFolded { self.startScan() }
        }
    }
    hoverOpenWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
}

@objc func mouseExited(with event: NSEvent) {
    hoverOpenWork?.cancel()
    scheduleHoverCloseIfNeeded()
}

/// ホバー起点で開いた popover の自動 close。500ms の猶予後、
/// 「ポインタが popover 上にもボタン上にもない」かつ「ドラッグ中でない」なら閉じる。
private func scheduleHoverCloseIfNeeded() {
    guard popover.isShown, popoverOpenedByHover else { return }
    hoverCloseWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
        guard let self = self, self.popover.isShown, self.popoverOpenedByHover else { return }
        // D&D 中 (アイコン並び替え) は閉じない。押下中の左ボタンで判定する
        // (KuraViewController に依存せず AppDelegate 単独で判定できる最も単純な方法)。
        if NSEvent.pressedMouseButtons & 0x1 != 0 {
            self.scheduleHoverCloseIfNeeded()   // 押下が終わるまで 500ms ごとに再評価
            return
        }
        let mouse = NSEvent.mouseLocation   // スクリーン座標 (左下原点)
        let overPopover = self.popover.contentViewController?.view.window?.frame.contains(mouse) ?? false
        let overButton = self.statusItem.button?.window?.frame.contains(mouse) ?? false
        if !overPopover && !overButton {
            self.dismissPopover(reason: "hover out")
        }
        // popover 上にいる場合は何もしない。popover から離れた時の再スケジュールは
        // 下記「popover 側の mouseExited 検知」(実装 4) が担当する。
    }
    hoverCloseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
}
```

既存コードへのフック:

- `applicationDidFinishLaunching`: `setupPopover()` の後に `updateHoverTracking()` を追加
- `handlePreferencesDidChange`: `updateHoverTracking()` を追加 (設定 ON/OFF の即時反映。
  tracking area の付け外しは冪等)
- `togglePopover` (クリック経路): 開くとき `popoverOpenedByHover = false` を設定
- `popoverDidClose`: `popoverOpenedByHover = false` / `hoverCloseWork?.cancel()` を追加
- `showContextMenu` (右クリック): 冒頭の `dismissPopover` はそのままで干渉なし。
  `hoverOpenWork?.cancel()` を追加 (メニュー表示直前にホバー open が発火するのを防ぐ)

### 4. popover から離れた時の close 再スケジュール

「ボタン → popover に移動して読み、popover から離れたら閉じる」を成立させるには、
popover 側の mouseExited も要る。**`loadView` の root container (現在は素の `NSView`、
KuraViewController.swift:75) を `PopoverRootView` に差し替える**方式で実装する
(VC 自体に tracking area を貼る案は不採用 — view のライフサイクルと tracking area の
再インストール責務は view 側に閉じるのがこのリポジトリの既存流儀。IconView と同じ):

```swift
// KuraViewController.swift に追加する新 class
/// popover の root container。ホバー open 時の「popover から離れたら閉じる」検知のために
/// mouseExited を closure で外へ転送する。
/// ⚠ tracking area の options に `.cursorUpdate` を**絶対に入れない**こと。
/// popover 内カーソル制御は cursor rect / CursorlessLabel / hitTest の均衡の上に
/// 成立している (ARCHITECTURE.md「カーソル制御の難所と結着」)。`.mouseEnteredAndExited`
/// のみなら cursor 評価に影響しない。
final class PopoverRootView: NSView {
    var onMouseExited: (() -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        installHoverTrackingArea()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// IconView.installTrackingArea と同じ理由で init からも updateTrackingAreas からも呼ぶ
    /// (popover 内では updateTrackingAreas の初回呼び出しが必ずしも走らないため)。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        installHoverTrackingArea()
    }

    private func installHoverTrackingArea() {
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?()
    }
}
```

`KuraViewController` 側の変更:

```swift
// プロパティ追加
var onMouseExitedPopover: (() -> Void)?

// loadView 冒頭 (KuraViewController.swift:75) を差し替え:
//   let container = NSView(frame: ...)
// →
let container = PopoverRootView(frame: NSRect(
    x: 0, y: 0,
    width: Self.preferredPopoverWidth,
    height: Self.preferredPopoverHeight
))
container.onMouseExited = { [weak self] in
    self?.onMouseExitedPopover?()
}
// 以降の container.addSubview(...) / view = container は変更なし
```

`AppDelegate.setupPopover` 内 (`vc.onReorder = ...` の並びに追加):

```swift
vc.onMouseExitedPopover = { [weak self] in
    self?.scheduleHoverCloseIfNeeded()
}
```

mouseEntered 側の転送は不要 (close の判定は `scheduleHoverCloseIfNeeded` 発火時点の
`NSEvent.mouseLocation` で行うので、「popover に入った」を明示的に追跡する必要がない。
popover 上にポインタがあれば発火時チェックで close されず、popover を離れる時に
`onMouseExitedPopover` → 再スケジュール、で辻褄が合う)。

注意: `PopoverRootView.mouseExited` は **IconView 間の移動でも発火しない**
(IconView は root の subview であり、tracking area は root の visibleRect 全体。
`.inVisibleRect` の exited は「root の可視領域から出た時」のみ)。ただし IconView の
`hitTest` override (KuraViewController.swift:496-498) は hit-test を IconView に
集めるだけで tracking には影響しないので、そのままでよい。

## 既存設計との干渉ポイントと対策 (調査で確認済み)

| 干渉先 | 確認結果 |
|---|---|
| **popover 内カーソル制御の難所** (ARCHITECTURE.md「カーソル制御の難所と結着」) | root view への tracking area は `.mouseEnteredAndExited` のみなら cursor 評価に影響しない。過去に NG だったのは `cursorUpdate` 系の経路。**`.cursorUpdate` オプションを入れない**ことを実装コメントで明記する |
| **手動 close 制御** (`.applicationDefined` + outsideClickMonitor) | 干渉なし。hover close も既存の単一入口 `dismissPopover(reason:)` を通すだけ。外クリック・他アプリ activate・アイコン再クリックの既存経路はホバー起点でも全部そのまま効く (むしろ安全側の冗長化) |
| **D&D 並び替え** | `NSEvent.pressedMouseButtons` チェックでドラッグ中の自動 close を抑止。ドラッグでポインタが popover 外に出るケースをカバー |
| **右クリックメニュー** | NSMenu の `popUp` はメニュー専用イベントループに入るため hover イベント自体が止まる。開く直前の pending open だけ cancel すればよい |
| **fold 状態** | ホバー open はクリック open と同じ `setTargets(visibleApps)` + 展開中のみ `startScan()` を踏襲。折りたたみ中の cache 表示も同じ挙動 |
| **フォーカス** | `makeKey()` を呼ばないことで解決。副作用: popover 内の最初のクリックが「window を key にするだけ」で吸われる可能性がある。その場合は `IconView` に `override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }` を追加する (HotKeyRecorderView.swift:60 に前例あり)。**実機で first click が吸われるか確認し、吸われる場合のみ足す** |
| **アイドルコスト** | 設定 OFF: tracking area を貼らないので完全ゼロ。設定 ON: AppKit の tracking 配送のみ (ポーリングなし)。唯一のタイマーは「popover が開いている間」の close 猶予 500ms 単発 (D&D 中のみ再帰) で、常駐コストにはならない |

## 検証手順

1. 設定 OFF (デフォルト) で従来挙動に一切変化がないこと
2. 設定 ON:
   - アイコン上を素早く通過 → 開かない (intent delay)
   - 250ms 静止 → 開く。**このとき他アプリで文字入力中でもフォーカスが奪われない**
     (最重要。テキストエディタでカーソル点滅が維持されることを確認)
   - ボタン → popover へ移動 → 読んで popover の外へ → 500ms で閉じる
   - ホバーで開いた後、popover 内でアイコンをクリック → NSMenu が開き、
     メニュー操作中に勝手に閉じない
   - ホバーで開いた後、D&D で並び替え → ドラッグ中は閉じない、drop 後に外へ出たら閉じる
   - **クリック**で開いた場合はホバーを外しても閉じない (従来の close 経路のみ)
   - 右クリック → コンテキストメニューが出て、popover のホバー open が割り込まない
   - 環境設定で ON/OFF を切り替えて即時反映 (再起動不要)
3. popover 内のカーソル (pointingHand / I-beam が出ない) の回帰確認
   — ARCHITECTURE.md の難所に触れるため必ずやる

## リスク・注意点

- 一番のリスクは **close ロジックの edge case** (メニュー表示中 / ドラッグ中 / 権限バナーの
  ボタンを押す途中で 500ms 経過、等)。`dismissPopover` に集約されているので挙動は
  追いやすいが、検証項目を全部通すこと。
- `NSStatusBarButton` への tracking area 追加は公開 API の正規の使い方だが、button の
  内部実装 (highlight 等) との干渉が理論上ゼロではない。`.mouseEnteredAndExited` のみに
  絞っていれば実績上問題ない (先行アプリ多数)。
- ARCHITECTURE.md に「ホバー open」の節を追加し、makeKey を呼ばない理由と
  `.cursorUpdate` を入れてはいけない理由を必ず書き残すこと (将来の改修事故防止)。

## 見積もり

実装 2〜3 時間 + 検証 1 時間。ブランチ: `feature/hover-to-open-popover`
