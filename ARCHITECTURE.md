# Architecture

## 設計原則

1. **画面録画権限を一切使わない** — Bartender / Ice との根本的な差別化
2. **軽量** — メモリ常駐 < 30MB、アイドル CPU = 0%
3. **シンプル** — 機能を絞り、迷わせない
4. **イベント駆動** — ポーリングしない

## 全体構成

```
┌─────────────────┐
│ NSStatusItem    │  メニューバー上の「蔵」アイコン
└────────┬────────┘
         │ click
         ↓
┌─────────────────┐
│ NSPopover       │  吹き出し UI
└────────┬────────┘
         │ render
         ↓
┌─────────────────┐
│ MenuBarScanner  │  AXUIElement で対象アプリのメニューバー項目を列挙
└────────┬────────┘
         │ click on item
         ↓
┌──────────────────┐
│ MenuBarDispatcher│  AXPress で対象項目を発火
└──────────────────┘
```

## API 選定

| 目的 | 使用 API | 必要権限 |
|---|---|---|
| 自分のアイコン配置 | `NSStatusItem` | 不要 |
| ポップオーバー描画 | `NSPopover`, `NSPanel` | 不要 |
| 起動中アプリ列挙 | `NSWorkspace.runningApplications` | 不要 |
| 他アプリのメニューバー項目取得 | `AXUIElementCopyAttributeValue` (`kAXChildrenAttribute`) | アクセシビリティ |
| 項目の位置取得 | `AXUIElementCopyAttributeValue` (`kAXPositionAttribute`) | アクセシビリティ |
| 項目のクリック | `AXUIElementPerformAction` (`kAXPressAction`) | アクセシビリティ |
| ホットキー登録 | `RegisterEventHotKey` (Carbon) | 不要 |
| アプリアイコン取得 | `NSWorkspace.icon(forFile:)` | 不要 |

## ファイル構成

```
Sources/Kura/
├── KuraApp.swift                     エントリポイント（@main struct, @MainActor 隔離）
├── AppDelegate.swift                 NSStatusItem (本体 + セパレータ) / NSPopover の組み立て、折りたたみ、scan キャッシュ、ホットキー登録、環境設定変更購読
├── KuraViewController.swift          ポップオーバーの 4 列アイコングリッド UI（NSStackView + 自前 IconView、クリックで NSMenu 展開）
├── MenuBarLayoutScanner.swift        全アプリの NSStatusItem 座標から蔵対象を列挙（StatusBarApp / ScanLayoutResult）
├── MenuBarScanner.swift              AXMenuBarItem 配下のメニューを 3 階層走査、単項目チェーン collapse
├── MenuBarDispatcher.swift           AXPress で項目を発火
├── MenuBarItem.swift                 ScanResult / MenuBarItem 値型（children, isMenuItem を持つ階層構造）
├── AXHelpers.swift                   AX (Accessibility) API の共有ラッパ
├── HotKeyManager.swift               Carbon RegisterEventHotKey でグローバルホットキーを登録、update() で再登録
├── HotKeyRecorderView.swift          環境設定でホットキーを録音するカスタム NSView (NSEvent.keyDown を capture)
├── AppOrderStore.swift               popover 内の並び順を UserDefaults に永続化（bundleIdentifier 配列）
├── AppExclusionStore.swift           蔵対象から除外する bundleId 集合を UserDefaults に永続化
├── PreferencesStore.swift            環境設定の永続化 (symbol / foldOnLaunch / launchAtLogin / hotKey)。SMAppService 統合、`KuraHotKey` 値型を export
├── PreferencesWindowController.swift 独立 NSWindow ベースの環境設定 UI (一般 / 対象アプリ / ホットキー タブ)
└── AccessibilityPermission.swift     AX 権限の確認・要求・設定起動
```

## 折りたたみ方針（v0.4 で実装済み）

メニューバーアイコンの折りたたみは **NSStatusItem.length 膨張方式**（Hidden Bar / Vanilla / Dozer と同じ）で実装している。画面録画権限不要、アクセシビリティ権限すら不要で、NSStatusItem の `length` を巨大化することで、左隣のアイコンを画面外（ノッチ裏含む）に押し出して物理的に隠す。

### UI 構成 — 蔵本体 + セパレータの 2 NSStatusItem 方式

当初は「蔵 1 個方式」を目指したが、`NSStatusBarButton` の content（image/title）が**ボタンフレームの中央**に hard-coded で配置される仕様のため、`length` 膨張時に蔵自身が画面外に消える問題が発生。`imagePosition`、`alignment`、`attributedTitle.paragraphStyle`、巨大 NSImage、いずれも content を右端固定できず断念。

代わりに Hidden Bar と同じ **2 NSStatusItem 方式** を採用:

- **蔵本体** (`statusItem`): 通常 `variableLength`、常に右端側に表示。SF Symbol（展開中: 素のシンボル／折りたたみ中: `.fill` バリアント）で fold 状態を視覚化（`updateStatusIcon()` で差し替え。template image なのでメニューバー色に追従）。具体的なシンボルは `PreferencesStore.symbol` から読み出し（default `archivebox`、v0.7 環境設定 UI から `tray` / `shippingbox` / `square.stack` / `bubbles.and.sparkles`（カグラバチで蔵に物を出し入れする際の泡エフェクトモチーフ）に変更可能）
- **セパレータ** (`separatorItem`) と **2 本目のセパレータ** (`extenderItem`): どちらも通常 `length=6`（薄い縦線アイコン。length 0 では画像が描かれないため画像幅に合わせる）。折りたたみ時に 2 本とも膨張、左隣のアイコンを押し出す。2 本は左右どちらの順で隣接してもよい

2 本目を隣接中だけ透明 (`length=0`) にする案は不採用。展開直後の再レイアウト途中や ⌘+ドラッグ中の frame で隣接判定が揺れ、length の切り替えが周りのアイコンを動かして点滅した (2026-11-26 実機)。見た目を固定すれば隣接判定は「折りたたむ」の可否にしか使わず、frame 変化を監視する必要もない。

折りたたみ時は 2 本とも `length = floor(画面幅/2) − 16 − 40` に揃える。画面幅は separator の window が今いる画面のもの。

**1 本で画面幅ぶん伸ばさない理由**: macOS 27 は window 幅 (length + 16pt) が画面幅の半分に届いた status item をレイアウトから外し、その item は何も押し出さなくなる。macOS 27.2.1・3008pt 画面で window 1496pt は配置、1516pt は除外 (2026-11-26 実測、測ったのはこの 1 画面)。従来の `length=画面幅` は常に除外され、「折りたたむとセパレータだけ消えてアイコンは残る」症状になっていた。半分未満の 2 本なら合計でほぼ画面幅を押し出せ、押し出した先であふれたアイコンはシステムが隠す (1000pt × 2 本で左側の item が非表示になるのを同日に確認)。上限は古い OS でも害がないため OS 分岐はしない (macOS 26 以前は未検証)。

**2 本目を常駐させる理由**: 折りたたみ時だけ作る/再表示する方式は、item が separator の隣に来る保証がない (同日実測: `isVisible` で再表示した item は元の位置ではなく列の左端に戻り、`NSStatusItem Preferred Position` を書いてから作っても指定位置に出なかった)。

status item はアクティブな画面のメニューバーへ移るため、separator / extender の window の `didChangeScreenNotification` と `didChangeScreenParametersNotification` で折りたたみ長を付け直す。

```
展開:  [Alfred][｜][｜][蔵]        ← 縦線 2 本 (length=6)
折畳:                     [蔵]     ← 2 本とも 画面幅/2 弱、その左はあふれて非表示
```

3 つの NSStatusItem は `autosaveName`（`kura.main` / `kura.separator` / `kura.extender`）で位置を永続化。初回起動時はユーザーが ⌘+ドラッグで「セパレータ 2 本を隣同士にして蔵の左」に並べ替える必要がある。

`isVisible = true` を起動時に呼び、ユーザーが ⌘+ドラッグでメニューバーから外した場合の自動復元も入れる。

### ON/OFF 切替 UI — 右クリックメニュー

切替操作は**蔵の右クリックメニュー**で行う。

- 左クリック → ポップオーバー（蔵対象アプリのメニュー項目表示）
- 右クリック → メニュー（「折りたたむ／展開する」「環境設定…（⌘,）」「Kura を終了（⌘Q）」）

セパレータ 2 本のどちらかが蔵の右にある、または 2 本が隣接していない配置では「折りたたむ」をグレーアウト（`isEnabled = false`）し、ツールチップで「縦線 2 本を隣同士にして、蔵の左に ⌘+ドラッグしてから使ってください」と案内する。

折りたたみ状態は `separatorItem.length` で表現するため UserDefaults 永続化は不要。

### 対象アプリの選定 — 位置ベース

「蔵に入れる対象アプリ」のリストは持たず、**蔵より左にある NSStatusItem を持つアプリ = 蔵の対象** と定義する。

- ユーザーが ⌘+ドラッグで隠したいアイコンを蔵の左に置く
- Kura は `kAXPositionAttribute` で各 NSStatusItem のグローバルスクリーン座標 (CGPoint) を読み、蔵自身の座標と比較
- **蔵が乗っているスクリーンの `frame.contains(point)`（X/Y 両方）** かつ **蔵より左 (`p.x < kuraX`)** かつ **(0,0) でない（hidden item 除外）** のものを蔵対象として列挙
- 上下隣接ディスプレイは X 範囲が重なるため X だけで判定すると誤検出する。CGPoint 全体で frame contains 判定して別ディスプレイの正常な要素を確実に除外する
- **座標系の変換**: `kAXPositionAttribute` は主画面左上原点 (Y 下向き)、`NSScreen.frame` は AppKit 左下原点 (Y 上向き) なので、AppDelegate 側で AppKit→AX 変換した `kuraScreenFrameInAX` を渡す（`y = mainScreenHeight - frame.origin.y - frame.height`）。これを怠ると上下配置のマルチディスプレイで Y 範囲が反転して誤判定する
- 同じアプリが NSStatusItem を複数持ち、一部だけ蔵の左にあるケースに備え、`StatusBarApp.menuBarIndices` に「対象 NSStatusItem の AXExtrasMenuBar 内インデックス」を記録する。`MenuBarScanner.scan` はこの index で children をフィルタするので、折りたたみ中（対象アイコンが画面外で x≦0）でも正しい NSStatusItem だけを走査できる（位置依存しない識別）
- `StatusBarApp.menuBarItemCount` で AXExtrasMenuBar 子要素の総数を併用し、scan 時に children 数が一致しなければ layout drift として `.failed` を返す（折りたたみ中にアプリが NSStatusItem を追加/削除した場合の誤識別を防ぐ）
- ポップオーバーで各アプリの AXExtrasMenuBar 配下メニューを **3 階層 (AXMenu/AXMenuItem を再帰)** で表示
- **AXMenuItem を直接 AXPress** することで、対象アプリのアイコンを画面に戻さずアクション発火できる（折りたたみ中もアイコン非表示のまま操作可能）
- ただし一部のアプリ（例: Claude）は AX にメニュー情報を一切公開しない（AXMenuBarItem のみで children が空）。あるいは AXMenuItem まで取れても sub-menu が AX lazy loading で取れない。これらの場合 cache が「単一 leaf 項目」になるため `needsExpandToFire = true` を立てる
- `needsExpandToFire` の項目は UI に **「（折りたたみ非対応）」と表示** し、折りたたみ中はクリックを無効化する。展開時は通常通り AXPress で動作（メニュー UI がアイコン位置 = 画面内に開く）。「隠す」目的を保つため自動展開はしない — ユーザーが必要に応じて手動で「展開する」を選ぶフロー
- `MenuBarItem.statusItemElement` には親 AXMenuBarItem を保存しておき、`MenuBarDispatcher` が AXPress 時にこれを優先使用する。これにより展開時のクリックでアプリの本物 NSMenu が確実にアイコン位置に開く（個別 AXMenuItem への AXPress が失敗するアプリでも動作する）
- root レベルが単項目チェーン（例: アプリ直下に AXMenuBarItem 1 個だけ）の場合は短絡して、実質的なメニュー項目を AppNode 直下に昇格表示する
- **ノッチ裏アイコンへの操作**: M MacBook 系でノッチに隠れて視認できないアイコンも、`kAXPositionAttribute` は座標を返す（`(0,0)` でない、screen.frame 内、蔵より左の条件を満たす）ため、位置ベース設計の副産物として自動的に蔵対象に含まれる。視認できなくても popover からメニュー操作可能 — 「ノッチ裏アイコン操作」専用機能を別途実装する必要はない

これにより「擬似的に非表示」と「蔵に入っている」が**構造的に一致**する。RegistrationStore（明示的な登録設定）は v0.4 で廃止。

#### 除外リストによる policy 適用（v0.7 で追加）

位置ベース選定の上に、**ユーザーが明示的に除外したアプリ** (`AppExclusionStore`) を popover から外す層を重ねる。蔵より左に置いていても Kura の管理対象から外したいアプリ（時計の隣に置きたい音楽プレイヤー等）に対応する。

- `MenuBarLayoutScanner` は事実だけを返す（蔵より左の NSStatusItem 保有アプリ）— scanner に policy を持たせない
- `AppDelegate.applyScanResult` で `lastScanResult` には**除外前**の生 scan 結果を保存する（除外解除 UX のため除外済みアプリも保持しておく）
- VC への `setTargets` 直前に `visibleApps` computed property 経由で `AppExclusionStore.filtered(_:)` を適用
- 除外切り替えは UI 上でチェック操作 → `AppExclusionStore.setExcluded` → `.kuraPreferencesDidChange` post → `AppDelegate.handlePreferencesDidChange` が popover を再 setTargets（scan 再走は不要）
- 除外されたアプリは Kura の管理対象から外れ、popover には出さない。ただし蔵より左に置いている限り折りたたみ時は他と同じく画面外に押し出されるため、「常にメニューバーに残す」を保証したい場合はユーザーが ⌘+ドラッグで蔵より右に置く必要がある

### スキャンタイミング

scan は **AppDelegate が単一データソースとして管理**（`lastScanResult`）:

- **起動時**: 0.5 / 2 / 5 / 10 秒後に warmup scan を kick（権限プロンプト中の遅延に対応、成功時は以降スキップ）
- **ポップオーバーを開く度**: 展開中なら裏で再 scan、結果は `lastScanResult` に反映
- **右クリックメニュー表示時**: scan を kick（メニュー操作の数百 ms の間に裏で完了させ、「折りたたむ」実行時に最新の cache がある状態を狙う）
- **scan 完了時**: ポップオーバーが閉じていても VC に反映し、`KuraViewController.setTargets` 内で全 AppNode のメニュー詳細 scan も事前 kick（折りたたみ中はアプリの AX children が取れない場合があるため、折りたたみ前の cache 化が重要）
- **`setTargets` の cache 戦略**: 展開中は呼ばれる度に cache をリセットして再 scan（最新化）。折りたたみ中は cache を保持し、再 scan しない（folded で AX children が取れないアプリの cache を破壊しないため）
- **折りたたみ時**: 進行中の scan task をすべて `await` で完了を待ってから `commitFold` で folded。
  - AppDelegate.scanTask（位置情報スキャン）
  - 各 AppNode の scanTask（メニュー詳細スキャン）
  - Claude のような「メニューが画面外だと AX children を返さない」アプリの cache を折りたたみ前に確定させる必要があるため両方を待つ
  - `isCommittingFold` フラグで折りたたみコミット待ち中は **新規 scan kick を抑止** し、待っている scan task が差し替わる競合を防ぐ。同じく toggleFold 自体も二重起動を防止
  - scan 完了後に「**最新の layout scan が `.items` かつ failedBundleIds が空**」「**全 AppNode の詳細 scan が `.items`**」の両方を確認。過去の成功フラグではなく直近の結果で判定するため、後から権限取り消しや一時失敗が起きた場合も folded をキャンセルし、alert でユーザーに通知。部分失敗 (failedBundleIds に bundle が積まれている) でも folded をブロック（初回 scan で失敗した bundle は cache 未確立のまま隠れて操作不能になるため）
- **世代管理**: `scanGeneration` で古い scan の完了が新しい結果を上書きしないよう守る
- **権限/キャンセル/部分成功の区別**: `ScanLayoutResult` は `.unauthorized` / `.cancelled` / `.items(apps, failedBundleIds)` を返す。`failedBundleIds` には AX 一時失敗 (`cannotComplete` 等) を起こした bundle が積まれ、AppDelegate 側で「失敗 bundle は前回キャッシュから保持、それ以外は新結果で置換」とマージする（同 bundleId が apps 側にも入っているケースでは重複を避けるため成功側を優先）。一時失敗が残る間は `didCompleteAuthorizedScan` を立てず warmup を継続する。これにより無関係なアプリの 1 件の不調で全体停止しないし、ユーザーが対象を蔵の右に移動した正常な反映も妨げない
- **scan 成功フラグ**: `didCompleteAuthorizedScan` を別に持ち、warmup の重複 kick をスキップ（「lastScanResult が空」では正常な空と未認可を区別できないため）
- **キャンセル協調**: `scanLeftOfKura` は loop 内で `Task.isCancelled` を確認し、cancel signal を受けたら早期 `.cancelled` を返す

AX 呼び出しは `messagingTimeout = 0.5` 秒で同期だが、`Task.detached` で実行するためメインスレッドはブロックされない。

**scan の並列化は不要**: fold 発火前に scan cache がヒットする pre-scan 経路 (popover 開閉 / 右クリックメニュー / warmup / AX 権限イベント駆動) で await 待ち時間 ≒ 0ms のため、`MenuBarLayoutScanner.scanLeftOfKura` の並列化 (audit-2026-07/06) は不採用。実測値・再判定条件は [audit-2026-07/06-parallel-layout-scan.md](audit-2026-07/06-parallel-layout-scan.md) 末尾を参照。

## グローバルホットキー（v0.5 で実装、v0.7 でカスタマイズ可能化）

折りたたみ／展開のトグルを既定 **⌃⌥⌘K** （Ctrl+Option+Cmd+K）で発火できる。
v0.7 環境設定の「ホットキー」タブから任意のキー組み合わせに変更可能（modifier 1 つ以上必須）。

### 実装手段の選定

| 手段 | 必要権限 | 採用 |
|---|---|---|
| Carbon `RegisterEventHotKey` | 不要 | ◯ |
| `NSEvent.addGlobalMonitorForEvents` | アクセシビリティ | × |
| `CGEventTap` | アクセシビリティ + 入力監視 | × |

Carbon `RegisterEventHotKey` は deprecated ではなく、macOS 14 でも安定動作する。権限プロンプトが増えないのが大きな利点。

### `HotKeyManager` の役割

- `init(keyCode:modifiers:handler:)` でホットキーを登録。アプリ寿命と同じライフタイムなので、`update` 経由の差し替えを除き `UnregisterEventHotKey` は呼ばず、プロセス終了時に OS が自動解除する（Swift 6 では `@MainActor` class の nonisolated deinit から non-Sendable な `EventHotKeyRef` を触れないため、deinit 自体を持たない）
- **`update(keyCode:modifiers:)`** で再登録経路を提供（v0.7 で追加）。登録中の `hotKeyRef` を instance プロパティに保持し、`update` 時に旧 ref を `UnregisterEventHotKey` してから新 ref を登録する。**差分判定 (`currentKeyCode` / `currentModifiers` との比較) は HotKeyManager 内部で行うため、同値での再呼び出しは no-op**。これにより呼び出し側 (`AppDelegate.handlePreferencesDidChange`) は無関係な設定変更通知でも安全に `update` を叩けて、再登録ロジックの状態が AppDelegate と HotKeyManager で二重管理になる事態を避けられる。旧 ref の解除が失敗しても新規登録は試みる（Carbon は非排他登録なので残った旧キーの実害は限定的）。handler は init 時のものを継続使用する（Kura は toggleFold だけが対象）
- 単一ホットキー前提（Kura は折りたたみトグルのみ使用）。複数ホットキーが必要になった時点で registry / ID 払い出しを足すのは trivial なので、現状は最小構成にしている
- Carbon C callback は MainActor 隔離外で発火するため、`nonisolated static func dispatchHotKeyEvent(_:)` で受け、`DispatchQueue.main.async` + `MainActor.assumeIsolated` で MainActor に戻してから登録済みクロージャを呼ぶ
- 保存する handler 型は `@MainActor () -> Void` を明示し、MainActor 隔離下でしか呼べないことを型レベルで強制
- `EventHotKeyID` の `signature='KURA'` + `id=1` で「Kura が登録したホットキー」だけを照合する。Carbon `RegisterEventHotKey` は非排他登録（同じキーを複数アプリが登録でき、各アプリに通知される）なので、誤発火防止のための識別子チェックは callback 側に必要

### ホットキーから `toggleFold(_:)` を呼ぶ設計

ホットキーハンドラは AppDelegate の既存 `toggleFold(_:)` をそのまま呼ぶ。scan 待ち・セパレータ位置チェック・alert 表示などの折りたたみコミット手順は右クリックメニュー経由と完全に同じ。

セパレータが蔵の左にない場合は `toggleFold` が早期 `return` でサイレント無視する（右クリックメニューでは disabled + tooltip だが、ホットキーでは現状フィードバックなし）。実用上は初回セットアップ時のみのケースなので許容。

### ホットキー再登録の差分判定（v0.7）

`AppDelegate.handlePreferencesDidChange` は symbol / foldOnLaunch / appExclusion / hotKey すべての変更で同じ `.kuraPreferencesDidChange` を受け取るが、AppDelegate 側では差分判定を持たず単に `hotKeyManager?.update(...)` を呼ぶだけ。差分判定は `HotKeyManager.update` 内部の `currentKeyCode`/`currentModifiers` 比較で行う（同値時は早期 return で `UnregisterEventHotKey` / `RegisterEventHotKey` を叩かない）。「再登録の状態管理」を HotKeyManager に閉じ込めて、AppDelegate が hotKey の前回値を覚えておく必要をなくす設計。

### Notification.Name の責務分離（v1.0）

`.kuraPreferencesDidChange` のような汎用「値が変わった」通知に retry 意図など副作用を相乗りさせない。Carbon 側でホットキー登録が一時失敗した場合の retry は、専用 `.kuraHotKeyRegistrationRetryRequested` を post する。汎用通知に相乗りさせると無関係な設定変更でも retry パスが走り、状態機械が読みにくくなる ([PR #41](https://github.com/ymnao/Kura/pull/41))。

## 並び替え永続化（v0.6 で実装）

popover 内に表示される蔵対象アプリの **並び順を D&D で並び替え、UserDefaults に永続化** する。menubar 上の物理位置はそのまま（他アプリの NSStatusItem は移動できないため）、popover 上の表示順だけをユーザー指定順に固定する。

### 永続化形式

`UserDefaults` キー `"kura.appOrder"` に **`[bundleIdentifier]`** (String 配列) を保存。`AppOrderStore.load()` / `.save(_:)` の薄いラッパだけ持ち、シングルトン化やキャッシュは無し。

保存時は **既存の保存順と merge** する: `AppDelegate.onReorder` ハンドラが「現在 popover に見えている bundleId（= 並び替えた新順序）」+「既存保存順のうち今見えていない bundleId（= 終了中 / 一時的に蔵対象外）」を連結して `save`。不在アプリの絶対位置は保持されない（並び替えの度に末尾へ押し下げられる）が、bundleId は記憶されるため、再蔵入り時に「未知」扱いではなくユーザー指定順の末尾に並ぶ。例: 保存順 `[A, B, C]` で表示中 `[A, C]` を `[C, A]` に並び替えると、保存順は `[C, A, B]` になる（B は末尾に押し下げ）。

`AppOrderStore.applied(to:)` の `indexMap` 構築は手動編集や将来の保存経路追加で重複 bundleId が入っても trap せず先勝ちで採用する。

### D&D の実装

popover 内の D&D は **自前 `IconView` が `NSDraggingSource` を実装** し、コンテナ側の `IconGridView` が `NSDraggingDestination` を実装する素直な AppKit 構成:

- `IconView.mouseDown` で位置記録、`mouseDragged` で 4px 超えたら `beginDraggingSession` を自前で叩く
- `NSPasteboardItem` に bundleId を string で乗せる（ローカルペーストボード型 `"kura.appRow"`）
- `IconGridView.draggingEntered` / `draggingUpdated` で `.move` を返す（pasteboard 型で自分由来のドラッグだけ受ける）
- `performDragOperation` で drop 座標から `computeInsertIndex` で挿入 index を求め、`icons` 配列再構築 → `setIcons` で view 再配置 → `reorderDelegate` で `KuraViewController` 経由 `onReorder` 発火
- 「自分より後ろに移動」する場合に remove 後の挿入位置が 1 つ手前にズレる補正を入れる

> v0.6 序盤は `NSOutlineView` ベース（`ReorderableOutlineView` で operation mask を `.move` に override、AppNode への drop を root gap に `setDropItem` で再解釈）→ 中盤は `NSCollectionView` ベースで実装したが、`NSCollectionView` の内部 event handling が selection の mouseDown 即発火やドラッグ後の popover transient 動作を壊すなど制御性が悪く、最終的に **`NSStackView` + 自前 `IconView`** に置き換えた（reuse 不要規模なら overkill）。保存形式・`onReorder` ハンドラ・並走 scan との競合回避はそのまま流用している。

### 復元と適用

`AppOrderStore.applied(to:)` が scan 結果のソート時に保存順を適用:

- 保存順に登場する bundleId は順序通り前方
- 未登録の bundleId は末尾に `leftmostX` 順（新規アプリは物理位置で末尾追加）
- 保存順が空（初回起動や永続化前）の場合は従来通り `leftmostX` 順

`applyScanResult` 内の `(apps + preservedFromCache).sorted { $0.leftmostX < $1.leftmostX }` を `AppOrderStore.applied(to:)` に置換。保存形式と「未知 bundleId は末尾」の適用ロジックを 1 ファイル（`AppOrderStore`）に集約することで、形式変更時の同期コストを排除する。

### 並走 scan との競合回避

D&D 完了 → 並走 scan 完了の順で起きる場合の対策:

1. ユーザーが D&D → `acceptDrop` で `appNodes` 配列再構築 → `onReorder?(新bundleIds)` を **同期で呼び出し**
2. `AppDelegate.onReorder` ハンドラが MainActor 上で「既存保存順との merge → `AppOrderStore.save` → `self.lastScanResult = AppOrderStore.applied(to: self.lastScanResult)`」を一気に実行
3. 並走 scan が完了 → `applyScanResult` で `AppOrderStore.applied(to:)` が内部で `load()` を読む → 新順序を適用 → `setTargets` で VC が新順序で reload

MainActor 上で原子的に save と cache 更新が走るため、次回 `setTargets` が古い順序を見せることはない。

## popover UI 刷新（v0.6 で実装）

### 4 列アイコングリッド — NSStackView + 自前 IconView

v0.5 までの popover はアプリ名 + メニュー項目をネストした `NSOutlineView` で全部一覧表示していたが、縦に長く伸びるわりに「メニュー項目はクリック時にだけ見たい」という用途とミスマッチだった。v0.6 で **4 列アイコングリッド**に刷新。実装は **`NSStackView` 縦×横ネスト + 自前 `IconView`**（`NSCollectionView` は数十アイコン規模には overkill で、内部 event handling が selection や D&D で popover/NSMenu と干渉する）。

- セル 44×44（アイコン 32×32 中央）、列間 / 行間 8px
- アプリ名は tooltip でのみ表示し、アイコン自体を主役に
- popover 幅は `KuraViewController.preferredPopoverWidth`（約 220px）で固定。アプリ数が増えても幅は変わらず、行数だけが増える

### IconView の責務

`IconView : NSView, NSDraggingSource` が以下を一手に担う:

- **カーソル切替**: `resetCursorRects` で `addCursorRect(bounds, cursor: .pointingHand)`。`NSCursor.push/pop` はスタックが乱れて他の cursor（テキストの I-beam 等）と混ざるため避け、AppKit 標準の cursor rect 機構に乗せる
- **ホバーハイライト**: `NSTrackingArea` + `mouseEntered/Exited` で背景色を accent 20% に
- **クリック判定**: `mouseDown` で位置記録（`super.mouseDown` は呼ばない）→ `mouseUp` で位置差 ≤ 4px なら delegate に通知
- **D&D 開始**: `mouseDragged` で位置差 > 4px なら `beginDraggingSession` を自前で叩く。`NSDraggingSource` の `sourceOperationMaskFor` で `.move` を返す
- **`hitTest` で子 view を素通り**: NSImageView や backgroundView の subview があっても `IconView` 自身が確実に mouseDown を受ける

`IconGridView : NSView, NSDraggingDestination` は drop を受けて座標 → 挿入 index を計算（`isFlipped = true` で左上原点に揃え、`rowIndex * columns + colIndex (+ X が右半分なら +1)`）し、`icons` 配列再構築 → `setIcons` で view 再配置。

### クリック → NSMenu

`IconViewDelegate.iconViewClicked` で対応する `AppNode.result`（`MenuBarItem` ツリー）を **再帰的に `NSMenu` へ変換**し、セルの直下に `popUp(positioning:at:in:)` する。子持ち項目は `NSMenuItem.submenu` で macOS ネイティブのカスケード表示になる。

- 葉の `action = #selector(menuItemActivated(_:))`、`representedObject` に `MenuBarItem`
- `needsExpandToFire` の項目は「（折りたたみ非対応）」を後置し、折りたたみ中は `isEnabled = false`（展開中は AXPress で動作）
- `!isExecutable` は `isEnabled = false`
- 折りたたみ中の `!isMenuItem`（AXMenuBarItem）も `isEnabled = false`（AXPress するとアイコンが画面に戻ってしまうため）
- 空 / 失敗 / 起動なしは 1 行の disabled item で表示

メニュー詳細の cache 戦略（折りたたみ前の事前 scan、世代管理、setTargets 内の cache 保持）は v0.5 までと同じ。表示形態と発火経路だけが変わる。

### popover の close 制御 — `.applicationDefined` + 手動

`NSPopover.behavior = .applicationDefined` にして自動 close を切り、以下を `AppDelegate` (NSPopoverDelegate) で制御:

- **蔵アイコン再クリック**: 既存の `togglePopover` で `performClose`
- **popover 外でのマウス押下**: `popoverDidShow` で `NSEvent.addGlobalMonitorForEvents([.leftMouseDown, .rightMouseDown, .otherMouseDown])` を仕掛け、発火時に `performClose`。`popoverDidClose` で `removeMonitor`
- **他アプリへフォーカス**: `NSWorkspace.didActivateApplicationNotification` で自分以外の activate を検知して `performClose`（Cmd+Tab など mouse 経由でない切替を拾う）
- **メニュー項目発火**: 既存の `onItemActivated` で `performClose`

`.transient` を避けた理由は、**NSDraggingSession 後に transient の自動 close が壊れる**症状があったため（他アプリへフォーカスを移しても popover が消えない）。手動制御に切り替えることでドラッグ後も確実に close する。

### カーソル制御の難所と結着

popover 内のカーソル制御は、AppKit の cursor 機構が並走する複数経路を持つため厄介で、試行錯誤の末に下記の構成に着地した。

**結着構成 (IconView 上でのみ `pointingHand`、外で arrow、drag 中 `closedHand`)**:

- IconView は `resetCursorRects` で `addCursorRect(bounds, cursor: .pointingHand)` を登録（AppKit 標準ルート）
- IconView は `hitTest(_:)` を override し `frame.contains(point) ? self : nil` を返す（**理由は後述**）
- IconView の subview は `backgroundView` (NSView) 1 個のみ。アイコンは `NSImageView` ではなく **`CALayer.contents = app.icon`** で直接描画（**理由は後述**）
- ラベル (`title`, `bannerLabel`, `emptyLabel`) は `CursorlessLabel` で実装（**理由は後述**）
- drag 中の `closedHand` は `draggingSession(_:willBeginAt:)` で `NSCursor.closedHand.push()`、`endedAt:` で `pop()`（cursor rect では drag セッション中の cursor を上書きできないため stack に積む）
- `popoverDidShow` で `disableCursorRects()` は **呼ばない**（cursor rect 機構を切ると IconView の `addCursorRect` も効かなくなる）

**なぜ `hitTest` を override するか**:

AppKit の cursor rect 評価は「カーソル位置の hit-test 結果 view」の cursor rect を採用する。`hitTest` を override せず AppKit のデフォルトに任せると、subview chain を辿って `backgroundView` を hit-test 結果として返してしまう。`backgroundView` は cursor rect を持たないため、AppKit が別経路（テキスト系の自動 I-beam 等）を採用してカーソルが I-beam になる症状が出る。

`hitTest` override の point は `frame.contains(point)` で判定する。`NSView.hitTest(_:)` の point は **superview 座標系** (Apple Doc 明記)。`bounds.contains(point)` にすると 2 列目以降の IconView が hit しなくなり、D&D / クリックが乱れる。

**なぜ `NSImageView` を `CALayer.contents` に置き換えたか**:

`NSImageView` は cell-based view (`NSImageCell`) で、cell が **内部で cursor rect を登録する**経路を持つ。IconView が `addCursorRect(.pointingHand)` を登録しても、より深い subview (NSImageView) の cursor rect が AppKit の cursor 評価で優先採用され、I-beam 等が表示される根本原因になっていた。`CALayer` は `NSResponder` ではないので cursor rect の概念がなく、AppKit の cursor 評価に影響を与えない。

**なぜ `CursorlessLabel` が必要か**:

`NSTextField` は I-beam を **4 経路** で自動登録する:

1. `NSView.resetCursorRects()` (legacy cursor rect)
2. `NSCell.resetCursorRect(_:inView:)` (cell の legacy cursor rect、本丸)
3. `NSTrackingArea` 経由の `cursorUpdate` (modern)
4. `cursorUpdate(with:)` event 直接

`labelWithString:` で `isSelectable = false` / `isEditable = false` のラベルとして作っても、上記 4 経路が独立に動いて I-beam を登録する。`CursorlessLabel` + `CursorlessLabelCell` で 4 経路を全部空 override + tracking area 全削除する。

レイアウト挙動を壊さないため、`NSTextField(labelWithString:)` で正規ラベルを作ったあと `object_setClass` で view と cell を `CursorlessLabel` / `CursorlessLabelCell` に動的に差し替える方式を採る（どちらも stored property を追加していないので memory safe）。

**過去の失敗パターン (避ける)**:

- `mouseMoved.set()` を毎 frame ループ → AppKit の cursor 評価ループと競合してちらつく
- `Timer` で 20Hz `set()` → 同上
- `NSCursor.push() / pop()` ベース → drag 中以外でスタック乱れの原因
- `disableCursorRects()` で legacy 機構を全停止 → IconView の `addCursorRect` も死ぬ
- `cursorUpdate(with:).set()` で補強 → cursor rect と二重発火でちらつき
- `PopoverRootView` の `cursorUpdate` で popover 外領域を arrow に → IconView と overlap して衝突
- `hitTest` を削除して AppKit デフォルトに任せる → subview (backgroundView) が hit-test 結果になり、cursor rect 評価で I-beam が出る

これらは全て試した結果 NG。`addCursorRect` + `hitTest(frame.contains)` + `CALayer 描画` + `CursorlessLabel` の組み合わせが**唯一**安定する構成。

### 代替案（A 案＝採用）と比較してボツになった選択肢

| 案 | ボツ理由 |
|---|---|
| B. アコーディオン（縦リストで 1 アプリだけ展開） | popover の縦長さが減らない、現状からの変化が薄い |
| C. 二段マスター・ディテール（左にアイコン列、右にメニュー） | popover 幅が広くなり、軽量志向と逆 |
| D. 横並び + NSMenu 吹き出し | アプリ数が増えると横方向に伸び、メニューバー長を圧迫する |

A 案（4 列グリッド）は「アプリ数が増えても popover 幅が固定」「最も軽量な見た目」「macOS ネイティブの NSMenu に動線が短く繋がる」を同時に満たす。

### ホバーで popover を開く（オプトイン）

環境設定「一般」タブの `openOnHover` を ON にすると、蔵アイコンにポインタを乗せるだけで popover が開く。デフォルトは OFF (クリックで開く従来動作)。設計方針の全量は [`audit-2026-07/10-hover-popover-feasibility.md`](audit-2026-07/10-hover-popover-feasibility.md) を参照。

**実装手段**: `NSStatusItem.button` に `NSTrackingArea` を貼るだけ (公開 API のみ、権限不要)。`.activeAlways` で accessory app が非アクティブでも hover イベントが届く。設定 OFF なら tracking area 自体を貼らないので、ホバー経路のコストは完全にゼロ。

`NSEvent.addGlobalMonitorForEvents(.mouseMoved)` はポインタ移動のたびに callback が発火する「常時イベント洪水」経路なので不採用。「アイドル CPU 0%」の設計原則と両立させるため tracking area 一択。

**UX ルール**:

- **意図遅延 (250ms)**: メニューバー右上を触りに行く途中で蔵の上を通過するケースを弾く。250ms 静止して初めて open。`mouseExited` が来たら pending open は cancel。
- **close 猶予 (500ms)**: ボタン → popover に移動して読み、popover を離れて 500ms 経過で自動 close。判定は `NSEvent.mouseLocation` を popover/button の window frame に照合。
- **D&D 中は閉じない**: `KuraViewController.isPopoverDragActive` (IconView の `draggingSession(_:willBeginAt:)` / `endedAt:` で更新) で Kura 内 D&D を検出し、500ms ごとに再評価する。ドラッグでポインタが popover 外に出るケースを救う。`NSEvent.pressedMouseButtons` はグローバル bitmask で他アプリの drag も拾ってしまうため使わない。フラグの set/reset は IconView が保持する `dragStateOwner` (VC への weak 参照、setTargets での生成時に設定) 経由で行う — `window?.contentViewController` の動的 lookup だと、ドラッグ中に scan 完了で grid が再構築された場合に hierarchy から外れた旧 view の `endedAt:` で window が nil になり、reset が空振りして true が取り残される (audit-2026-07b/03)。
- **メニュー追跡中も閉じない**: popover 内アイコンクリックで開いた NSMenu が popover 枠外へ伸びると root の `mouseExited` が発火するが、`KuraViewController.isMenuTrackingActive` (`presentMenu` が `popUp` の同期ブロックを挟んで set/reset) を見て close を見送り、500ms ごとに再評価する。GCD main queue の work は NSMenu 追跡中も common modes で発火するため、この guard がないと長いメニューの操作中に popover ごと閉じてしまう (audit-2026-07b/01)。
- **fold コミット待機とは hover 側を止めて交差させない**: コミット待機中 (`isCommittingFold`) は hover open を発火時判定で抑止する。コミット判定は popover open 時の `setTargets` が確定済み cache をリセットすることを前提に組まれており (layout scan → setTargets → detail scan kick → `waitForAllScansAndCheckSuccess` の順)、受動トリガーの hover open だけが判定材料を待機中に壊す経路になるため。クリック open は明示操作として許容し、`waitForAllScansAndCheckSuccess` 側が pending scan の再スナップショットで並走 `setTargets` を吸収する (audit-2026-07b/02)。
- **クリック起点は自動 close しない / hover 中のクリックは固定 (pin) に昇格**: `popoverOpenedByHover` フラグで開き方を記憶する。hover で開いた popover のアイコン再クリックは close ではなく「クリックで開いた扱い」への昇格 (フラグを false に + `makeKey()`) で、もう一度クリックすれば従来の toggle で閉じる。「ちょっと見る」= hover、「操作したい」= クリックで固定、の 2 モードが自然に共存する。クリックで開いた popover は従来通り明示 close 経路 (外クリック / 他アプリ activate / 再クリック) のみで閉じる。

**フォーカスを奪わない**: hover 経路の `popover.show` 後は `window?.makeKey()` を**呼ばない**。他アプリで文字入力中にメニューバーへポインタが掠っただけでキーフォーカスが飛ぶのは致命的な UX 破壊。非 key window への最初のクリックが「window を key にするだけ」で吸われて 2 クリック必要になる問題は、`IconView.acceptsFirstMouse` を true にして 1 クリック目からメニューが開くようにする (HotKeyRecorderView と同じ対処)。

**popover から離れた検知は root view の tracking area**: `KuraViewController.loadView` の root container を `PopoverRootView` (`NSView` subclass) に差し替え、`.mouseEnteredAndExited` の tracking area を root の visibleRect 全体に貼って `onMouseExited` closure を外へ転送する。この closure が AppDelegate 側で `scheduleHoverCloseIfNeeded` を再呼び出しし、close 判定を再走させる。

⚠ `PopoverRootView` の tracking area options に `.cursorUpdate` を**絶対に入れない**こと。上記「カーソル制御の難所と結着」で成立している cursor rect / CursorlessLabel / hitTest の均衡を破壊し、popover 内で I-beam が出る症状が再発する。`.mouseEnteredAndExited` のみなら cursor 評価に影響しない。

⚠ tracking area の owner を **非 NSResponder** (例: `AppDelegate`) にする場合、`func mouseEntered(with:)` には `@objc(mouseEntered:)` を明示的に付ける。Swift の `@objc` は暗黙変換で `mouseEnteredWith:` selector を生成することがあり、AppKit が呼ぶ `mouseEntered:` と食い違って silent 不動作になる (ビルドは通るので実機確認まで気付けない、[PR #43](https://github.com/ymnao/Kura/pull/43))。

## 環境設定 UI（v0.7 で実装）

蔵アイコンのシンボル選択、起動時 fold 状態、Mac 起動時自動起動、対象アプリ除外リスト、ホットキーカスタマイズの 5 設定をユーザーが UI から変更できる。

### 構成

- `PreferencesStore.swift`: 値ストア。`UserDefaults` と `SMAppService` を 1 箇所に集約。値変更時に `.kuraPreferencesDidChange` を post し、`AppDelegate` が購読してアイコン再描画／ホットキー再登録する。ホットキー設定は `KuraHotKey` (`keyCode` / `modifiers` / `display`) 値型でまとめて保持
- `AppExclusionStore.swift`: 除外 bundleId 集合の永続化を担う薄いラッパ。`AppOrderStore` と同じく static methods 集約。`setExcluded(_:excluded:)` で `.kuraPreferencesDidChange` を post して popover を即時更新
- `PreferencesWindowController.swift`: 独立 NSWindow ベースの UI（`NSTabView` レイアウト、`isReleasedWhenClosed = false` でインスタンス保持）。AppDelegate が 1 個だけ生成して以降は再 show のみ
  - 「一般」タブ: symbol / 起動時 fold / 自動起動の 3 設定（NSStackView レイアウト）
  - 「対象アプリ」タブ: 蔵対象アプリ一覧 (NSTableView)。1 行 = チェックボックス + アイコン + アプリ名。チェックの ON/OFF が「蔵に入れる/入れない」と直感的に一致
  - 「ホットキー」タブ: 折りたたみ／展開トグルのキー組み合わせ録音 UI (`HotKeyRecorderView`) + 「デフォルトに戻す (⌃⌥⌘K)」ボタン
- `HotKeyRecorderView.swift`: System Settings 流のキー録音 UI。`NSView` サブクラスで、マウスクリック経由で focus を取った場合のみ recording モードに突入し、次の `keyDown` を capture して `KuraHotKey` を組み立てる (Tab navigation 経由は focus ring のみで recording に突入しない)。`NSEvent.ModifierFlags` → Carbon `cmdKey | optionKey | controlKey | shiftKey` への変換と、`kVK_*` ベースの特殊キー名 (↩ / ⇥ / Space / 矢印 / F1-F19 等) の表示文字列組み立てを担う
- 入り口: 蔵の右クリックメニュー「環境設定…」。`AppDelegate.showPreferences(_:)` で `setScanResult(lastScanResult)` を呼んで「対象アプリ」タブの行データを注入してから `showWindow(nil)` + `NSApp.activate(ignoringOtherApps: true)`

### 設定項目と挙動

| 設定 | 永続化 | 反映タイミング |
|---|---|---|
| `symbol` (蔵アイコン) | `UserDefaults "kura.symbol.name"` | 設定変更通知 → `rebuildIconCache()` → `updateStatusIcon()` |
| `foldOnLaunch` | `UserDefaults "kura.foldOnLaunch"` | `applicationDidFinishLaunching` で `pendingFoldOnLaunch` に積み、初回 warmup scan 成功時に消化 |
| `launchAtLogin` | `SMAppService.mainApp` 登録状態（UserDefaults には保存しない） | `SMAppService.mainApp.register / unregister` を直接呼ぶ |
| `appExclusion` (除外 bundleId 集合) | `UserDefaults "kura.appExclusion"` (`[String]` を sorted で保存) | 設定変更通知 → `handlePreferencesDidChange` → popover が開いていれば `visibleApps` で再フィルタ |
| `hotKey` (折りたたみトグル) | `UserDefaults "kura.hotKey.keyCode" / ".modifiers" / ".display"` (Int + Int + String) | 設定変更通知 → `handlePreferencesDidChange` → `HotKeyManager.update(keyCode:modifiers:)` (差分判定は HotKeyManager 内部) |

### 設計判断

- **NSWindow を独立で持つ理由**: popover にタブを追加する案も候補にあったが、popover 内の cursor 制御（`pointingHand` / `closedHand` / `CursorlessLabel`）との整合コストと、設定が増えたときの拡張性を考えて独立 NSWindow を採用。macOS 標準の System Settings 流の UX
- **Apply ボタンなし、即時保存**: 値変更時にその場で `PreferencesStore` に書き込み、`.kuraPreferencesDidChange` で各所が追従する。AppDelegate 側で定期再読み込みする必要がない
- **`launchAtLogin` を UserDefaults に保存しない**: 真の source of truth は `SMAppService` 側の登録状態。両方に保存すると「ユーザーがシステム設定で外した／別のアカウントで register した」ケースで不整合になるため、`PreferencesStore.launchAtLogin` の getter は毎回 `SMAppService.mainApp.status == .enabled` を見る。`register/unregister` が throw した場合は store の真値で UI を再同期（チェックが元に戻る）
- **起動時 fold (`foldOnLaunch`) の消化タイミング**: `applicationDidFinishLaunching` で `pendingFoldOnLaunch` に snapshot し（起動から warmup 成功までの間に環境設定で値を変えられても起動時の意図を尊重）、`applyScanResult` で **初回** `didCompleteAuthorizedScan = true` を立てるタイミングで `consumeFoldOnLaunchIfNeeded()` を呼ぶ。内部の `performToggleFold(silent: true)` 経由で detail scan 待ちや「セパレータが蔵の左にあるか」チェックなど折りたたみの安全機構を流用しつつ、失敗時の alert を抑止する（起動直後に modal を出さない）。セパレータが蔵の左にない場合も黙って諦め（次回起動でリトライ）
- **SF Symbol cache invalidation**: v0.6 では `static let` で起動時 1 度だけ build していたが、symbol 変更で再 build が必要なため AppDelegate の instance var (`expandedIcon` / `foldedIcon`) に変更。`rebuildIconCache()` を `applicationDidFinishLaunching` と `handlePreferencesDidChange` で呼ぶ。fold/expand 時 (高頻度) は cache を read するだけで build しなおさない
- **除外リストは scanner ではなく AppDelegate で適用**: `MenuBarLayoutScanner` には「事実 (位置で見つかったアプリ)」だけを返す責務を残し、policy (除外) は `AppDelegate.visibleApps` で適用する。scan 重コスト (AX 走査) と policy 変更 (UI 操作) は頻度も性質も違うため層を分ける。除外切り替えで scan は走らない
- **`lastScanResult` は除外前を保持**: 「対象アプリ」タブで除外解除 UI を出すために、除外済みアプリも `lastScanResult` に残す。VC への `setTargets` 直前の `visibleApps` で初めて filter が適用される
- **「対象アプリ」タブの行データは window snapshot**: 環境設定ウィンドウを開く度に AppDelegate から `setScanResult(lastScanResult)` で注入し、ウィンドウ表示中の scan 更新はリアルタイム反映しない。リアルタイム更新は table 行追加/削除アニメーションが絡んで複雑なため、開き直しで最新化する MVP 設計。除外済みだが scan に出ていない bundleId (起動していない or 蔵より右に移動した) は `buildDisplayedApps` で末尾に補完するため、起動していなくても除外解除できる
- **ホットキー録音は自前実装、外部依存を入れない**: 候補にあった MASShortcut は本機能のためだけに依存を増やすには大きすぎる。Kura で必要なのは「単一キー組み合わせの録音 + Carbon RegisterEventHotKey への橋渡し」だけなので、`HotKeyRecorderView` を ~240 行の `NSView` サブクラスで実装。`NSEvent` の `keyDown` + `charactersIgnoringModifiers` で十分カバーできる
- **ホットキー表示文字列は録音時に確定して保存**: keyCode + modifiers だけ保存して表示時に逆引きする案もあったが、特殊キー (kVK_F1, kVK_Return 等) と通常文字キーで逆引きロジックが分岐し、キーボードレイアウト変更にも追従しにくい。録音時の `event.charactersIgnoringModifiers` をそのまま `display` に焼き込めば、ユーザーが録音した瞬間に見た文字列がそのまま再表示される
- **modifier 1 つ以上を必須**: 単独キー (modifier なし) は OS や前面アプリのキーバインドと衝突しやすいため `HotKeyRecorderView.keyDown` で拒否しビープを鳴らす。F キー単独も同様に拒否される（実用上は modifier 必須で問題ない）
- **recording に入るのはマウスクリック経由のみ** (v0.8): Tab navigation で focus が当たった瞬間に recording モードに入る設計だと、次のキー入力 (Tab で別のフィールドに移ろうとした Space 等) で既存 hotkey が誤って上書きされてしまう。`mouseDown` で `pendingRecordingActivation` フラグを立てて `becomeFirstResponder` でそれを見ることで「クリック経由でだけ録音突入、それ以外は focus ring のみ」を表現する。Tab focus 中の Space/Return での録音開始は今のところサポートしない (将来の追加機能候補)
- **Escape は modifier なしのときだけ録音キャンセル** (v0.8): Cmd+Esc や Shift+Esc のような Escape を含む組み合わせも妥当な hotkey 候補なので、modifier 付きの Escape は通常の登録パスに流す。modifier なしの Escape 単独だけ「録音キャンセル」として扱う
- **録音中の `reloadFromStore` は recorder.hotKey を上書きしない** (v0.8): `.kuraPreferencesDidChange` や `showWindow` 経由で再同期が走ったとき、録音中の recorder の状態を尊重する (上書きすると入力途中の hotKey 候補が消える)。「デフォルトに戻す」ボタンだけは録音中でも反映したいので、`resetHotKey` で先に `makeFirstResponder(nil)` を呼んで明示的に録音を終了させてから reload する
- **HotKeyManager の install 失敗は `update` で retry 可能化** (v0.8): 旧設計だと `init` 内で `installSharedHandlerIfNeeded` が失敗した瞬間に early return していたため、`Self.handler` が未代入のまま固定化されていた。`update` で別キーが来ても handler が nil なので callback が silent no-op、ユーザーから見ると「設定したのに反応しない」状態。修正後は `init` で install を呼ばず `Self.handler` を必ず代入。`registerHotKey` の頭で idempotent な `installSharedHandlerIfNeeded` を呼び、install 失敗時は `current(KeyCode/Modifiers)` を更新せず return することで、次の `update` が同値で来ても差分判定をパスして再試行できる。`InstallEventHandler` は軽量なので毎回の試行コストも問題にならない
- **HotKeyManager の単一 instance 契約を assertion で明示** (v0.8): `Self.handler` を static slot に持つ設計上、複数 instance を作ると後勝ち上書きで誤発火源になる。`init` 冒頭で `assert(Self.handler == nil)` を入れ、テスト中や設計事故で 2 個目を作った瞬間に debug build で落とす。production では AppDelegate に 1 個のみ作る運用は変わらず、契約を型レベル外で明示するための assertion
- **`PreferencesStore.hotKey` の getter は `UInt32(exactly:)` で範囲外を弾く** (v0.8): UserDefaults には `Int` で保存しているため 64bit プラットフォームでは `UInt32` 範囲外の値も入りうる（手書き plist や別バージョン書き戻し）。`UInt32(_:)` での truncation を `RegisterEventHotKey` に渡すと未定義動作になるため、`UInt32(exactly:)` で範囲外なら `.default` に倒す。同じ guard 句で `keyCode > 0` も維持する（kVK_ANSI_A=0 とは別物、Carbon は 0 を未定義扱い）

### 含まれないもの

- v0.7 で予定していた 5 項目はすべて完了。v0.8 以降で追加するなら独立した節として追記する

## 制約と妥協

- **他アプリのメニューバーアイコン画像は使えない** — Dock/Finder のアプリアイコンで代用
- **アイコンの自動再配置はできない** — `kAXPositionAttribute` は読めるが、他アプリの NSStatusItem には書けない（`isAttributeSettable` が false）。ユーザーが ⌘+ドラッグで手動配置
- **macOS システム純正アイコン（時計・コントロールセンター等）は隠せない** — 蔵より右端側に固定配置されているため
- **新規 NSStatusItem は既存項目の左に出現する**（macOS 11+ 仕様、autosaveName で位置記憶しているアプリは前回位置）— 位置ベース設計では「新規アプリが自動的に蔵入り」する挙動になる
- **NSStatusItem の同 count 入れ替えは検出できない** — AX レイヤーには NSStatusItem の安定した identity がない。`AXTitle`/`AXDescription` は表示として正常に変化する（時刻、進捗、未読数等）ため fingerprint に使えず、`AXIdentifier` を設定しているアプリは少ない。fail-safe として「複数 NSStatusItem を持ち一部だけ対象」のアプリでは `isExecutable = false` で AXPress を抑止する（メニュー項目は disabled 表示）。「NSStatusItem 1 個のみ」または「全 NSStatusItem が対象」のアプリは並び替えがあっても安全なので通常通り操作可能
- **同 bundleId の複数プロセスは非対応** — `byBundle` / `nodeCache` が bundleId キーのため、2 プロセス目以降は静かに上書きされる。実用上ほぼ無いケースとして許容

## なぜ画面録画権限を避けるのか

- ユーザーの心理的抵抗が大きい
- macOS Sonoma 以降、画面録画中は紫バッジが出るため UX を損なう
- 「メニューバー管理」と「画面録画」の権限粒度が一致しない
- アクセシビリティ権限だけで本質的な機能（項目列挙 + クリック）は実装可能

## ログとプライバシー

Kura は AX 権限で他アプリのメニュー項目を覗く立場なので、覗いた内容が統合ログに残り
`log show` / sysdiagnose に紛れ込まないよう配慮する。`NSLog` は内容が無加工で残るため、
`os.Logger` (subsystem: `io.github.ymnao.kura`) に統一し `Sources/Kura/Log.swift` に
category を集約している (`app` / `scan` / `fold` / `hotkey` / `ui`)。

privacy ポリシー (今後ログを足す際の判断基準):

| データ | privacy | 理由 |
|---|---|---|
| **他アプリのメニュー項目タイトル** | `.private` | 他アプリの内部情報。予定・アカウント名・VPN 接続先・クリップボード断片等が入り得る |
| bundleId / アプリ数 / インデックス | `.public` | インストール済みアプリ名程度の情報量で、popover の不具合調査に不可欠 |
| 計測値 (foldTiming の ms)・状態フラグ | `.public` | 機微情報なし |
| ホットキーの keyCode / modifiers | `.public` | キーの組み合わせ自体は機微でない (入力内容ではない) |

補足:
- `os.Logger` は **String 補間のデフォルトが `.private`**。公開したい String には明示的に
  `.public` を付ける。Int/Double/Bool のデフォルトは `.public` なので指定不要。
- `String(format:)` で事前組み立てすると privacy 指定が効かなくなる。**必ず補間で直接**書く。
- 開発時にタイトルを見たい場合は `sudo log config --subsystem io.github.ymnao.kura --mode "private_data:on"`
  で一時的にマスクを外す。恒久コードの privacy は緩めない。
- 絞り込みは `log stream --predicate 'subsystem == "io.github.ymnao.kura"'`。

レベル別ポリシー (詳細は `Sources/Kura/Log.swift` の docstring):

| レベル | 永続化 | 用途 |
|---|---|---|
| `.debug` / `.info` | メモリのみ (稼働中の `log show --info` でしか見えない) | 開発時の詳細トレース |
| `.notice` | ディスク persist | 事後追跡したい計測ログ (`foldTiming` など) |
| `.warning` / `.error` / `.fault` | ディスク persist + Console.app 表示 | 異常系 |

`foldTiming` は `.notice` で出しているので、
`log show --last 7d --predicate 'subsystem == "io.github.ymnao.kura" AND category == "fold"' | grep foldTiming`
で過去分を掘れる。並列化 (audit-2026-07/06) の要否判断はこの実測基盤で実施し、**不採用**と結論した (詳細はスキャンタイミング節を参照)。

## ロードマップ

- **v0.4** (完了): セパレータ方式の折りたたみ実装（2 NSStatusItem）+ 右クリックメニューに「折りたたむ／展開する」追加 + 位置ベース対象スキャナ + 3 階層メニュー走査と単項目チェーン collapse + RegistrationStore 廃止
- **v0.5** (完了): グローバルホットキー（⌃⌥⌘K、Carbon `RegisterEventHotKey`）
  - 開閉アニメーション: `length` 補間方式を試したが、毎フレームのメニューバー再レイアウトコストで体感が重く廃止（[#6](https://github.com/ymnao/Kura/pull/6) close 済み）
  - ノッチ裏アイコン操作: v0.4 の位置ベース設計の副産物として実現済み（上記「対象アプリの選定」参照）
- **v0.6** (完了): 蔵対象アプリの並び替え永続化（popover で D&D、`UserDefaults "kura.appOrder"` に bundleId 配列を保存）+ popover UI 刷新（`NSStackView` + 自前 `IconView` の 4 列アイコングリッド、クリックで `NSMenu` 展開、`.applicationDefined` 手動 close）+ 蔵アイコン SF Symbol 化（`archivebox` / `archivebox.fill` で fold 状態を視覚化）
- **v0.7** (完了): 環境設定 UI（独立 NSWindow、右クリックメニューから開く、`NSTabView` で「一般」「対象アプリ」「ホットキー」タブ）。蔵アイコン symbol 選択 / 起動時 fold 状態 / Mac 起動時自動起動（`SMAppService.mainApp`）/ 対象アプリ除外リスト (`AppExclusionStore` + NSTableView) / 折りたたみトグルのホットキーカスタマイズ (`HotKeyRecorderView` + `HotKeyManager.update`) の 5 設定をユーザー操作で変更可能化
- **v0.8** (完了): 品質固め — `/code-review max effort` で出た 12 件 findings を 3 PR (#20 録音 UX 修正 / #21 HotKeyManager 堅牢化 / quality-cleanup) に分けて全件消化

## 未来の検討事項

- macOS のメジャーバージョンごとの AXUIElement 仕様変化への追従
- メニューバー項目がカスタムビュー実装の場合のフォールバック
- 多数アプリ起動時のパフォーマンス（lazy enumeration / AXObserver）
- アプリアイコンが取れない場合のフォールバック（汎用アイコン）
- 位置ベース設計移行時、ユーザーの並べ替え意図を尊重する優先度（例: 「お気に入り」を別 NSStatusItem で表示）
