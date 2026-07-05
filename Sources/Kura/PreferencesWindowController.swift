import AppKit

/// 環境設定ウィンドウ。独立 NSWindow + NSWindowController で AppDelegate から 1 インスタンスのみ保持する。
/// 値変更は即座に `PreferencesStore` / `AppExclusionStore` に書き戻し、
/// `.kuraPreferencesDidChange` 経由で他箇所が追従する。
/// macOS の System Settings 流の即時反映 UX (Apply ボタンなし)。
///
/// タブ構成:
/// - 「一般」: 蔵アイコン symbol / 起動時 fold / 自動起動
/// - 「対象アプリ」: 蔵対象アプリの除外チェックボックス一覧 (NSTableView)
/// - 「ホットキー」: 折りたたみ／展開トグルのキーカスタマイズ (HotKeyRecorderView)
@MainActor
final class PreferencesWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private var symbolPopUp: NSPopUpButton!
    private var foldOnLaunchCheckbox: NSButton!
    private var openOnHoverCheckbox: NSButton!
    private var launchAtLoginCheckbox: NSButton!
    private var appsTableView: NSTableView!
    private var displayedApps: [DisplayedApp] = []
    /// 一覧の空状態メッセージ。AX 走査前 / 蔵対象アプリがない場合に表示する。
    private var appsEmptyLabel: NSTextField!
    private var hotKeyRecorder: HotKeyRecorderView!
    /// ホットキー登録失敗の警告ラベル。HotKeyManager から
    /// `.kuraHotKeyRegistrationFailed` を受けた時に表示し、次にユーザーが
    /// キー録音 or 「デフォルトに戻す」した時、およびウィンドウ再表示 (showWindow) 時に隠す。
    private var hotKeyWarningLabel: NSTextField!
    /// 起動していない除外アプリの icon を background で逆引きする Task。
    /// setScanResult が連続して呼ばれた際に前回をキャンセルする (#15)。
    private var lazyIconTask: Task<Void, Never>?

    convenience init() {
        // `.miniaturizable` を含めない: accessory app は Dock アイコンを持たないため、
        // 一度 minimize すると window を復帰させる経路 (Dock クリック等) がなく詰むため。
        // 「対象アプリ」タブの NSTableView が入るため、foundation 期より広く取る (480x340)。
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Kura 環境設定"
        // accessory app では window close で release されると AppDelegate の参照が dangle するため明示的に抑止。
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)
        buildContent()
        // showWindow を経由しない経路 (NSWindow restoration 等) でも UI が初期値で残らないよう、
        // ここでも初期値を流し込む。showWindow も冒頭で reloadFromStore を呼ぶが idempotent。
        reloadFromStore()
        // `.kuraPreferencesDidChange` は購読しない: 現状 AppExclusionStore.setExcluded を
        // 呼ぶ writer は onCheckChanged 経路のみで、その場で updateRowExclusion が差分 reload
        // する。将来 URL handler / リセットボタン等の外部 writer が増えた場合は、ここで
        // 再購読して全件再計算経路を復活させる必要がある (table は古いまま固定されてしまうため)。
        // AppDelegate の scan 完了通知を購読。warmup scan (0.1/2/5/10s) 完了前にウィンドウを
        // 開かれて「対象アプリ」タブが空表示で固定される問題 (#13) を解消するため、scan が
        // 確定したタイミングで該当タブを最新化する。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScanCompleted(_:)),
            name: .kuraDidCompleteScan,
            object: nil
        )
        // HotKeyManager が登録失敗を post した時に「ホットキー」タブへ警告を表示する。
        // ウィンドウを閉じている間の post も届くが、handleHotKeyRegistrationFailed 側で
        // window?.isVisible ガードして beep / warning 更新を skip する
        // (見えていない UI に対する副作用と唐突な beep を避ける)。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHotKeyRegistrationFailed(_:)),
            name: .kuraHotKeyRegistrationFailed,
            object: nil
        )
        // controller は window close で release されない (`isReleasedWhenClosed = false`) ため
        // deinit ではなく willClose で lazyIconTask を畳む: 閉じた後に icon を取得しても
        // 反映先 (table) が見えていないので無駄な disk I/O / actor hop だけが残るのを防ぐ。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        // lazyIconTask の cancel は handleWindowWillClose が担当する。
        // controller は AppDelegate に保持され `isReleasedWhenClosed = false` のため、
        // deinit はプロセス終了時にしか fire せず、ここで cancel しても観察可能な効果がない。
    }

    private func buildContent() {
        // NSWindow(contentRect:...) で生成した window の contentView は AppKit が必ず作るため
        // force unwrap で OK。defensive な guard は IUO 未代入による後続クラッシュを隠してしまう。
        let contentView = window!.contentView!

        let tabView = NSTabView()
        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.tabViewType = .topTabsBezelBorder

        let generalItem = NSTabViewItem(identifier: "general")
        generalItem.label = "一般"
        generalItem.view = buildGeneralTab()
        tabView.addTabViewItem(generalItem)

        let appsItem = NSTabViewItem(identifier: "apps")
        appsItem.label = "対象アプリ"
        appsItem.view = buildAppsTab()
        tabView.addTabViewItem(appsItem)

        let hotKeyItem = NSTabViewItem(identifier: "hotkey")
        hotKeyItem.label = "ホットキー"
        hotKeyItem.view = buildHotKeyTab()
        tabView.addTabViewItem(hotKeyItem)

        contentView.addSubview(tabView)
        NSLayoutConstraint.activate([
            tabView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            tabView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            tabView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            tabView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12)
        ])
    }

    private func buildGeneralTab() -> NSView {
        let symbolLabel = NSTextField(labelWithString: "蔵アイコン:")

        let popUp = NSPopUpButton()
        // addItem(withTitle:) は重複タイトルがあると既存項目を再利用するため、representedObject を
        // lastItem? に置く方式だと将来 displayName が衝突したときに silent footgun を生む。
        // NSMenuItem を直接生成して menu に add することで重複を許容する。
        for symbol in KuraSymbol.allCases {
            let item = NSMenuItem(title: symbol.displayName, action: nil, keyEquivalent: "")
            item.representedObject = symbol
            popUp.menu?.addItem(item)
        }
        popUp.target = self
        popUp.action = #selector(symbolChanged(_:))
        self.symbolPopUp = popUp

        let symbolRow = NSStackView(views: [symbolLabel, popUp])
        symbolRow.orientation = .horizontal
        symbolRow.spacing = 8
        symbolRow.alignment = .firstBaseline

        let foldCheckbox = NSButton(checkboxWithTitle: "起動時に折りたたんでおく",
                                    target: self,
                                    action: #selector(foldOnLaunchChanged(_:)))
        self.foldOnLaunchCheckbox = foldCheckbox

        let hoverCheckbox = NSButton(checkboxWithTitle: "アイコンにポインタを乗せたときにポップオーバーを開く",
                                     target: self,
                                     action: #selector(openOnHoverChanged(_:)))
        self.openOnHoverCheckbox = hoverCheckbox

        let launchCheckbox = NSButton(checkboxWithTitle: "Mac 起動時に Kura を自動で起動する",
                                      target: self,
                                      action: #selector(launchAtLoginChanged(_:)))
        self.launchAtLoginCheckbox = launchCheckbox

        let stack = NSStackView(views: [symbolRow, foldCheckbox, hoverCheckbox, launchCheckbox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -16)
        ])
        return container
    }

    private func buildAppsTab() -> NSView {
        let description = NSTextField(wrappingLabelWithString:
            "Kura のポップオーバーに表示するアプリを選んでください。チェックを外したアプリは Kura の管理対象から外れます。")
        description.font = .systemFont(ofSize: 11)
        description.textColor = .secondaryLabelColor

        let scrollView = NSScrollView()
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let tableView = NSTableView()
        // 単一カラム + AppRowView を採用。複数カラム + 個別 cell view にすると view 再利用が
        // 列ごとに分散し、チェックボックスの target/action 接続を毎回張り直す必要が増えるため
        // 1 行 1 view にして「chcekbox/icon/name の関係」を AppRowView に閉じ込める。
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("AppRow"))
        column.title = ""
        column.resizingMask = .autoresizingMask
        column.minWidth = 200
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 28
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        // チェックボックスが行内にあるので行選択ハイライトは不要 (二重に「選択」状態が見えると混乱)。
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        self.appsTableView = tableView

        scrollView.documentView = tableView

        let emptyLabel = NSTextField(wrappingLabelWithString:
            "蔵対象のアプリがまだ見つかっていません。\nメニューバー走査が完了するまで少しお待ちください。")
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        self.appsEmptyLabel = emptyLabel

        // emptyLabel を scrollView 上にオーバーレイする (NSStackView の中だとサイズが切り詰められるため
        // scrollView と兄弟関係にして同じ frame に重ねる)。
        let container = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        description.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(description)
        container.addSubview(scrollView)
        container.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            description.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            description.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            description.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),

            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            scrollView.topAnchor.constraint(equalTo: description.bottomAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -32)
        ])
        return container
    }

    private func buildHotKeyTab() -> NSView {
        let description = NSTextField(wrappingLabelWithString:
            "蔵の折りたたみ／展開を切り替えるグローバルショートカット。\nフィールドをクリックしてから、Control / Option / Shift / Command と組み合わせたキーを押してください。")
        description.font = .systemFont(ofSize: 11)
        description.textColor = .secondaryLabelColor

        let label = NSTextField(labelWithString: "折りたたみ／展開:")

        let recorder = HotKeyRecorderView(hotKey: PreferencesStore.hotKey)
        recorder.onChange = { [weak self] newHotKey in
            // 録音確定 → 登録試行の前に警告を消す。
            // 登録が再失敗すれば handleHotKeyRegistrationFailed が再表示する = 正しい状態収束。
            // 成功すれば消えたままで正しい状態のまま。
            self?.hotKeyWarningLabel.isHidden = true
            // 値変更あり → setter が post して update 経路で register 試行。
            // 同値 (登録失敗中の同キー再録音) → setter は skip なので明示 retry を要求。
            // 分岐することで「失敗時に beep が 2 回鳴る」二重試行を防ぐ。
            let wasSameKey = PreferencesStore.hotKey == newHotKey
            PreferencesStore.hotKey = newHotKey
            if wasSameKey {
                PreferencesStore.requestHotKeyRegistrationRetry()
            }
        }
        self.hotKeyRecorder = recorder

        let row = NSStackView(views: [label, recorder])
        row.orientation = .horizontal
        row.spacing = 8
        row.alignment = .centerY

        // ホットキー登録失敗時の警告。HotKeyManager からの通知で isHidden = false に切り替える。
        // 文言は具体的なキー名を出さない (userInfo に keyCode/modifiers はあるが、
        // 表示用の "⌘F1" などへの変換は HotKeyRecorderView 側に閉じている)。
        let warning = NSTextField(wrappingLabelWithString:
            "⚠ このキーを OS に登録できませんでした。別の組み合わせを試してください。")
        warning.font = .systemFont(ofSize: 11)
        warning.textColor = .systemOrange
        warning.isHidden = true
        self.hotKeyWarningLabel = warning

        let resetButton = NSButton(title: "デフォルトに戻す (⌃⌥⌘K)",
                                   target: self,
                                   action: #selector(resetHotKey(_:)))
        resetButton.bezelStyle = .rounded

        let stack = NSStackView(views: [row, warning, resetButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        description.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(description)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            description.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            description.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            description.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),

            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: description.bottomAnchor, constant: 16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -16)
        ])
        return container
    }

    /// 「対象アプリ」タブのデータソース。AppDelegate から showPreferences 時に注入される。
    /// 表示行 = 「現在 scan で見えているアプリ」+「除外済みだが scan に出ていない bundleId」の union。
    /// 後者を含めることで、起動していない除外アプリも一覧に表示でき、除外解除が可能になる。
    func setScanResult(_ apps: [StatusBarApp]) {
        let built = buildDisplayedApps(scanResult: apps)
        displayedApps = built.rows
        reloadAppsTable()
        fetchLazyIcons(for: built.lazyBundles)
    }

    private func reloadAppsTable() {
        guard let tableView = appsTableView else { return }
        tableView.reloadData()
        appsEmptyLabel.isHidden = !displayedApps.isEmpty
    }

    /// 表示行と「placeholder で出した bundleId」(後追いで lookupInfo する対象) をまとめて返す。
    /// 両者を分離して返すことで、caller は再度 displayedApps を走査して icon==nil 行を抽出する
    /// 必要がなくなる (#15 の lazy fetch ステップで重複 pass を避ける)。
    private func buildDisplayedApps(scanResult: [StatusBarApp]) -> (rows: [DisplayedApp], lazyBundles: [String]) {
        // excluded を mutable な「未消費」集合として扱い、scan で見つけたものから順に remove する。
        // - remove の戻り値 (削除された element / nil) で「除外対象だったか」を bool 化して isExcluded に詰める
        // - ループ後に残った要素 = 「除外済みだが scan に出ていない bundleId」= 末尾補完対象
        // これにより seen Set + 2 度の Set 走査 (subtracting) を避ける。
        var unseenExcluded = AppExclusionStore.load()
        var rows: [DisplayedApp] = []
        rows.reserveCapacity(scanResult.count + unseenExcluded.count)
        for app in scanResult {
            let wasExcluded = unseenExcluded.remove(app.bundleIdentifier) != nil
            rows.append(DisplayedApp(
                bundleId: app.bundleIdentifier,
                name: app.name,
                icon: app.icon,
                isExcluded: wasExcluded
            ))
        }
        // 残った unseenExcluded = アプリが起動していない or 蔵より右にいて scan 対象外、等。
        // 並び順を安定させるため sorted する (Set の列挙順は非決定的)。
        // ここでは lookupInfo を呼ばず placeholder (icon=nil, name=bundleId) を即時返す:
        // lookupInfo は内部で NSWorkspace.urlForApplication / icon(forFile:) /
        // FileManager.displayName(atPath:) を呼び disk I/O を起こすため、除外リストが育った
        // ユーザーで MainActor が jank する (#15)。
        // 実値は setScanResult 末尾で kick する fetchLazyIcons で background Task が逆引きし、
        // 行を差分 reload する。
        let lazyBundles = unseenExcluded.sorted()
        for bundleId in lazyBundles {
            rows.append(DisplayedApp(
                bundleId: bundleId,
                name: bundleId,
                icon: nil,
                isExcluded: true
            ))
        }
        return (rows, lazyBundles)
    }

    /// 指定 bundleId 群の icon/name を background で逆引きし、取得できた行を差分 reload する。
    /// 連続 setScanResult (warmup 中の handleScanCompleted 複数回など) では前回 Task を
    /// cancel して新 Task を kick する。
    private func fetchLazyIcons(for bundleIds: [String]) {
        lazyIconTask?.cancel()
        guard !bundleIds.isEmpty else { return }
        lazyIconTask = Task.detached(priority: .userInitiated) { [weak self] in
            for bundleId in bundleIds {
                if Task.isCancelled { return }
                // background スレッドで lookupInfo を呼んで NSCache を温める
                // (戻り値の NSImage は MainActor 側で再 lookup して取り直すため捨てる)。
                _ = StatusBarApp.lookupInfo(bundleId: bundleId)
                await self?.applyLazyIcon(bundleId: bundleId)
            }
        }
    }

    /// background fetch で温まった NSCache から MainActor 上で再 lookup (cache hit) し、
    /// 対象行の icon/name を差分 reload する。NSImage の Sendable を跨がせないために
    /// lookupInfo を 2 度呼ぶ (2 度目は cache hit で軽量)。
    private func applyLazyIcon(bundleId: String) {
        let info = StatusBarApp.lookupInfo(bundleId: bundleId)
        mutateDisplayedApp(bundleId: bundleId) { $0.with(name: info.name, icon: info.icon) }
    }

    /// ウィンドウ表示直前に store の最新値で UI を同期する。
    /// `.kuraPreferencesDidChange` 経由で他ウィンドウから変更される想定は今のところないが、
    /// SMAppService の状態がシステム側で変わる (ユーザーがシステム設定で外す等) ケースに備える。
    private func reloadFromStore() {
        let idx = symbolPopUp.indexOfItem(withRepresentedObject: PreferencesStore.symbol)
        if idx >= 0 {
            symbolPopUp.selectItem(at: idx)
        }
        foldOnLaunchCheckbox.state = PreferencesStore.foldOnLaunch ? .on : .off
        openOnHoverCheckbox.state = PreferencesStore.openOnHover ? .on : .off
        launchAtLoginCheckbox.state = PreferencesStore.launchAtLogin ? .on : .off
        // hotKey は recorder の onChange 経路では recorder 側で先に self.hotKey が更新されているが、
        // 「デフォルトに戻す」ボタン経由や外部からの変更でも UI を真値に追従させる。
        // ただし録音中は recorder のローカル状態を尊重する (ここで上書きすると入力中の hotKey 候補が消える)。
        // 録音終了 (resignFirstResponder) は recorder 側で自動的に走るので別経路で同期される。
        if let recorder = hotKeyRecorder, !recorder.isRecording {
            recorder.hotKey = PreferencesStore.hotKey
        }
        // hotKeyWarningLabel の状態は登録試行フロー (recorder.onChange / resetHotKey) と
        // 失敗通知で管理する。ここで isHidden を触ると resetHotKey → 失敗通知 →
        // reloadFromStore の順で警告が即消える。ウィンドウ再表示時のリセットは showWindow が担当。
    }

    /// 単一行の除外状態を差分更新する。`onCheckChanged` callback が直接呼び出す経路で、
    /// 全件 map + reloadData の代わりに対象行のみ差分 reload する。
    /// `displayedApps[row]` を真値で更新しないと cell view 再利用 (スクロール後の再描画) で
    /// 古い isExcluded が読まれる。
    private func updateRowExclusion(bundleId: String, isExcluded: Bool) {
        mutateDisplayedApp(bundleId: bundleId) { $0.with(isExcluded: isExcluded) }
    }

    /// `displayedApps` の単一行を bundleId で探して `transform` で置き換え、その行だけ差分 reload する。
    /// `updateRowExclusion` (除外切替) と `applyLazyIcon` (background fetch 完了) の
    /// 共通骨格を集約する: 行探索 → 行置換 → reloadData(forRowIndexes:) の 3 ステップ。
    private func mutateDisplayedApp(bundleId: String, transform: (DisplayedApp) -> DisplayedApp) {
        guard let row = displayedApps.firstIndex(where: { $0.bundleId == bundleId }) else { return }
        displayedApps[row] = transform(displayedApps[row])
        appsTableView?.reloadData(
            forRowIndexes: IndexSet(integer: row),
            columnIndexes: IndexSet(integer: 0)
        )
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        lazyIconTask?.cancel()
    }

    @objc private func handleScanCompleted(_ notification: Notification) {
        // ウィンドウが見えていない間は再注入を skip。再表示時は showPreferences → setScanResult で
        // 最新値が流れるため、見えていない間に reload しても観察可能な効果がなく cost のみ発生する。
        guard window?.isVisible == true,
              let apps = notification.userInfo?["apps"] as? [StatusBarApp] else { return }
        setScanResult(apps)
    }

    /// 登録失敗通知を受けて警告ラベルを表示する。
    /// ウィンドウが見えていない間は隠れた UI 更新と唐突な beep のみが残るので早期 return する。
    /// 再表示時 (showWindow) は isHidden = true でリセットするため、window 非表示中の失敗は
    /// 「次に開いたときに真っさらな状態」となり、handleScanCompleted と同じ流儀に揃う。
    @objc private func handleHotKeyRegistrationFailed(_ notification: Notification) {
        guard window?.isVisible == true else { return }
        hotKeyWarningLabel.isHidden = false
        NSSound.beep()
    }

    @objc private func symbolChanged(_ sender: NSPopUpButton) {
        guard let symbol = sender.selectedItem?.representedObject as? KuraSymbol else { return }
        PreferencesStore.symbol = symbol
    }

    @objc private func foldOnLaunchChanged(_ sender: NSButton) {
        PreferencesStore.foldOnLaunch = (sender.state == .on)
    }

    @objc private func openOnHoverChanged(_ sender: NSButton) {
        PreferencesStore.openOnHover = (sender.state == .on)
    }

    @objc private func launchAtLoginChanged(_ sender: NSButton) {
        PreferencesStore.launchAtLogin = (sender.state == .on)
        // SMAppService.register/unregister が失敗してもチェックボックスの見た目が先に変わってしまうため、
        // store の真値で UI を全部再同期する (失敗時はチェックが元に戻る)。
        reloadFromStore()
    }

    @objc private func resetHotKey(_ sender: NSButton) {
        // 録音中に押されたら明示的に録音を終了させる (focus を外して resignFirstResponder で isRecording=false)。
        // これがないと reloadFromStore の「録音中は recorder.hotKey を更新しない」ガードと組み合わさって
        // UI が「キーを押してください…」のまま固まり、新しい既定値が反映されない。
        if hotKeyRecorder?.isRecording == true {
            window?.makeFirstResponder(nil)
        }
        // recorder.onChange と同じく、登録試行前に警告を消す。default キーの再登録も
        // 失敗すれば handleHotKeyRegistrationFailed が再表示する。
        hotKeyWarningLabel.isHidden = true
        // 既定値が現在値と異なる → setter が post して update 経路で register 試行。
        // 同値 (起動時 default 登録失敗状態からの reset ボタン救済経路) → 明示 retry を要求。
        // recorder.onChange と同じ分岐で二重試行を防ぐ。
        let wasSameKey = PreferencesStore.hotKey == .default
        PreferencesStore.hotKey = .default
        if wasSameKey {
            PreferencesStore.requestHotKeyRegistrationRetry()
        }
        reloadFromStore()
    }

    override func showWindow(_ sender: Any?) {
        reloadFromStore()
        // ウィンドウ再表示のタイミングで警告をリセット。閉じている間に届いた通知の残留を消す。
        hotKeyWarningLabel.isHidden = true
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        // accessory app は通常 inactive なので、設定ウィンドウを開くときだけ前面に出す。
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        displayedApps.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("AppRowCell")
        let view: AppRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? AppRowView {
            view = reused
        } else {
            view = AppRowView()
            view.identifier = identifier
        }
        // configure 内で bundleId / 状態を更新するため、callback も毎回張り直す
        // (cell view 再利用で違う行に流用されるため、closure 内の bundleId が古いままにならないように)。
        view.onCheckChanged = { [weak self] bundleId, isChecked in
            // チェック ON = 蔵に入れる = excluded false
            // チェック OFF = 蔵に入れない = excluded true
            let isExcluded = !isChecked
            AppExclusionStore.setExcluded(bundleId, excluded: isExcluded)
            self?.updateRowExclusion(bundleId: bundleId, isExcluded: isExcluded)
        }
        view.configure(with: displayedApps[row])
        return view
    }
}

/// 「対象アプリ」タブの 1 行分。bundleId と表示用メタデータ + 現在の除外状態。
private struct DisplayedApp {
    let bundleId: String
    let name: String
    let icon: NSImage?
    let isExcluded: Bool

    /// background fetch で確定した (name, icon) で差し替えた copy を返す。
    func with(name: String, icon: NSImage?) -> DisplayedApp {
        DisplayedApp(bundleId: bundleId, name: name, icon: icon, isExcluded: isExcluded)
    }

    /// チェック切り替えで除外状態だけ差し替えた copy を返す。
    func with(isExcluded: Bool) -> DisplayedApp {
        DisplayedApp(bundleId: bundleId, name: name, icon: icon, isExcluded: isExcluded)
    }
}

/// NSTableView の 1 行を構成する view。チェックボックス + アイコン + アプリ名を NSStackView で横並びに。
/// AppKit の cell-based table は deprecated 推奨なので view-based を使う。
private final class AppRowView: NSTableCellView {
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    /// 現在この cell view が紐づいている bundleId。configure() で毎回更新される。
    /// checkbox の target/action がこの value を closure 経由で読むので、再利用時に必ず上書きする。
    private var currentBundleId: String?
    /// 親 (PreferencesWindowController) が configure 後に毎回張り直す。
    var onCheckChanged: ((String, Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        checkbox.target = self
        checkbox.action = #selector(checkboxToggled(_:))
        iconView.imageScaling = .scaleProportionallyDown
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.font = .systemFont(ofSize: 13)
        nameLabel.cell?.usesSingleLineMode = true

        let stack = NSStackView(views: [checkbox, iconView, nameLabel])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            // name label は残りを占有 (hugging を低くして拡張可能に)
        ])
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(with app: DisplayedApp) {
        currentBundleId = app.bundleId
        checkbox.state = app.isExcluded ? .off : .on
        // 起動していない除外アプリ等で icon が nil の場合は placeholder を出す (空白だと違和感がある)。
        // placeholder (SF Symbol) も nil の場合は描画済みテキストフォールバックに落とす (#17):
        // AppDelegate.updateStatusIcon の「蔵」テキストフォールバックと整合的にし、極小確率の
        // SF Symbols カタログ変動 / グラフィックス初期化失敗で 18x18 の空白が残るのを防ぐ。
        iconView.image = app.icon ?? Self.placeholderIcon
        nameLabel.stringValue = app.name
    }

    @objc private func checkboxToggled(_ sender: NSButton) {
        guard let id = currentBundleId else { return }
        onCheckChanged?(id, sender.state == .on)
    }

    /// 3 段フォールバック: SF Symbol → 描画済み "?" テキスト。
    /// init 後の最初の参照で 1 度だけ評価され、以降は cached NSImage を返す。
    private static let placeholderIcon: NSImage = {
        if let symbol = NSImage(systemSymbolName: "questionmark.app.dashed",
                                accessibilityDescription: "未取得") {
            return symbol
        }
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let text = "?" as NSString
        let textSize = text.size(withAttributes: attrs)
        let point = NSPoint(
            x: (size.width - textSize.width) / 2,
            y: (size.height - textSize.height) / 2
        )
        text.draw(at: point, withAttributes: attrs)
        image.unlockFocus()
        return image
    }()
}
