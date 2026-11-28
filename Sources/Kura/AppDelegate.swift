import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, FoldController, NSPopoverDelegate {
    /// 蔵本体（左クリックでポップオーバー、右クリックでメニュー）
    private var statusItem: NSStatusItem!
    /// セパレータ（折りたたみ時に length 膨張、蔵の左に置かれる前提）
    private var separatorItem: NSStatusItem!
    /// 押し出しを分担する 2 本目のセパレータ（separatorItem の隣に置かれる前提）
    private var extenderItem: NSStatusItem!
    private var popover: NSPopover!
    /// グローバルホットキー（デフォルト ⌃⌥⌘K で折りたたみ／展開トグル、環境設定で変更可）。
    /// アプリ寿命と同じライフタイムで保持し、プロセス終了時に OS が Carbon ホットキーを自動解除する。
    /// 環境設定からのカスタマイズは `handlePreferencesDidChange` で `update(keyCode:modifiers:)` を呼ぶ
    /// (差分判定は HotKeyManager 内部で行うため、無関係な設定変更通知でも安全に呼べる)。
    private var hotKeyManager: HotKeyManager?

    /// 蔵対象アプリの単一データソース。AppDelegate がスキャンの責任を持ち、
    /// 折りたたみ中も展開中も同じキャッシュを表示することで一貫性を保つ。
    /// **除外設定 (`AppExclusionStore`) を適用する前**の生スキャン結果を保持する。
    /// 除外解除 UX (環境設定の「対象アプリ」タブ) のため除外アプリも残し、
    /// VC への `setTargets` 直前に `visibleApps` 経由で除外を適用する。
    private var lastScanResult: [StatusBarApp] = []

    /// `lastScanResult` (AppOrderStore.applied 済み) に除外設定を適用した popover 表示対象の cache。
    /// popover の read 経路で重複 filter を避けるため stored で持ち、`lastScanResult` 変更時 +
    /// 除外設定変更時に `recomputeVisibleApps` で更新する。
    private var visibleApps: [StatusBarApp] = []

    /// `visibleApps` を最新の `lastScanResult` + 除外設定で再計算する。
    /// 呼び出し責務: applyScanResult / onReorder (`lastScanResult` 更新直後) +
    /// handlePreferencesDidChange (除外設定変更受信時)。
    private func recomputeVisibleApps() {
        visibleApps = AppExclusionStore.filtered(lastScanResult)
    }
    private var scanTask: Task<Void, Never>?
    /// 古い scan 完了が新しい結果を上書きしないよう世代管理する。
    /// startScan で +1、applyScanResult で世代一致のみ反映。
    private var scanGeneration: Int = 0
    /// 認可済み scan が一度でも成功したか。warmup の重複 kick をスキップするフラグ。
    /// 「lastScanResult が空でない」では正常な空 (.items([])) と未認可を区別できないため別フラグにする。
    private var didCompleteAuthorizedScan: Bool = false
    /// 直近の layout scan の生 result。`.items` 以外（未認可/キャンセル）なら最新の cache が
    /// 信用できない状態なので、折りたたみコミット時の判定に使う。
    private var lastLayoutScanResult: ScanLayoutResult?
    /// 折りたたみコミット待ち中フラグ。true の間は新規 scan kick を抑止し、
    /// 「待っている scan task が完了直後に別の scan に差し替わって commitFold が cache 未確定で走る」競合を防ぐ。
    private var isCommittingFold: Bool = false

    /// 起動時 fold (`PreferencesStore.foldOnLaunch`) 待ちフラグ。
    /// applicationDidFinishLaunching で snapshot し、初回 warmup scan 成功時に消化する。
    /// snapshot にしてあるのは、起動から warmup 完了までの間に環境設定で値を変えられても
    /// 「起動時の意図」を尊重するため (live read だと race して意図しない fold が走る)。
    private var pendingFoldOnLaunch: Bool = false

    /// `openOnHover` 有効時のみ statusItem.button に貼る tracking area。
    /// 設定 OFF では貼らないので、ホバー経路のコストは完全にゼロ (audit-2026-07/10)。
    private var hoverTrackingArea: NSTrackingArea?
    /// hover intent (開く側 250ms) の遅延タスク。mouseExited でキャンセルされる。
    private var hoverOpenWork: DispatchWorkItem?
    /// close grace (閉じる側 500ms) の遅延タスク。ポインタが popover / button 上にあれば close を見送る。
    private var hoverCloseWork: DispatchWorkItem?
    /// 現在の popover がホバー起点で開いたか。クリック起点なら hover 由来の自動 close を発火させない。
    private var popoverOpenedByHover: Bool = false

    /// 環境設定ウィンドウ。右クリックメニュー「環境設定…」から開かれた際に 1 インスタンスのみ生成し、
    /// 以降は再 show するだけ。閉じても release されないので state も保持される (`isReleasedWhenClosed = false`)。
    private var preferencesWindowController: PreferencesWindowController?

    /// popover を開いている間だけ生きる、他アプリでのマウス押下監視。
    /// `popover.behavior = .applicationDefined` にしているため自動 close は走らない。
    /// 外クリックでの close は本 monitor が担当する（NSDraggingSession 後も transient 動作が
    /// 壊れない、というのが手動制御を選んだ理由）。
    private var outsideClickMonitor: Any?

    /// 縦線画像の幅。length 0 では画像が描かれなかった (macOS 27.2.1 で 2026-11-26 目視) ので、これより短くしない。
    private static let expandedSeparatorLength: CGFloat = 6
    /// status item の window は length + 16pt になる (macOS 27.2.1 で 2026-11-26 実測、length 8 → 24 / 100 → 116)。
    private static let statusItemChrome: CGFloat = 16
    private static let collapseMargin: CGFloat = 40

    /// 1 本で画面幅ぶん伸ばさないのは、macOS 27 が window 幅が画面幅の半分に届いた status item を
    /// レイアウトから外し、何も押し出さなくなるため (macOS 27.2.1、3008pt 画面で window 1496pt は配置・
    /// 1516pt は除外、2026-11-26 実測。測ったのはこの 1 画面のみ)。
    /// 半分未満の 2 本で分担し、合計でほぼ画面幅を押し出す。画面は separator が今いる画面を使う
    /// (status item はアクティブな画面のメニューバーへ移る)。
    private var collapsedLengthPerItem: CGFloat {
        let width = separatorItem.button?.window?.screen?.frame.width
            ?? NSScreen.main?.frame.width
            ?? 1728
        return max(200, (width / 2).rounded(.down) - Self.statusItemChrome - Self.collapseMargin)
    }

    var isFolded: Bool {
        separatorItem.length > Self.expandedSeparatorLength
    }

    /// 蔵アイコン用 SF Symbol の cache。設定変更時に `rebuildIconCache()` で再生成する。
    /// fold/expand 時 (高頻度) は cache を read するだけ、symbol 変更時 (低頻度) のみ build しなおす。
    private var expandedIcon: NSImage?
    private var foldedIcon: NSImage?
    /// 現在 cache 中の symbol。設定変更通知時に同じ symbol なら再 build を skip する判定に使う。
    private var lastBuiltSymbol: KuraSymbol?

    /// FoldController 実装。cache 不完全な項目クリック時の選択的自動展開で使われる。
    func expandIfFolded() {
        if isFolded {
            setFolded(false)
        }
    }

    /// 折りたたみ length 変更の単一 entry point。2 本の length 変更と蔵アイコン更新の
    /// 不変条件 (length が変わったら fold 状態判定が変わるので icon も追従) を 1 箇所に集約する。
    private func setFolded(_ folded: Bool) {
        let length = folded ? collapsedLengthPerItem : Self.expandedSeparatorLength
        separatorItem.length = length
        extenderItem.length = length
        updateStatusIcon()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.app.info("launch: AXIsProcessTrusted=\(AccessibilityPermission.requestIfNeeded())")
        pendingFoldOnLaunch = PreferencesStore.foldOnLaunch
        rebuildIconCache()
        setupStatusItem()
        setupSeparatorItems()
        // 蔵アイコンの初期描画は両 setup 完了後に呼ぶ。
        // `updateStatusIcon` は `isFolded` → `separatorItem.length` を参照するため、
        // `setupStatusItem` 内で呼ぶと separatorItem (IUO) がまだ nil でクラッシュする。
        updateStatusIcon()
        setupPopover()
        setupHotKey()
        updateHoverTracking()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesDidChange),
            name: .kuraPreferencesDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHotKeyRegistrationRetryRequested),
            name: .kuraHotKeyRegistrationRetryRequested,
            object: nil
        )
        // NSWorkspace.didActivateApplicationNotification (他アプリ activate) は「popover 表示中に
        // Cmd+Tab 等でフォーカスが移ったら閉じる」目的でしか使わないため、popover ライフサイクル
        // (`startPopoverDismissMonitors` / `stopPopoverDismissMonitors`) に閉じ込めて登録する。
        // アイドル時 (popover 閉) のコールバック発火をゼロにする狙い (ARCHITECTURE.md の
        // 「アイドル CPU = 0%」の設計思想との整合)。
        // TCC のアクセシビリティ設定変更で post される分散通知。warmup scan (0.1/2/5/10s) を
        // 過ぎてから権限を許可したユーザーでも、popover を開かずに scan / foldOnLaunch 消化が
        // 走るようにする (イベント駆動、ポーリングなし)。
        // 非公開通知名だが Sonoma 時点で広く利用実績あり。将来の macOS で廃止されても
        // warmup 4 回 + popover 開時 scan のフォールバックがあるため機能欠損にはならず、
        // fail-safe 側に倒れる前提で採用する。受信側の詳細 (他アプリのノイズ、
        // isTrusted 反映遅延、MainActor 隔離) は handleAccessibilityAPIChanged 側の doc 参照。
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleAccessibilityAPIChanged),
            name: NSNotification.Name("com.apple.accessibility.api"),
            object: nil
        )
        // warmup scan を複数タイミングで kick。
        // AccessibilityPermission プロンプトに対応するため、ユーザーが許可するであろう
        // 時間帯に複数回試す。認可済み scan が一度成功したら以降はスキップ。
        // 初回 0.1s は権限許可済みユーザーの起動時 fold (foldOnLaunch) のラグ縮減用。
        // 既起動アプリの NSStatusItem は applicationDidFinishLaunching の時点で
        // 大半が AX 列挙可能、未完了分は 2/5/10s リトライで救う。
        for delay in [0.1, 2.0, 5.0, 10.0] as [Double] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, !self.didCompleteAuthorizedScan else { return }
                self.startScan()
            }
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "kura.main"
        statusItem.isVisible = true
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // image / imagePosition は updateStatusIcon() が責任を持つ。
        // updateStatusIcon() 自体は applicationDidFinishLaunching で setupSeparatorItems 後に呼ぶ。
    }

    /// 蔵アイコン用 SF Symbol を現在の `PreferencesStore.symbol` から build して cache に積む。
    /// 起動時 (`applicationDidFinishLaunching`) と設定変更時 (`handlePreferencesDidChange`) に呼ぶ。
    /// fold/expand 自体は高頻度に走るため、`updateStatusIcon()` 内では cache を read するだけ。
    /// 同じ symbol で既に build 済みなら何もせず skip（foldOnLaunch / launchAtLogin 変更時の
    /// 無駄な NSImage 再生成を抑止）。
    /// SF Symbol が両方 load 失敗した場合は `lastBuiltSymbol` を update せず、
    /// 後の設定変更通知で再試行可能な状態に保つ（フォールバック状態に永続的に閉じ込められないため）。
    private func rebuildIconCache() {
        let symbol = PreferencesStore.symbol
        guard symbol != lastBuiltSymbol else { return }
        let expanded = Self.makeKuraIcon(systemName: symbol.expandedSymbolName, description: "蔵 (展開中)")
        let folded   = Self.makeKuraIcon(systemName: symbol.foldedSymbolName,   description: "蔵 (折りたたみ中)")
        expandedIcon = expanded
        foldedIcon   = folded
        if expanded != nil || folded != nil {
            lastBuiltSymbol = symbol
        }
    }

    private static func makeKuraIcon(systemName: String, description: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        let image = NSImage(systemSymbolName: systemName, accessibilityDescription: description)?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    /// 蔵アイコンを現在の fold 状態に合わせて差し替える。
    /// 折りたたみ中: `.fill` バリアント（中に格納されている／閉じた印象）
    /// 展開中:       `.fill` なし（開いている／覗ける印象）
    /// 具体的な symbol は `PreferencesStore.symbol` で決まる（v0.7 環境設定 UI で選択可能）。
    /// `separatorItem.length` を変更した**後**に呼ぶこと（`isFolded` は length で判定するため）。
    /// SF Symbol load 失敗時は「蔵」テキストにフォールバック（最低限の視認性を保つ）。
    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        if let icon = isFolded ? foldedIcon : expandedIcon {
            button.imagePosition = .imageOnly
            button.image = icon
        } else {
            Log.app.warning("updateStatusIcon: SF Symbol unavailable — fallback to text")
            button.image = nil
            button.imagePosition = .noImage
            button.title = "蔵"
            button.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        }
    }

    /// UI 層 (recorder.onChange / resetHotKey) が同キー再録音経路で post する専用通知の subscriber。
    /// setter は同値なら post を skip する流儀のため、明示的な retry 要求を分けて届ける。
    /// `HotKeyManager.retryIfFailed` は成功中なら no-op、失敗中のみ register を再試行する。
    @objc private func handleHotKeyRegistrationRetryRequested() {
        hotKeyManager?.retryIfFailed()
    }

    @objc private func handlePreferencesDidChange() {
        rebuildIconCache()
        // フォールバック状態 (SF Symbol load 失敗) から復帰できるよう、symbol 不変でも updateStatusIcon を呼ぶ。
        // updateStatusIcon は cache を read するだけなので低コスト。
        updateStatusIcon()
        // ホットキー再登録。差分判定は HotKeyManager.update 内部で行うので、無関係な通知 (symbol 変更等) でも安全に no-op。
        let hotKey = PreferencesStore.hotKey
        hotKeyManager?.update(keyCode: hotKey.keyCode, modifiers: hotKey.modifiers)
        // 除外リスト変更時に popover の表示を再フィルタで更新する (scan は走らせない)。
        // 通常は環境設定がフォアグラウンドで popover は閉じているが、開いていれば即時反映する。
        // 他キー (symbol/foldOnLaunch/launchAtLogin/hotKey) からも通知が飛ぶが filter のみで idempotent。
        // folded 中でも安全: setTargets は folded 時に cache を温存し表示だけ差し替える
        // (KuraViewController.setTargets の folded 分岐、および applyScanResult 側の
        // !isFolded guard「folded 中の scan 結果は信用できない」とは独立の判断)。
        recomputeVisibleApps()
        if popover.isShown, let vc = popover.contentViewController as? KuraViewController {
            vc.setTargets(visibleApps)
        }
        // openOnHover のトグルを即時反映する (再起動不要)。tracking area の付け外しは idempotent。
        updateHoverTracking()
    }

    /// 起動時 fold (`pendingFoldOnLaunch` snapshot) を、初回 warmup scan 成功直後に消化する。
    /// 呼び出し側 (`applyScanResult`) が「初回 true 遷移時のみ」呼ぶことを保証する。
    /// - セパレータが蔵の左にないと折りたためないため、その場合は静かに諦める（次回起動でリトライ）。
    /// - 既に手動展開／折りたたみ中なら何もしない（ユーザー操作を優先）。
    /// - performToggleFold(silent:) 経由: detail scan 失敗時に alert を出さない (起動直後の modal を回避)。
    private func consumeFoldOnLaunchIfNeeded() {
        guard pendingFoldOnLaunch else { return }
        pendingFoldOnLaunch = false
        guard !isFolded, isFoldLayoutReady else {
            Log.fold.info("foldOnLaunch skipped (folded=\(self.isFolded) layoutReady=\(self.isFoldLayoutReady))")
            return
        }
        performToggleFold(silent: true)
    }

    /// 2 本目 (`kura.extender`) は、新しく作った item も isVisible で再表示した item も separator の隣に来る保証がない
    /// (macOS 27.2.1 で 2026-11-26 実測: 再表示した item は元の位置ではなく列の左端に戻り、
    /// Preferred Position を書いてから作っても指定位置に出なかった) ため、折りたたみ時だけ作るのではなく常駐させ、
    /// 隣へはユーザーに ⌘+ドラッグで並べてもらう。
    private func setupSeparatorItems() {
        separatorItem = makeSeparatorItem(autosaveName: "kura.separator")
        extenderItem = makeSeparatorItem(autosaveName: "kura.extender")
        for window in [separatorItem.button?.window, extenderItem.button?.window].compactMap({ $0 }) {
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleScreenParametersChanged), name: NSWindow.didChangeScreenNotification, object: window
            )
        }
    }

    private func makeSeparatorItem(autosaveName: String) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: Self.expandedSeparatorLength)
        item.autosaveName = autosaveName
        item.isVisible = true
        if let button = item.button {
            button.image = Self.separatorImage
            button.imagePosition = .imageOnly
            button.title = ""
        }
        return item
    }

    private static let separatorImage: NSImage = {
        let size = NSSize(width: 6, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        let bar = NSRect(x: 2, y: 1, width: 2, height: 16)
        NSColor.black.setFill()
        bar.fill()
        image.unlockFocus()
        image.isTemplate = true
        return image
    }()

    private var isExtenderAdjacent: Bool {
        guard let sep = separatorItem.button?.window,
              let ext = extenderItem.button?.window,
              sep.screen == ext.screen else {
            return false
        }
        let tolerance: CGFloat = 1
        return abs(ext.frame.maxX - sep.frame.minX) <= tolerance
            || abs(sep.frame.maxX - ext.frame.minX) <= tolerance
    }

    /// 2 本とも蔵の左にあり、互いに隣接していれば折りたためる (2 本の左右は問わない)。
    private var isFoldLayoutReady: Bool {
        guard let mainX = statusItem.button?.window?.frame.minX,
              let sepX = separatorItem.button?.window?.frame.minX,
              let extX = extenderItem.button?.window?.frame.minX else {
            return false
        }
        return sepX < mainX && extX < mainX && isExtenderAdjacent
    }

    @objc private func handleScreenParametersChanged() {
        if isFolded {
            setFolded(true)
        }
    }

    /// TCC アクセシビリティ設定の変更通知。自プロセスへの付与とは限らないので
    /// isTrusted を確認し、未完了なら warmup と同じ経路 (startScan) に流す。
    ///
    /// **必ず `nonisolated` で受けること**: DistributedNotificationCenter の selector 配送は
    /// メインスレッド保証がない。AppDelegate は @MainActor なので、隔離されたままの
    /// @objc メソッドを非メインスレッドから selector 呼び出しされると、Swift 6 の動的隔離
    /// チェック (dispatch assertion) でクラッシュし得る。nonisolated で受けてから
    /// `DispatchQueue.main` + `MainActor.assumeIsolated` で MainActor に戻す
    /// (`HotKeyManager.dispatchHotKeyEvent` の Carbon callback と同じ、このリポジトリの既存パターン)。
    ///
    /// 通知直後は AXIsProcessTrusted() の反映が遅れることがあるため 0.5 秒遅らせる
    /// (main への hop と遅延を asyncAfter 1 回で兼ねる)。
    @objc nonisolated private func handleAccessibilityAPIChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self = self,
                      !self.didCompleteAuthorizedScan,
                      AccessibilityPermission.isTrusted else { return }
                Log.scan.info("accessibility permission granted — kicking scan")
                self.startScan()
            }
        }
    }

    private func setupPopover() {
        popover = NSPopover()
        // 4 列グリッドの幅に合わせる。高さは AppKit が VC の intrinsic size から決める。
        popover.contentSize = NSSize(
            width: KuraViewController.preferredPopoverWidth,
            height: KuraViewController.preferredPopoverHeight
        )
        // `.transient` は内部で NSDraggingSession を回すと壊れるケースがあるため避ける（D&D 後に
        // 他アプリへフォーカスを移しても close が走らなくなる）。手動 close 制御に切り替え:
        //   - 蔵アイコン再クリック → togglePopover で close（既存）
        //   - 外クリック → outsideClickMonitor で close
        //   - 他アプリ activate → handleOtherAppActivated で close
        //   - メニュー項目発火 → onItemActivated で close
        popover.behavior = .applicationDefined
        popover.delegate = self
        let vc = KuraViewController()
        vc.onItemActivated = { [weak self] in
            self?.dismissPopover(reason: "menu item activated")
        }
        vc.onPopoverMouseExited = { [weak self] in
            // ホバー open 時の「popover から離れたら閉じる」検知。
            // クリック起点で開いた popover では popoverOpenedByHover=false なので中で自己 return する。
            self?.scheduleHoverCloseIfNeeded()
        }
        vc.onReorder = { [weak self] orderedBundleIds in
            guard let self = self else { return }
            // 現在 popover に見えていないアプリ（終了中 / 一時的に蔵対象外）の bundleId を失わないよう、
            // 既存の保存順のうち「現在表示中の bundleId に含まれないもの」を末尾に追加して merge する。
            // 不在アプリの絶対位置は保持されない（並び替えの度に末尾へ押し下げられる）が、bundleId は
            // 記憶されるため、再蔵入り時に「未知」扱いではなくユーザー指定順の末尾に並ぶ。
            let existing = AppOrderStore.load()
            let visible = Set(orderedBundleIds)
            let absent = existing.filter { !visible.contains($0) }
            AppOrderStore.save(orderedBundleIds + absent)
            // 次回 setTargets が古い順序を見せないよう、現在の cache も新順序で同期する。
            // scan が並走していても applyScanResult 側で AppOrderStore.load() を読み直すので
            // ここで保存と cache 更新を MainActor 上で原子的に済ませれば順序が逆戻りすることはない。
            self.lastScanResult = AppOrderStore.applied(to: self.lastScanResult)
            self.recomputeVisibleApps()
        }
        vc.foldController = self
        popover.contentViewController = vc
    }

    /// 折りたたみ／展開トグルのグローバルホットキーを登録（デフォルト ⌃⌥⌘K、環境設定で変更可、詳細は ARCHITECTURE.md）。
    /// カスタマイズ時は `handlePreferencesDidChange` で `hotKeyManager.update(keyCode:modifiers:)` を呼ぶ。
    private func setupHotKey() {
        let hotKey = PreferencesStore.hotKey
        hotKeyManager = HotKeyManager(
            keyCode: hotKey.keyCode,
            modifiers: hotKey.modifiers
        ) { [weak self] in
            self?.toggleFold(nil)
        }
    }

    // MARK: - ホバーで popover を開く (openOnHover)
    //
    // 設計方針・UX ルール・非採用案は audit-2026-07/10-hover-popover-feasibility.md と
    // ARCHITECTURE.md「ホバーで popover を開く」節に集約。個別処置の理由は各行のコメントに書く。

    /// `openOnHover` の現在値に応じて button 側と popover root 側の tracking area を張り直す。
    /// 冪等: 現在の enable 状態と一致すれば no-op、変化があれば片方向だけ install / uninstall する。
    /// button 側と popover 側を同一 lifecycle で切り替えることで、OFF 時は popover root の
    /// `mouseExited` 経路も完全に沈黙する (guard 頼みの latent bandaid を残さない)。
    ///
    /// idempotent 化の理由: `handlePreferencesDidChange` は symbol / foldOnLaunch など無関係な
    /// pref 変更でも呼ばれる。openOnHover 不変時に tracking area を remove + add すると、
    /// cursor が button 上に居るケースで次の mouse motion に対して新 tracking area が意図しない
    /// mouseEntered を配送し、hoverOpenWork が予期せず queue されるため。
    ///
    /// OFF 遷移時の state リセット: hover-open 中の popover が開いたままユーザーが openOnHover を
    /// OFF にすると、tracking area は消えるが `popoverOpenedByHover=true` が残る。その後同じ popover
    /// 表示中に再 ON にすると、次の onPopoverMouseExited で stale-true guard が通過して auto-close
    /// が誤発火する。OFF 遷移時に hover 系の pending work + フラグを 0 に戻して「hover-open ではない」
    /// 状態に再基準化する。
    private func updateHoverTracking() {
        let enabled = PreferencesStore.openOnHover
        let currentlyEnabled = (hoverTrackingArea != nil)
        // lazy 判断は setHoverEnabled 内 — call site は無条件で良い。
        (popover.contentViewController as? KuraViewController)?.setHoverEnabled(enabled)
        guard enabled != currentlyEnabled else { return }
        guard let button = statusItem.button else { return }
        if enabled {
            // .inVisibleRect: fold 状態でアイコン (title/image) が変わって button 幅が変化しても追従。
            // owner = self: NSTrackingArea の owner は NSResponder 継承である必要はなく、
            // mouseEntered/mouseExited を実装した NSObject でよい (AppDelegate は @objc 実装)。
            let area = NSTrackingArea(
                rect: .zero,
                options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            button.addTrackingArea(area)
            hoverTrackingArea = area
        } else {
            if let area = hoverTrackingArea {
                button.removeTrackingArea(area)
                hoverTrackingArea = nil
            }
            popoverOpenedByHover = false
            hoverOpenWork?.cancel()
            hoverCloseWork?.cancel()
        }
    }

    /// NSTrackingArea の owner への配送は ObjC selector `mouseEntered:` で行われる。
    /// AppDelegate は NSResponder 継承ではないため、Swift の機械的 selector 生成では
    /// `mouseEntered(with:)` → `mouseEnteredWith:` になり AppKit からのメッセージに応答できない
    /// (NSView 等での override はスーパークラスの selector を継承するので同名でも問題にならない)。
    /// `@objc(mouseEntered:)` で ObjC selector を明示して一致させる。mouseExited も同様。
    @objc(mouseEntered:)
    func mouseEntered(with event: NSEvent) {
        // popover 側から button 上へ戻ってきた場合の close をキャンセル (「戻ったのに閉じる」を防ぐ)。
        hoverCloseWork?.cancel()
        // 過去の pending open を先に cancel してから新規 assign する。
        // AppKit の double mouseEntered edge case (`.inVisibleRect` + tracking area 再 install や
        // button 幅変化) で orphan work item が残らないよう、mouseExited 側の cancel と対称化する。
        hoverOpenWork?.cancel()
        guard !popover.isShown else { return }
        // 通過で開かないための意図遅延。250ms 後に「まだ hover している」なら開く。
        // (mouseExited が来たら cancel されるので「まだ hover している」は自動的に保証される)
        // isCommittingFold はスケジュール時でなく発火時に判定する (250ms の間にコミットが
        // 始まりうる)。コミット待機中の hover open は、setTargets が確定済みメニュー詳細
        // cache をリセットして fold を誤ブロックさせるうえ、fold 操作直後に popover が
        // ぬっと開くのは見た目にも不自然なので、受動トリガーである hover 側だけ抑止する
        // (クリック open は明示操作なので許容し、waitForAllScansAndCheckSuccess の
        // 再スナップショットが並走 setTargets を吸収する)。
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.popover.isShown, !self.isCommittingFold,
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

    @objc(mouseExited:)
    func mouseExited(with event: NSEvent) {
        hoverOpenWork?.cancel()
        scheduleHoverCloseIfNeeded()
    }

    /// ホバー起点で開いた popover の自動 close 予約。500ms 猶予後、
    /// 「ポインタが popover 上にもボタン上にもない」かつ「Kura 内 D&D 中でない」なら閉じる。
    /// クリック起点で開いた popover では `popoverOpenedByHover == false` なので即 return する。
    private func scheduleHoverCloseIfNeeded() {
        guard popover.isShown, popoverOpenedByHover else { return }
        hoverCloseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.popover.isShown, self.popoverOpenedByHover else { return }
            // Kura 内 D&D 中 (popover のアイコン並び替え) と popover 発の NSMenu 追跡中は閉じない。
            // KuraViewController に問い合わせる (以前は NSEvent.pressedMouseButtons を使っていたが、
            // 他アプリの drag もグローバル bitmask で拾ってしまい popover が意図せず居座る問題があった)。
            // メニュー追跡は popover への能動的な関与であり、メニューが popover 枠外へ伸びて
            // mouseExited が発火していても close してはならない (メニューごと消えてしまう)。
            if let vc = self.popover.contentViewController as? KuraViewController,
               vc.isPopoverDragActive || vc.isMenuTrackingActive {
                self.scheduleHoverCloseIfNeeded()   // drag / メニュー追跡終了まで 500ms ごとに再評価
                return
            }
            let mouse = NSEvent.mouseLocation   // スクリーン座標 (左下原点)
            let overPopover = self.popover.contentViewController?.view.window?.frame.contains(mouse) ?? false
            let overButton = self.statusItem.button?.window?.frame.contains(mouse) ?? false
            if !overPopover && !overButton {
                self.dismissPopover(reason: "hover out")
            }
            // popover 上にいる場合は何もしない。popover から離れた時の再スケジュールは
            // KuraViewController の `onPopoverMouseExited` 経由で `scheduleHoverCloseIfNeeded` が再度呼ばれる。
        }
        hoverCloseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// 非同期 scan。折りたたみ中は AX position が画面外で意味がないのでスキップ。
    /// 折りたたみコミット待ち中も新規 scan を抑止して競合を防ぐ。
    /// 完了時に lastScanResult を更新し、ポップオーバーが開いていれば反映する。
    /// 蔵の座標が取れない場合は scan を kick せず、再試行可能な状態を保持する
    /// （フォールバック値で kick すると filter が無効になり、cache を空で上書きしてしまうため）。
    private func startScan() {
        guard !isFolded, !isCommittingFold else { return }
        guard let window = statusItem.button?.window else { return }
        let kuraX = window.frame.minX
        // 蔵が乗っているスクリーンを特定。マルチディスプレイで「別画面の正常な要素」を
        // 誤って蔵対象にしてしまわないよう、scan 側のフィルタで使う。
        // `NSScreen.screens` は呼び出しごとに新しい配列を返すため、スコープ内で 1 度
        // スナップショットを取り、scan 内の一貫性 (画面構成変化の race 回避) も同時に確保する。
        let screens = NSScreen.screens
        let screen = screens.first { $0.frame.intersects(window.frame) }
            ?? NSScreen.main
            ?? screens.first
        guard let kuraScreenFrame = screen?.frame else { return }
        // NSScreen.frame は AppKit 左下原点、kAXPositionAttribute は主画面左上原点 (Y 下向き) なので
        // scan で contains 判定するために AX 座標系へ変換する。
        let mainHeight = (screens.first { $0.frame.origin == .zero } ?? screen!).frame.height
        let kuraScreenFrameInAX = CGRect(
            x: kuraScreenFrame.origin.x,
            y: mainHeight - kuraScreenFrame.origin.y - kuraScreenFrame.height,
            width: kuraScreenFrame.width,
            height: kuraScreenFrame.height
        )
        scanTask?.cancel()
        scanGeneration &+= 1
        let generation = scanGeneration
        scanTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = MenuBarLayoutScanner.scanLeftOfKura(kuraX: kuraX, kuraScreenFrameInAX: kuraScreenFrameInAX)
            await self?.applyScanResult(result, generation: generation)
        }
    }

    private func applyScanResult(_ result: ScanLayoutResult, generation: Int) {
        // 古い scan 完了は無視。Task.cancel() は signal だけで中身は走り切るため、
        // 完了タイミングが入れ替わって新しい結果を上書きするのを防ぐ。
        guard generation == scanGeneration else { return }
        scanTask = nil
        lastLayoutScanResult = result
        let summary: String
        switch result {
        case .unauthorized:
            // 権限なし: 前回キャッシュを保護（空で上書きしない）
            summary = "unauthorized"
        case .cancelled:
            // 途中キャンセル: 結果は信用できないので何もしない
            summary = "cancelled"
        case .items(let apps, let failedBundleIds):
            // 部分成功を許容するマージ戦略:
            //   - 一時失敗 (failedBundleIds) の bundle は前回キャッシュから保持
            //   - ただし同じ bundleId が今回 apps にも入っているケース（同 bundleId 複数プロセス等）は
            //     重複を避けるため成功分を優先し、preserved 側で除外する
            let successBundles = Set(apps.map { $0.bundleIdentifier })
            let preservedFromCache = lastScanResult.filter {
                failedBundleIds.contains($0.bundleIdentifier) && !successBundles.contains($0.bundleIdentifier)
            }
            lastScanResult = AppOrderStore.applied(to: apps + preservedFromCache)
            recomputeVisibleApps()
            // 一時失敗が残っている間は warmup を停止しない（起動直後の AX 不安定状態で
            // キャッシュ未確立のまま打ち切るのを防ぐ）。
            if failedBundleIds.isEmpty {
                let isFirstAuthorizedSuccess = !didCompleteAuthorizedScan
                didCompleteAuthorizedScan = true
                if isFirstAuthorizedSuccess {
                    consumeFoldOnLaunchIfNeeded()
                }
            }
            summary = "items(\(apps.count) failed=\(failedBundleIds.count) preserved=\(preservedFromCache.count))"
        }
        Log.scan.info("applyScanResult result=\(summary, privacy: .public) lastScanResult=\(self.lastScanResult.count)")
        // popover が開いていなくても VC に反映。
        // 次回ポップオーバー表示時に最新 cache が表示され、各 AppNode のメニュー詳細も
        // setTargets 内で事前 scan される（折りたたみ後の AX 制限を避ける目的）。
        if !isFolded, let vc = popover.contentViewController as? KuraViewController {
            vc.setTargets(visibleApps)
        }
        // .items のときだけ post。.unauthorized / .cancelled は lastScanResult が更新されないため、
        // post しても受信側が同じ内容で再描画するだけで無駄。
        if case .items = result {
            NotificationCenter.default.post(
                name: .kuraDidCompleteScan,
                object: nil,
                userInfo: ["apps": lastScanResult]
            )
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        // hover intent 遅延中に click が来た場合、pending hover open が click-close 後に発火する
        // 「phantom reopen」を防ぐため、click 経路の入口で必ず cancel する
        // (showContextMenu と対称、popoverDidClose とも重なるが冗長で害はない)。
        hoverOpenWork?.cancel()
        if popover.isShown {
            if popoverOpenedByHover {
                // hover で開いた popover へのクリックは「閉じる」ではなく「固定 (pin)」に昇格する。
                // audit doc の設計意図「ちょっと見るだけ = hover / 操作したい = クリックで固定」の後半。
                // 以降は click-open と同じ扱い: hover-out で自動 close しない、もう一度クリックで close。
                popoverOpenedByHover = false
                hoverCloseWork?.cancel()
                // クリックは明示操作なのでフォーカスを取ってよい (click-open 経路と同じ)。
                popover.contentViewController?.view.window?.makeKey()
            } else {
                popover.performClose(sender)
            }
        } else {
            // クリック起点なので hover 由来の自動 close を発火させない。
            // (openOnHover OFF なら常に false のまま = 現行挙動と同じ)
            popoverOpenedByHover = false
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            if let vc = popover.contentViewController as? KuraViewController {
                // 折りたたみ中も展開中も visibleApps (除外適用後) を表示。
                vc.setTargets(visibleApps)
                // 展開中だけ裏で scan を更新（ポップオーバー閉じる→開くで最新化）
                // startScan 内部で座標未取得時の guard があるため、ここでは無条件呼び出しでよい。
                if !isFolded {
                    startScan()
                }
            }
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        // popover を開いた状態で右クリックすると、`.applicationDefined` なので自動 close が走らず
        // popover とコンテキストメニューが同時に残り、その先で「折りたたむ」を選ぶと折りたたみ後も
        // popover が居座る。先に明示的に閉じておく。
        dismissPopover(reason: "context menu")
        // メニュー表示直前に pending の hover open を cancel (通過中に右クリックした場合に
        // 直後 hover open が発火してメニューと popover が重なるのを防ぐ)。
        hoverOpenWork?.cancel()

        // メニュー操作（数百 ms ある）の裏で scan を kick。
        // 「ポップオーバーを開かずに折りたたみ」の場合でも、cache 最新化を間に合わせる狙い。
        startScan()

        let menu = NSMenu()

        let foldTitle = isFolded ? "展開する" : "折りたたむ"
        let foldItem = NSMenuItem(title: foldTitle, action: #selector(toggleFold(_:)), keyEquivalent: "")
        foldItem.target = self
        if !isFolded && !isFoldLayoutReady {
            foldItem.isEnabled = false
            foldItem.toolTip = "縦線 2 本を隣同士にして、蔵の左に ⌘+ドラッグしてから使ってください"
        }
        menu.addItem(foldItem)

        menu.addItem(.separator())

        // accessory app は mainMenu を持たないため、⌘, / ⌘Q をグローバルショートカットとして
        // 登録できない。keyEquivalent を表示すると「どこからでも使える」とユーザーを誤誘導するため空に。
        // menu 表示中のキーボード操作は矢印キー + Enter で行える。
        let prefsItem = NSMenuItem(title: "環境設定…", action: #selector(showPreferences(_:)), keyEquivalent: "")
        prefsItem.target = self
        menu.addItem(prefsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Kura を終了", action: #selector(quit(_:)), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.autoenablesItems = false
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    /// ユーザー操作 (右クリックメニュー / ホットキー) からの折りたたみトグル。
    /// 失敗時には alert を出してユーザーに状況を伝える。
    @objc private func toggleFold(_ sender: Any?) {
        performToggleFold(silent: false)
    }

    /// `toggleFold` の本体。`silent: true` を渡すと folded 失敗時の alert を出さない。
    /// 起動時 fold (`consumeFoldOnLaunchIfNeeded`) からは silent で呼ぶ
    /// (ユーザー操作起点ではないため、起動直後に modal alert を出すと UX 不快)。
    private func performToggleFold(silent: Bool) {
        if isFolded {
            setFolded(false)
            return
        }
        guard isFoldLayoutReady else { return }
        guard !isCommittingFold else { return }  // 二重起動防止
        // 初回起動直後・権限直後でまだ一度も scan が走っていなければ、ここで kick してから待つ。
        // （warmup scan を待たずに「折りたたむ」を選んだケースで alert を回避する）
        if scanTask == nil, lastLayoutScanResult == nil {
            startScan()
        }
        // 折りたたみ前に scan を全て完了させる:
        // 1. AppDelegate.scanTask（位置情報スキャン）
        // 2. KuraViewController の各 AppNode のメニュー詳細 scan
        //    Claude のような「メニューが画面外だと AX children を返さない」アプリの cache を
        //    折りたたみ前に確定させる必要がある（折りたたみ後だと AXPress も画面外で空振り）。
        // isCommittingFold = true で新規 scan kick を抑止し、scan task が差し替わる競合を防ぐ。
        isCommittingFold = true
        let foldStart = DispatchTime.now()
        let triggerLabel = silent ? "auto" : "manual"
        Task { @MainActor [weak self] in
            if let task = self?.scanTask {
                _ = await task.value
            }
            let layoutEnd = DispatchTime.now()
            var detailScansOk = true
            if let vc = self?.popover.contentViewController as? KuraViewController {
                detailScansOk = await vc.waitForAllScansAndCheckSuccess()
            }
            let detailEnd = DispatchTime.now()
            guard let self = self else { return }
            self.isCommittingFold = false
            // 最新の layout scan が .items かつ failedBundleIds が空（= 全アプリで scan 成功）の場合のみ
            // folded を許可。部分失敗 (failedBundleIds に bundleId が積まれている) では、その bundle が
            // 初回 scan なら cache 未確立で folded 後に操作不能になるため、ブロック。
            let layoutOk: Bool
            if case .items(_, let failedBundleIds) = self.lastLayoutScanResult {
                layoutOk = failedBundleIds.isEmpty
            } else {
                layoutOk = false
            }
            // 計測ログは success/fail 双方で出す (失敗時の latency も baseline として有用)。
            // ok ラベルで成功/失敗を区別できるよう format に含める。
            let layoutMs = Double(layoutEnd.uptimeNanoseconds - foldStart.uptimeNanoseconds) / 1_000_000
            let detailMs = Double(detailEnd.uptimeNanoseconds - layoutEnd.uptimeNanoseconds) / 1_000_000
            let resultLabel = (layoutOk && detailScansOk) ? "ok" : "blocked"
            // .notice で出す (ディスク persist) — foldTiming は事後 `log show` で
            // 実測傾向を追える必要があるため。info はメモリ滞在のみで再起動や
            // 時間経過で消える (Log.swift のレベル別ポリシー参照)。
            Log.fold.notice("foldTiming \(triggerLabel, privacy: .public) \(resultLabel, privacy: .public) layout=\(layoutMs)ms detail=\(detailMs)ms")
            guard layoutOk, detailScansOk else {
                if !silent {
                    self.showFoldUnavailableAlert(layoutOk: layoutOk, detailOk: detailScansOk)
                }
                return
            }
            self.commitFold()
        }
    }

    private func showFoldUnavailableAlert(layoutOk: Bool, detailOk: Bool) {
        let reason: String
        if !layoutOk {
            reason = "アクセシビリティ権限を許可して、メニューバー走査が成功してから再度お試しください。"
        } else if !detailOk {
            reason = "対象アプリのメニュー走査に失敗しました。少し時間を置いて再度お試しください。"
        } else {
            reason = "折りたたみ前の確認に失敗しました。"
        }
        let alert = NSAlert()
        alert.messageText = "折りたためません"
        alert.informativeText = reason
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if !layoutOk {
            alert.addButton(withTitle: "システム設定を開く")
        }
        let response = alert.runModal()
        if !layoutOk, response == .alertSecondButtonReturn {
            AccessibilityPermission.openSystemSettings()
        }
    }

    private func commitFold() {
        setFolded(true)
        Log.fold.info("commitFold lenPerItem=\(self.separatorItem.length) lastScanResult=\(self.lastScanResult.count)")
    }

    @objc private func showPreferences(_ sender: Any?) {
        if preferencesWindowController == nil {
            preferencesWindowController = PreferencesWindowController()
        }
        // 「対象アプリ」タブが scan 結果から行を構築するため、開く度に snapshot を渡す。
        // ウィンドウ表示中の scan 更新はここでは反映しない (環境設定を閉じて開き直しで最新化)。
        // リアルタイム更新は table の行追加/削除アニメーションが絡んで複雑なので MVP では避ける。
        preferencesWindowController?.setScanResult(lastScanResult)
        preferencesWindowController?.showWindow(nil)
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    // MARK: - 手動 close 制御（NSPopoverDelegate + 外クリック / 他アプリ activate 監視）

    func popoverDidShow(_ notification: Notification) {
        startPopoverDismissMonitors()
    }

    func popoverDidClose(_ notification: Notification) {
        stopPopoverDismissMonitors()
        // hover 経路の pending work を全部止める:
        // - hoverCloseWork: close 猶予タスクが「閉じた後」に発火して余計な dismiss を走らせるのを防ぐ
        // - hoverOpenWork: 250ms 遅延中に別経路で close された場合、遅延 fire で close 済み popover を
        //   resurrect する「phantom reopen」を防ぐ
        // フラグも false に戻して次回開閉の混線を防ぐ。
        hoverOpenWork?.cancel()
        hoverCloseWork?.cancel()
        popoverOpenedByHover = false
    }

    /// popover を閉じるための監視一式 (外クリック global monitor + 他アプリ activate 通知) を
    /// popover 表示中だけ生かす。両者は同じライフサイクルなので付け外しを 1 箇所に集約する。
    /// selector ベースの addObserver は (observer, selector, name) が同一でも重複登録されるため、
    /// monitor の nil 判定を代表として使い、両方まとめて二重登録を防ぐ。
    private func startPopoverDismissMonitors() {
        guard outsideClickMonitor == nil else { return }
        // global monitor は他アプリで発生したマウス押下のみ受け取る（自アプリの popover 内クリックは
        // 通常通り popover の view に届く）。popover 外のどこをクリックしても close するシンプルな挙動。
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissPopover(reason: "outside click")
            }
        }
        // 他アプリへのフォーカス移動 (Cmd+Tab 等、マウス経由でない切替) を拾う。
        // global monitor と同じライフサイクルで付け外しし、アイドル時のコールバック発火を抑制。
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleOtherAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    private func stopPopoverDismissMonitors() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        // removeObserver は登録がない状態でも安全 (no-op)。start と stop の呼び出しが不揃いに
        // なった場合の残留 observer をここで確実にクリアするため無条件で呼ぶ。
        NSWorkspace.shared.notificationCenter.removeObserver(
            self,
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    /// 他アプリへのフォーカス移動で popover を閉じる。global monitor だけだと「Cmd+Tab」など
    /// マウス経由でないアプリ切替を拾えないため併用する。
    @objc private func handleOtherAppActivated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        dismissPopover(reason: "other app activated")
    }

    /// popover を閉じる唯一の入口。外クリック / 他アプリ activate / 将来追加される条件（⎋ キー等）すべてここを通す。
    private func dismissPopover(reason: String) {
        guard popover.isShown else { return }
        Log.ui.debug("dismiss popover: \(reason, privacy: .public)")
        popover.performClose(nil)
    }
}
