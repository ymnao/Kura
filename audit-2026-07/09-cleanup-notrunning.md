# 09. ScanResult.notRunning の dead case 削除

- 分類: cleanup / 優先度: 低 / 規模: 極小
- 対象: `Sources/Kura/MenuBarItem.swift`, `MenuBarScanner.swift` (確認のみ), `KuraViewController.swift`

## 背景

`ScanResult` (MenuBarItem.swift:34-38) の `.notRunning` は**どこからも生成されない** dead case:

- 唯一の producer である `MenuBarScanner.scan` は `.failed(String)` か `.items` しか返さない
  (アプリが終了して pid が無効になった場合も AX エラー経由で `.failed("AXExtrasMenuBar fail")` になる)
- consumer 側には分岐だけ残っている:
  - `KuraViewController.buildMenu` の `case .notRunning:` →「起動していません」表示 (到達不能)
  - `KuraViewController.waitForAllScansAndCheckSuccess` の `case .failed, .notRunning, nil:`

到達不能な UI 文言は「このケースはハンドリング済み」という誤解を生むので、
enum から落として実態に合わせる。

## 実装プラン

1. `MenuBarItem.swift:35` — `case notRunning` を削除

```swift
enum ScanResult: @unchecked Sendable {
    case failed(String)
    case items([MenuBarItem])
}
```

2. `KuraViewController.buildMenu` (KuraViewController.swift:331-332) — 分岐を削除

```swift
case .notRunning:
    menu.addItem(disabledItem(title: "起動していません"))
```

3. `KuraViewController.waitForAllScansAndCheckSuccess` (KuraViewController.swift:184-186) —

```swift
// 変更前
case .failed, .notRunning, nil: return false
// 変更後
case .failed, nil: return false
```

4. コンパイルエラーが出る箇所が他にないことを `swift build` で確認
   (exhaustive switch なので削除漏れはコンパイラが検出する)。

## 補足: 削除ではなく「実装する」選択肢を検討した結果

「アプリ終了を検知して『起動していません』を出す」機能として活かす案もあるが:

- layout scan (蔵対象の列挙) はアプリ終了時に次回 scan でそのアプリ自体が消えるので、
  「終了したアプリの node が popover に残って `.notRunning` を出す」状況は
  折りたたみ中に限られる
- 折りたたみ中はアプリ終了しても scan が走らず cache が残る設計 (意図的) なので、
  クリック時に AXPress が失敗するだけ。ここに「起動していません」を正確に出すには
  pid 生存確認の追加実装が必要で、レアケースに対して見合わない

よって削除が妥当。将来必要になれば `NSWorkspace.didTerminateApplicationNotification`
購読とセットで再導入する (この判断メモを PR 説明に書いておく)。

## 検証手順

- `swift build` が通ること
- popover のメニュー表示 (正常系 / 読込中 / 走査失敗) の回帰確認

## 見積もり

10 分。
