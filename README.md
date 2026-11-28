# Kura（蔵）

[![Build](https://github.com/ymnao/Kura/actions/workflows/build.yml/badge.svg)](https://github.com/ymnao/Kura/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Platform](https://img.shields.io/badge/Platform-macOS%2014%2B-blue)](https://www.apple.com/macos/)

> macOS のメニューバーアイコンを「蔵」に収納し、当主（あなた）が自由に出し入れするツール。

少年漫画『カグラバチ』に登場する漣家の妖術「蔵」（亜空間操作の術）がモチーフ。

## なぜ作ったか

ノッチ付き MacBook では、メニューバーアイコンが多いと**ノッチの裏にサイレントに隠される**問題があります。既存ツール（Bartender, Ice）は便利ですが、**画面録画権限を要求する**ため抵抗があるユーザーもいます。

Kura は**画面録画権限を一切使わず、アクセシビリティ権限だけ**で動作します。

## 特徴

- **画面録画権限不要** — アクセシビリティ権限のみ
- **軽量** — AppKit のみ、ポーリングなし、メモリ常駐 < 30MB が目標
- **シンプル** — 機能を絞って、迷わず使える
- **macOS ネイティブ** — Swift + AppKit
- **カスタマイズ可能** — 蔵アイコン symbol / ホットキー / 起動時 fold / Mac 起動時自動起動 / 対象アプリ除外リスト を環境設定から変更可能

## 要件

- macOS 14 (Sonoma) 以降

## インストール

### Homebrew（推奨）

```bash
brew install --cask ymnao/tap/kura
```

ダウンロードした dmg の SHA-256 検証と quarantine 属性の削除（後述の `xattr` 手順）まで自動で行われるため、そのまま `/Applications/Kura.app` を開けます。初回起動時にアクセシビリティ権限のプロンプトが出るので許可してください。

- アップデート: `brew upgrade --cask kura`
- アンインストール: `brew uninstall --cask kura`（設定ファイルも消す場合は `brew uninstall --zap --cask kura`）

Cask の定義は [ymnao/homebrew-tap](https://github.com/ymnao/homebrew-tap) にあります。

### 手動（dmg）

1. [Releases](https://github.com/ymnao/Kura/releases) ページから最新版の `Kura.dmg` と `Kura.dmg.sha256` をダウンロード
2. ダウンロードした dmg が改ざんされていないか検証する（推奨）:

   ```bash
   shasum -a 256 -c Kura.dmg.sha256
   # => Kura.dmg: OK と出れば正常
   ```

   `Kura.dmg.sha256` は同じ Releases ページに添付されています。
3. `Kura.dmg` をダブルクリックでマウント、表示された Finder ウィンドウで `Kura.app` を `Applications` フォルダにドラッグ
4. dmg をアンマウント（Finder サイドバーで eject）
5. ターミナルで quarantine 属性を剥がす（macOS の Gatekeeper 警告を回避するため）:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Kura.app
   ```

6. `/Applications/Kura.app` を開く
7. 初回起動時にアクセシビリティ権限のプロンプトが出るので許可

> **なぜ `xattr` が必要?** Kura は ad-hoc 署名で配布しているため、macOS の Gatekeeper が「開発元が未確認」と警告を出します。`xattr -dr com.apple.quarantine` はダウンロードファイルに付く隔離属性を削除するコマンドで、この警告を回避できます。チェックサム検証を済ませてから実行することを推奨します。ソースコードはすべて公開しているので、自前でビルドする選択肢（下記）もあります。

## 自前でビルドする場合

開発時、または `xattr` を使いたくない場合は自前でビルドできます。Xcode 16 以降と macOS 14 が必要です。

```bash
git clone https://github.com/ymnao/Kura.git
cd Kura
./build.sh && open .build/Kura.app
```

詳しいビルド手順 (`swift build` / `swift run`)、停止方法、開発フローは [CONTRIBUTING.md](CONTRIBUTING.md) を参照。

## 使い方

1. 初回起動でアクセシビリティ権限を許可する
2. メニューバーに「蔵」と「セパレータ（薄い縦線アイコン）」2 本が表示される
3. **⌘+ドラッグでセパレータ 2 本を隣同士にして、蔵の左側に並べ替える**（初回のみ。次回以降は `autosaveName` で記憶される）
4. 隠したいメニューバーアイコンを **⌘+ドラッグ** でセパレータの左側に並べる
5. 蔵の操作:
   - **左クリック** — ポップオーバーが開き、蔵に納まっているアプリのメニュー項目が一覧表示される（クリックで発火）
   - **右クリック** — 「折りたたむ／展開する」「Kura を終了」メニュー
   - **⌃⌥⌘K**（Ctrl+Option+Cmd+K）— 折りたたみ／展開のトグル（グローバルホットキー）
6. 「折りたたむ」でセパレータ 2 本がそれぞれ画面幅の半分弱まで膨張し、その左側のアイコンを画面外（ノッチ裏含む）に押し出す

蔵対象は「蔵より左にあるアイコン」と**位置で定義**されるため、明示的な登録設定はありません。

## アーキテクチャ

詳細は [ARCHITECTURE.md](ARCHITECTURE.md) を参照。

## 変更履歴

[CHANGELOG.md](CHANGELOG.md) を参照。

## コントリビュート

[CONTRIBUTING.md](CONTRIBUTING.md) を参照。

## ライセンス

[MIT](LICENSE)
