# 常駐アプリ観点の監査 (2026-07-03) — 改善実装プラン集

Kura v1.0.0 (main = 12c3cd5 時点) を「常駐させるアプリ」という前提で
セキュリティ / パフォーマンス / 堅牢性の観点から監査した結果と、各指摘の実装プラン。

各ドキュメントは**この会話やこの PC のコンテキストなしで実装に着手できる**ことを目標に、
背景・具体的なコード変更・検証手順・リスクまで書いてある。

**実装者 (AI エージェント含む) への注意**: 文中の `ファイル名:行番号` はすべて
main = 12c3cd5 (v1.0.0) 時点のもの。行番号がズレていたら**コードスニペットと
シンボル名の方を正**として該当箇所を検索すること。スニペットは「変更前」を
現物から引用しているので、一致しない場合はコードが変わっている = 前提の再確認が必要。

## 一覧と優先度

| # | ドキュメント | 分類 | 優先度 | 規模感 |
|---|---|---|---|---|
| 01 | [Hardened Runtime の有効化](01-hardened-runtime.md) | セキュリティ | **高** | 小 (build.sh 数行) |
| 02 | [配布物の完全性検証 (チェックサム)](02-release-integrity.md) | セキュリティ | **高** | 小 |
| 03 | [ログのプライバシー対策 (os.Logger 移行)](03-log-privacy.md) | セキュリティ | 中 | 中 (全 NSLog 置換) |
| 04 | [AX 権限付与のイベント駆動検知](04-ax-permission-detection.md) | 堅牢性 | 中 | 小 |
| 05 | [ホットキー登録失敗のユーザーフィードバック](05-hotkey-registration-feedback.md) | 堅牢性 | 低 | 小 |
| 06 | [layout scan の並列化](06-parallel-layout-scan.md) | パフォーマンス | 中 (要実測) | 中 |
| 07 | [アプリ切替通知の購読スコープ化](07-workspace-observer-scoping.md) | パフォーマンス | 低 | 小 |
| 08 | [IconView の contentsScale 追従](08-icon-contents-scale.md) | パフォーマンス | 低 | 極小 |
| 09 | [ScanResult.notRunning の dead case 削除](09-cleanup-notrunning.md) | cleanup | 低 | 極小 |
| 10 | [【機能調査】ホバーで popover を開くオプション](10-hover-popover-feasibility.md) | 機能追加 | — (要望次第) | 中 |

## 推奨する PR 分割

ブランチ規約 (`feature/` / `fix/` / `refactor/` / `docs/`) に沿った分割案:

1. **`fix/hardened-runtime-and-checksum`** — 01 + 02。どちらも build.sh / release.sh /
   README が対象で作業領域が同じ。セキュリティ効果が最大なので最初に。
   → PR [#35](https://github.com/ymnao/Kura/pull/35) merged (2026-07)
2. **`refactor/os-logger-migration`** — 03。機械的な置換が主で独立性が高い。
   → PR [#36](https://github.com/ymnao/Kura/pull/36) merged (2026-07)
3. **`feat/ax-permission-notification`** — 04。AppDelegate のみ。
   → PR [#37](https://github.com/ymnao/Kura/pull/37) merged (2026-07)
4. **`refactor/scan-parallelize`** — 06。**着手前に foldTiming ログで実測して要否を判断**
   (ドキュメント内の判断基準を参照)。
   → 実測 (2026-07-05, M4, 13 サンプル) で `layout=` が常時 200ms 未満 (最大 21ms) だったため
   **不採用**。PR [#39](https://github.com/ymnao/Kura/pull/39) で foldTiming ログを `.notice` に
   引き上げて実測基盤だけ整備した状態で本 doc を閉じる。詳細は 06 doc 末尾参照。
5. **`fix/minor-quality`** — 05 + 07 + 08 + 09 をまとめて。いずれも小さく相互に独立。
   → PR [#38](https://github.com/ymnao/Kura/pull/38) merged (2026-07)

02 の Phase 2 (Developer ID + notarization) は **Apple Developer Program に当面加入しない
決定 (2026-07-03) のため見送り**。02 は Phase 1 (チェックサム) で完結させる。
Phase 2 のプランは将来加入する場合に備えて 02 のドキュメント内に残してある。

10 (ホバー open) は監査指摘ではなく機能追加の技術調査。実装する場合は
**`feature/hover-to-open-popover`** として独立 PR (監査系 PR と混ぜない)。

## 対応不要と判断した項目 (再調査の手間を省くための記録)

- **メモリリーク**: observer / NSEvent monitor / Task の解放経路を全数確認して漏れなし。
  `AppNode.deinit` の scanTask cancel、`setTargets` 内の `nodeCache` 枝刈り、
  `popoverDidClose` での monitor 解除、いずれも正しい。
- **UserDefaults 経由の攻撃面**: `PreferencesStore.hotKey` は `UInt32(exactly:)` +
  `keyCode > 0` で範囲外を弾き、`symbol` は enum rawValue 検証、配列系 (appOrder /
  appExclusion) は String 配列としてしか解釈されない。問題なし。
- **クラッシュ耐性**: folded 状態を意図的に永続化しない設計 (separatorItem.length のみで表現)
  のため、異常終了後は必ず展開状態で復帰し「アイコンが画面外で行方不明」事故が構造的に
  起きない。現状維持が正しい。
- **NotificationCenter の userInfo 信頼**: `.kuraDidCompleteScan` はプロセス内通知のみで
  外部から偽装不可。問題なし。
