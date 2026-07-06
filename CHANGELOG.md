# Changelog

すべての変更点をこのファイルに記録します。
書式は [Keep a Changelog](https://keepachangelog.com/ja/1.1.0/) に準拠し、
バージョン番号は [Semantic Versioning](https://semver.org/lang/ja/) を採用しています。

## [1.1.0] - 2026-07-06

### 追加

- **ホバーで popover を開くオプション** — 蔵アイコンにマウスを乗せるだけで popover を表示する設定を環境設定に追加。folded 中のホバー表示や 1 クリック目からのボタン反応にも対応 (#42, #43, #44, #45)
- **アクセシビリティ権限のイベント駆動検知** — 権限付与を検知して自動で機能を有効化。付与後のアプリ再起動が不要に (#37)
- **Homebrew 対応** — `brew install --cask ymnao/tap/kura` でインストール可能に ([ymnao/homebrew-tap](https://github.com/ymnao/homebrew-tap)) (#48)

### 修正

- ホットキー登録に失敗した後、同じキーを再録音しても retry 救済が働かない問題を修正 (#41, #45)
- folded 中に対象アプリ設定を変更しても popover に反映されない問題を修正 (#45)

### セキュリティ

- Hardened Runtime を有効化し、配布 dmg に SHA-256 チェックサムを添付 (#35)
- ログを os.Logger に移行し、動的値をプライバシーマスク対象に (#36)

### 内部改善

- fold 処理の計測ログ (`foldTiming`) をディスク永続化される notice レベルに変更 (#39)
- ホットキー登録失敗時のフィードバック、アプリ切替通知の購読スコープ化、IconView の contentsScale 追従などの品質改善 (#38)

## [1.0.0] - 2026-06-28

初の安定版リリース。

### 機能

- **メニューバーアイコンを「蔵」に収納** — `archivebox` SF Symbol を「蔵」アイコンとして表示。蔵の左に並べたアプリのメニューバーアイコンを折りたたんでノッチ裏や画面外に押し出し、右側のアイコンはそのまま残す
- **ポップオーバーで呼び出し** — 蔵を左クリックすると、蔵に納まっているアプリのメニューバー項目を一覧表示。クリックで AXPress 発火
- **ホットキー** — `⌃⌥⌘K`（Ctrl+Option+Cmd+K）で折りたたみ／展開をトグル。環境設定の「ホットキー」タブで任意のキーに変更可能
- **位置ベースの対象判定** — 蔵より左にあるアイコンを「蔵対象」と扱うため、登録不要。並べ替えは macOS 標準の `⌘+ドラッグ`
- **並び順の永続化** — `autosaveName` でセパレータ位置を、UserDefaults でアプリ並び順を保存
- **対象アプリ除外リスト** — 環境設定の「対象アプリ」タブで、蔵で管理したくないアプリをチェックボックスで除外
- **起動時 fold 状態** — 起動時に自動で折りたたんだ状態にする設定
- **Mac 起動時自動起動** — `SMAppService` 経由でログイン時に Kura を起動
- **蔵アイコン symbol 選択** — `archivebox` / `tray` / `shippingbox` / `square.stack` / `bubbles.and.sparkles` から選択。`bubbles` は『カグラバチ』で蔵に物を出し入れする際の泡エフェクトをイメージ

### 必要権限

- **アクセシビリティ権限のみ** — 画面録画権限は一切要求しません

### 動作環境

- macOS 14 (Sonoma) 以降

[1.1.0]: https://github.com/ymnao/Kura/releases/tag/v1.1.0
[1.0.0]: https://github.com/ymnao/Kura/releases/tag/v1.0.0
