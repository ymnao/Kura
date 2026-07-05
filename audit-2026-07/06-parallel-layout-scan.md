# 06. layout scan の並列化

- 分類: パフォーマンス / 優先度: 中 (**着手前に実測で要否判断**) / 規模: 中
- 対象: `Sources/Kura/MenuBarLayoutScanner.swift`, `AppDelegate.swift` (呼び出し側の async 化)

## 背景 (なぜ問題か)

`MenuBarLayoutScanner.scanLeftOfKura` (MenuBarLayoutScanner.swift:117-167) は
起動中の全アプリ (regular + accessory) を **直列に** AX 照会する。
AX 呼び出しは `messagingTimeout = 0.5s` (AXHelpers.swift:14) の同期ブロッキングなので、
無応答アプリが n 個あると最悪 0.5s × n がそのまま scan 所要時間になる。

これが効くのは折りたたみ時: `performToggleFold` は scan 完了を await してから
`commitFold` する設計のため、**scan 遅延 = ユーザーがホットキーを押してから
折りたたまれるまでの体感遅延**に直結する。

## 着手前の判断基準 (必ず先にやる)

既に `foldTiming` 計測ログが仕込んである (AppDelegate.swift:534)。普段使いの環境で:

```bash
log show --last 7d --predicate 'eventMessage CONTAINS "foldTiming"' | grep foldTiming
# (03 適用後は --predicate 'subsystem == "io.github.ymnao.kura" AND category == "fold"')
```

- `layout=` が**常時 200ms 未満**なら並列化の体感効果はない。**この改善はやらずに閉じる**
  (ドキュメントに実測値を追記して不採用の記録を残す)。
- `layout=` が 500ms を超えるサンプルが日常的にあるなら着手する。

## 実装プラン

### 方針

アプリ単位の照会 (`statusItemPositions(pid:)`) を並列に投げ、結果をマージする。
ポイントは **同期ブロッキング呼び出しを Swift Concurrency の cooperative pool に
大量に持ち込まない**こと。cooperative pool の幅は CPU コア数程度しかなく、
0.5 秒ブロックする子タスクを数十個入れるとプロセス全体の Swift Concurrency が詰まる
(AppNode のメニュー詳細 scan も同じ pool を使っている)。

そこで**同時実行数を絞った TaskGroup** (スライディングウィンドウ) を使う。
ウィンドウ幅 4 なら、最悪ケース (全アプリ無応答) でも pool を 4 スレッドしか塞がず、
かつ「無応答アプリ 3 個で 1.5s → 0.5s」の短縮効果はほぼ満額取れる。

### 1. scanLeftOfKura を async 化

```swift
static func scanLeftOfKura(kuraX: CGFloat, kuraScreenFrameInAX: CGRect) async -> ScanLayoutResult {
    guard AccessibilityPermission.isTrusted else { return .unauthorized }
    let myPid = ProcessInfo.processInfo.processIdentifier
    let runningApps = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular || $0.activationPolicy == .accessory }
        .filter { $0.processIdentifier != myPid }
    // (bundleId, pid, name) の値だけ先に抜き出す。NSRunningApplication を
    // 子タスクへ渡さない (Sendable でないため)。
    let targets: [(bundleId: String, pid: pid_t, name: String)] = runningApps.compactMap { app in
        guard let bundleId = app.bundleIdentifier else { return nil }
        return (bundleId, app.processIdentifier, app.localizedName ?? bundleId)
    }

    /// 子タスク 1 個分の結果。ItemFetch に bundleId/name を添えて返す。
    struct AppScan: Sendable {
        let bundleId: String
        let pid: pid_t
        let name: String
        let fetch: ItemFetch   // ItemFetch に Sendable 適合を追加する (associated value は CGPoint? 配列のみ)
    }

    let maxConcurrent = 4
    var byBundle: [String: StatusBarApp] = [:]
    var failedBundleIds: Set<String> = []

    let scans: [AppScan]? = await withTaskGroup(of: AppScan.self, returning: [AppScan]?.self) { group in
        var results: [AppScan] = []
        results.reserveCapacity(targets.count)
        var iterator = targets.makeIterator()
        // 最初に maxConcurrent 個投入し、1 個完了するたびに次を投入するスライディングウィンドウ。
        for _ in 0..<maxConcurrent {
            guard let t = iterator.next() else { break }
            group.addTask { AppScan(bundleId: t.bundleId, pid: t.pid, name: t.name,
                                    fetch: statusItemPositions(pid: t.pid)) }
        }
        while let done = await group.next() {
            results.append(done)
            if Task.isCancelled {
                group.cancelAll()
                return nil   // → .cancelled
            }
            if let t = iterator.next() {
                group.addTask { AppScan(bundleId: t.bundleId, pid: t.pid, name: t.name,
                                        fetch: statusItemPositions(pid: t.pid)) }
            }
        }
        return results
    }
    guard let scans else { return .cancelled }

    // マージロジックは既存の直列版 (v1.0.0 の MenuBarLayoutScanner.swift:131-163) と
    // 意味的に同一。app ループの中に埋まっていたものを scans ループに移しただけで、
    // フィルタ条件 (screen frame contains / kuraX より左 / .zero 除外) は一切変えない。
    for scan in scans {
        switch scan.fetch {
        case .noStatusItems:
            continue
        case .transientFailure:
            failedBundleIds.insert(scan.bundleId)
        case .positions(let positions):
            var targetIndices: Set<Int> = []
            var minLeftX = CGFloat.greatestFiniteMagnitude
            for (i, maybePoint) in positions.enumerated() {
                guard let p = maybePoint,
                      p != .zero,
                      kuraScreenFrameInAX.contains(p),
                      p.x < kuraX else { continue }
                targetIndices.insert(i)
                if p.x < minLeftX { minLeftX = p.x }
            }
            guard !targetIndices.isEmpty else { continue }
            byBundle[scan.bundleId] = StatusBarApp(
                bundleIdentifier: scan.bundleId,
                name: scan.name,
                pid: scan.pid,
                leftmostX: minLeftX,
                menuBarIndices: targetIndices,
                menuBarItemCount: positions.count
            )
        }
    }
    let apps = byBundle.values.sorted { $0.leftmostX < $1.leftmostX }
    return .items(apps: apps, failedBundleIds: failedBundleIds)
}
```

補足: 直列版にあった `name = app.localizedName ?? bundleId` の fallback は
`targets` 構築時 (compactMap 内) に移動済みなのでここには現れない。

補足:

- `ItemFetch` / `AppScan` に `Sendable` を付ける。`ItemFetch.positions([CGPoint?])` は
  値型のみなので問題ない。
- **キャンセル協調**: 既存の「loop 内で Task.isCancelled を見て .cancelled を返す」動作は
  `while let done = await group.next()` 内のチェックで維持する。子タスク内の
  AX 呼び出し自体は中断できない (最大 0.5s 走り切る) が、これは直列版でも同じ。
- 結果の順序は byBundle (dict) に集約後 `leftmostX` でソートするので、
  子タスクの完了順に依存しない (決定性は保たれる)。

### 2. 呼び出し側 (AppDelegate.startScan) の変更

```swift
// 変更前 (AppDelegate.swift:351)
scanTask = Task.detached(priority: .userInitiated) { [weak self] in
    let result = MenuBarLayoutScanner.scanLeftOfKura(kuraX: kuraX, kuraScreenFrameInAX: kuraScreenFrameInAX)
    await self?.applyScanResult(result, generation: generation)
}

// 変更後 (scanLeftOfKura が async になっただけ)
scanTask = Task.detached(priority: .userInitiated) { [weak self] in
    let result = await MenuBarLayoutScanner.scanLeftOfKura(kuraX: kuraX, kuraScreenFrameInAX: kuraScreenFrameInAX)
    await self?.applyScanResult(result, generation: generation)
}
```

`scanTask?.cancel()` (startScan 冒頭) のキャンセルは TaskGroup の
`Task.isCancelled` チェックへ自然に伝播する。

### 3. ARCHITECTURE.md の更新

「スキャンタイミング」節に並列化の設計判断を追記:
- ウィンドウ幅 4 の理由 (cooperative pool 保護 vs 短縮効果のトレードオフ)
- foldTiming の before/after 実測値

## 検証手順

1. 通常環境で fold/expand を繰り返し、`foldTiming` の `layout=` が悪化していないこと
2. 挙動の回帰: 蔵対象の列挙結果 (popover の内容・並び) が直列版と一致すること
3. 無応答アプリの再現テスト: 適当な NSStatusItem 持ちプロセスを `kill -STOP <pid>` で
   サスペンドして scan させる。
   - 直列版: layout が +0.5s × (STOP した数)
   - 並列版: +0.5s 程度で頭打ち
   - STOP したアプリが `failedBundleIds` に入り fold がブロックされる、という
     既存のフェイルセーフが変わらないこと (`kill -CONT` で復帰も確認)
4. scan 中に popover 開閉・ホットキー連打をして世代管理 (`scanGeneration`) が
   壊れないこと (古い結果が新しい結果を上書きしない)

## リスク・注意点

- **AX API のスレッド安全性**: AXUIElement 呼び出しはスレッドセーフだが、本実装では
  さらに「アプリごとに独立した AXUIElement を子タスク内で生成して閉じる」構造なので
  共有もない。既存の detail scan (AppNode ごとに別 Task.detached で並走) が
  既に同じ前提で動いている実績がある。
- `withTaskGroup` の子タスクは呼び出し元 (Task.detached, userInitiated) の
  priority を継承するので priority 指定は不要。
- 効果がなかった場合に備え、直列版に戻しやすいよう **マージロジックは触らず
  「照会の投げ方」だけを変える** diff 構成にする。

## 見積もり

実測判断 15 分 + 実装 1.5 時間 + 検証 1 時間。

## 実測結果と判定 (2026-07-05, 追記)

**結論: 不採用。並列化には着手せず本 audit doc は閉じる。**

### 実測環境

- ハード: M4 MacBook Air
- ビルド: PR [#39](https://github.com/ymnao/Kura/pull/39) merge 直後の main (`6d935b0`) を `./build.sh` → `/Applications/Kura.app` に差し替え
- AX 権限付与済み、`subsystem == "io.github.ymnao.kura" AND category == "fold"` で `log show` により過去分取得可能な状態
- fold を意識的に **13 回発火** (manual fold 11 + auto foldOnLaunch 2)

### 計測値

| 発火経路 | サンプル数 | `layout=` の範囲 | `detail=` の範囲 |
|---|---|---|---|
| manual fold (ホットキー / メニュー) | 11 | 0.03 – 0.07ms | < 10ms |
| auto fold (`foldOnLaunch`) | 2 | 4.5ms / 21ms | < 10ms |

**全 13 サンプルで 200ms 超なし** (最悪ケースの auto fold ですら 21ms)。

本 doc「着手前の判断基準」の閾値「常時 200ms 未満なら並列化不要」に完全該当。

### 不採用の理由 (なぜ 200ms を超えないか)

`layoutMs` は「scan 走行時間そのもの」ではなく「fold イベント発火時点から
走行中の `scanTask` を await 完了まで待つ時間」を計測している (AppDelegate.swift:570 前後)。

Kura は **pre-scan 戦略** を採っており、fold ホットキーが押される前に scan cache が
既にヒットしている経路が多い:

- popover 開閉 (右クリックメニュー表示・アイコンクリック)
- 起動時 warmup (0.5 / 2 / 5 / 10s)
- AX 権限イベント駆動 (PR [#37](https://github.com/ymnao/Kura/pull/37) で追加、`com.apple.accessibility.api` 購読)

これらのタイミングで `scanTask` が済んでいるため、fold 時の await は cache hit ≒ 0ms で
返る。並列化しても短縮できる余地がない (0.05ms を 0.01ms にする意味はない)。

audit doc が想定していた「無応答アプリで scan 走行が長引く → fold が待たされる」
シナリオは、pre-scan 戦略で scan の**開始**タイミングが fold より十分前になるため、
通常運用では発生しない。

### 将来この判定が覆るケース

以下のいずれかが起きたら本 doc を再オープン検討:

- pre-scan 戦略が変わり、fold 時に初回 scan を走らせる経路が主要になった場合
- `foldOnLaunch` の auto fold で `layout=` が定常的に 200ms を超えるようになった場合
  (起動直後は warmup がまだ走り切っておらず、pre-scan 効果が薄い)
- `NSStatusItem` を持つアプリの平均数が大幅に増え、直列 scan 自体が 200ms を超えるようになった場合

再判定用の予測クエリ:

```bash
/usr/bin/log show --last 7d --predicate 'subsystem == "io.github.ymnao.kura" AND category == "fold"' | grep foldTiming
```

`.notice` レベルで persist されているため過去 7 日分を追跡可能 (PR [#39](https://github.com/ymnao/Kura/pull/39) で整備)。
