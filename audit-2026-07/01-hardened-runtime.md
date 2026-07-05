# 01. Hardened Runtime の有効化

- 分類: セキュリティ / 優先度: **高** / 規模: 小
- 対象: `build.sh`

## 背景 (なぜ問題か)

現状 `build.sh:45-52` は ad-hoc 署名のみで、`--options runtime` (Hardened Runtime) を
**意図的に外している**。コメントの理由は「Hardened Runtime は dyld 層の保護で TCC とは
別レイヤー、ad-hoc 配布では益が薄く副作用源になり得る」。

この判断には **「Kura はアクセシビリティ権限を持ったまま常駐するプロセス」という観点が
抜けている**。Hardened Runtime がないと、同一ユーザー権限で動く悪意あるプロセスが

```bash
DYLD_INSERT_LIBRARIES=/tmp/evil.dylib /Applications/Kura.app/Contents/MacOS/Kura
```

のように環境変数付きで Kura を起動するだけで、任意の dylib を Kura プロセス内に注入できる。
注入されたコードは **Kura の AX 信頼をそのまま利用**して他アプリの UI 操作・AX 経由の
コンテンツ読み取りができる。つまり「AX 権限を持たないマルウェアが Kura を踏み台に AX 権限を
獲得する」権限昇格経路になる。バイナリ自体は改変されないので TCC の CDHash 照合では
検出できない (TCC が守るのは「登録したバイナリと同一か」であり、起動時の dyld 注入は対象外)。

Hardened Runtime を有効にすると:
- `DYLD_INSERT_LIBRARIES` 等の dyld 環境変数が無視される
- Library Validation により「Apple 製 or 同一 Team ID 署名」以外の dylib ロードが拒否される
  (ad-hoc には Team ID がないため、事実上プラットフォームライブラリ以外は全部拒否 = Kura には好都合)
- デバッガアタッチ (`get-task-allow` なし) も拒否される

Kura はプラグイン機構を持たず、リンクするのはシステムフレームワークのみ
(AppKit / ApplicationServices / Carbon.HIToolbox / ServiceManagement) なので、
Library Validation による副作用は想定されない。

## 実装プラン

### 1. build.sh の codesign に `--options runtime` を追加

`build.sh:52` 付近:

```bash
# 変更前
codesign_log=$(codesign --sign - --identifier "$BUNDLE_ID" --force "$APP" 2>&1) || {

# 変更後
codesign_log=$(codesign --sign - --identifier "$BUNDLE_ID" --options runtime --force "$APP" 2>&1) || {
```

### 2. 既存コメント (build.sh:46-48) の書き換え

「Hardened Runtime を外す理由」を書いた既存コメントは判断が逆転するので、以下の趣旨に差し替える:

```bash
# Hardened Runtime (--options runtime) を有効化する。
# Kura は AX 権限を持つ常駐プロセスなので dyld 注入 (DYLD_INSERT_LIBRARIES) の標的価値が高く、
# Library Validation + dyld 環境変数無効化で注入経路を塞ぐ。
# Kura はシステムフレームワークしかリンクしないため Library Validation の副作用はない。
# 注意: get-task-allow が無効になるためデバッガアタッチ不可。デバッグは swift build / swift run
# の生バイナリ (署名なし) で行うこと。
```

### 3. デバッグ体験の確認 (変更不要の見込み)

- `swift build` / `swift run` で作る生バイナリは build.sh を通らないので影響なし
  (CONTRIBUTING.md の開発フローがこちらを案内していることを確認する)。
- `./build.sh debug` で .app を作った場合も Hardened Runtime が乗るが、
  .app に対して lldb アタッチが必要になるケースは現状ない。もし必要になったら
  `CONFIG` が `debug` のときだけ `--options runtime` を外す分岐を足せばよい
  (最初から分岐を入れるのは YAGNI なので不要)。

## 検証手順

1. `./build.sh release` が成功すること
2. 署名フラグの確認:
   ```bash
   codesign -dvv Kura.app 2>&1 | grep flags
   # => flags=0x10000(runtime) を含むこと
   ```
3. 機能のスモークテスト (Hardened Runtime の副作用が出やすい箇所):
   - 起動 → AX 権限プロンプト → 許可 → popover でメニュー一覧が出る (AX API)
   - ⌃⌥⌘K で折りたたみ／展開 (Carbon RegisterEventHotKey)
   - 環境設定 → 自動起動 ON/OFF (SMAppService)
4. 注入が塞がれたことの確認:
   ```bash
   # 適当なダミー dylib で確認
   echo 'void __attribute__((constructor)) hook(void){ __builtin_printf("INJECTED\n"); }' > /tmp/t.c
   clang -dynamiclib -o /tmp/evil.dylib /tmp/t.c
   DYLD_INSERT_LIBRARIES=/tmp/evil.dylib ./Kura.app/Contents/MacOS/Kura
   # => "INJECTED" が出力されないこと (Hardened Runtime 無効ビルドでは出力される)
   ```

## リスク・注意点

- **TCC の CDHash 問題とは独立**: ad-hoc 署名ではビルドごとに CDHash が変わり TCC が
  別アプリ扱いする問題は Hardened Runtime を付けても変わらない (build.sh の tccutil reset
  運用は継続)。根本解決は Developer ID 署名だが、Apple Developer Program に当面加入しない
  決定のため許容する ([02](02-release-integrity.md) 参照)。
- Hardened Runtime には entitlement で個別に穴を開ける仕組みがあるが
  (`com.apple.security.cs.allow-dyld-environment-variables` 等)、**一切足さないこと**。
  足したら本対応の意味がなくなる。
- CI (`.github/workflows/build.yml`) は `./build.sh release` を呼んでいるだけなので変更不要。
  CI 上で codesign (ad-hoc) は問題なく通る。

## 見積もり

実装 10 分 + 検証 20 分程度。
