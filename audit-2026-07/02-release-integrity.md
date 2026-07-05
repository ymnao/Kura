# 02. 配布物の完全性検証 (チェックサム / notarization)

- 分類: セキュリティ / 優先度: **高** / 規模: Phase 1 は小、Phase 2 は中
- 対象: `release.sh`, `README.md`, (Phase 2 で `build.sh`)

> **決定 (2026-07-03): Apple Developer Program には当面加入しない。**
> 実装対象は Phase 1 (チェックサム) のみ。Phase 2 (Developer ID + notarization) は
> 将来加入する場合の参考として残すが、今回の対応スコープ外。
> これに伴い ad-hoc 署名の TCC thrash (ビルドごとの権限取り直し) と README の
> `xattr` 手順は許容し続ける判断になる。

## 背景 (なぜ問題か)

README のインストール手順は `xattr -dr com.apple.quarantine /Applications/Kura.app` で
Gatekeeper の警告を回避する案内をしている。ad-hoc 署名なのでこれ自体はやむを得ないが、
現状 **dmg のチェックサムを一切公開していない**ため、ユーザーは「ダウンロードした dmg が
リリース作者の作ったものと同一か」を検証する手段がない。

Kura は**アクセシビリティ権限を渡すアプリ**であり、改ざんされた dmg を掴まされた場合の
被害が大きい (AX 権限 = 他アプリの UI 操作・読み取り)。Gatekeeper を自分で外す手順を
案内している以上、代わりの検証手段を提供する責任がある。

対応は 2 段階に分ける:

- **Phase 1 (すぐできる)**: SHA-256 チェックサムの生成・公開と README への検証手順追加
- **Phase 2 (Developer Program 加入後)**: Developer ID 署名 + notarization。
  Gatekeeper 警告と `xattr` 手順自体が不要になり、ad-hoc の TCC thrash
  (ビルドごとに CDHash が変わり権限を取り直す問題) も同時に解消する

## Phase 1: SHA-256 チェックサム

### 1. release.sh の末尾にチェックサム生成を追加

`release.sh` の step 7 (`hdiutil convert` ... `rm -f "$TMP_DMG"`) の直後:

```bash
# 8. チェックサム生成 — GitHub Releases に dmg と一緒にアップロードする。
# ユーザーが「ダウンロードした dmg がリリース時のものと同一か」を検証できるようにする
# (ad-hoc 署名 + xattr 剥がし運用では Gatekeeper による完全性検証が働かないため必須)。
echo "==> generate checksum"
shasum -a 256 "$DMG" | tee "$DMG.sha256"
```

最後の案内 echo にも追記:

```bash
echo "Releases へのアップロード時は $DMG と $DMG.sha256 の両方を添付すること"
```

### 2. .gitignore の確認

`Kura.dmg` が ignore されているなら `Kura.dmg.sha256` も追加する
(`*.dmg*` 等でまとめてもよい)。

### 3. README のインストール手順に検証ステップを追加

現在の手順 1 (dmg ダウンロード) と手順 2 (マウント) の間に挿入:

```markdown
2. ダウンロードした dmg が改ざんされていないか検証する (推奨):

   ```bash
   shasum -a 256 -c Kura.dmg.sha256
   # => Kura.dmg: OK と出れば正常
   ```

   `Kura.dmg.sha256` は同じ Releases ページに添付されている。
```

既存の「なぜ `xattr` が必要?」の注記に一文足す:
「チェックサム検証を済ませてから実行することを推奨します」。

### 4. リリース運用への組み込み

CHANGELOG や既存のリリース手順メモがあれば「dmg + .sha256 を両方アップロード」を追記。
過去リリース (v1.0.0) にも遡って .sha256 を添付しておくとなお良い
(手元に当時の dmg がある場合のみ。作り直した dmg は CDHash が変わるので不可)。

## Phase 2: Developer ID + notarization (見送り — 将来の参考として保持)

前提: Apple Developer Program 加入 ($99/年)。**当面加入しない決定のため実施しない。**
以降は将来方針が変わった場合の作業メモ。

### 1. 署名の切り替え (build.sh)

```bash
# 環境変数 KURA_SIGN_IDENTITY があれば Developer ID 署名、なければ従来の ad-hoc にフォールバック
SIGN_IDENTITY="${KURA_SIGN_IDENTITY:--}"
codesign --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" --options runtime --timestamp --force "$APP"
```

- `--timestamp` は Developer ID 署名時のみ意味を持つ (ad-hoc では無視される)
- Developer ID 署名時は **tccutil reset が不要になる** (署名 identity が安定するため
  ビルドを跨いで TCC が同一アプリと認識する)。`SIGN_IDENTITY` が `-` (ad-hoc) のとき
  だけ reset する分岐にする:

```bash
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    tccutil reset Accessibility "$BUNDLE_ID" || ...
fi
```

### 2. notarization (release.sh)

dmg 生成後に追加:

```bash
# notarytool のプロファイルは事前に 1 度だけ登録:
#   xcrun notarytool store-credentials kura-notary \
#     --apple-id <APPLE_ID> --team-id <TEAM_ID> --password <app-specific password>
echo "==> notarize"
xcrun notarytool submit "$DMG" --keychain-profile kura-notary --wait
echo "==> staple"
xcrun stapler staple "$DMG"
```

- `--wait` は通常数分。失敗時は `xcrun notarytool log <submission-id> --keychain-profile kura-notary`
  で理由を確認する。
- notarization の必須条件: Hardened Runtime 有効 (→ [01](01-hardened-runtime.md) が前提)、
  secure timestamp (`--timestamp`)、Developer ID 署名。

### 3. README の全面書き換え

- `xattr -dr com.apple.quarantine` 手順を削除 (notarized アプリでは不要)
- 「なぜ xattr が必要?」の注記を削除
- 初回起動時の AX プロンプト説明はそのまま

### 4. ARCHITECTURE.md への追記

「なぜ画面録画権限を避けるのか」と同レベルの節として「配布と署名」を追加し、
ad-hoc → Developer ID の移行経緯と TCC thrash が解消した旨を記録する。

## 検証手順

Phase 1:
- `./release.sh` 後に `Kura.dmg.sha256` が生成される
- `shasum -a 256 -c Kura.dmg.sha256` が OK を返す
- dmg を 1 byte 書き換えると FAILED になる

Phase 2:
- `spctl -a -vv -t install Kura.dmg` が `accepted / source=Notarized Developer ID` を返す
- quarantine 属性付きのまま (xattr を剥がさず) マウント → /Applications へコピー → 起動して
  Gatekeeper 警告が出ないこと
- ビルドし直して再インストールしても AX 権限が**取り直しにならない**こと (TCC thrash 解消の確認)

## リスク・注意点

- Phase 1 のチェックサムは「GitHub Releases ページ自体が改ざんされた」ケースには無力
  (dmg と .sha256 が同じ場所にあるため)。それでも CDN / ミラー / 転送経路の改ざん・破損の
  検出には有効で、費用ゼロでできる対策としては妥当。
- Phase 2 で `KURA_SIGN_IDENTITY` を CI に入れる場合は GitHub Actions の secrets +
  keychain インポートが必要になり作業が膨らむ。**まずはローカル release 運用のままでよい**
  (release.sh は現状もローカル実行前提)。

## 見積もり

Phase 1: 30 分。Phase 2: 加入手続きを除いて 2〜3 時間 (notarytool の初回セットアップ込み)。
