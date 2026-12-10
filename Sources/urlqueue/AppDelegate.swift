import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = QueueStore.shared

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var window: NSWindow!
    private var cancellables = Set<AnyCancellable>()

    /// 直前に見えていた項目の ID。nil は「まだ一度も読んでいない」= 起動直後。
    private var knownItemIDs: Set<UUID>?

    /// 起動直後に一覧ウィンドウを出すか。
    /// 既定は false＝メニューバーに常駐するだけ。ログイン項目に入れても作業の邪魔をしない。
    var showWindowOnLaunch: Bool = false

    /// デフォルトブラウザとして URL を受け取って起動された場合は true。
    /// このときはウィンドウを出さず、フォーカスも奪わない。
    private var launchedToHandleURL = false

    /// 起動直後に前面へ出てしまったら自分から降りる、という予定が立っているか。
    private var pendingFocusYield = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        store.start()
        buildMainMenu()
        buildStatusItem()
        buildWindow()
        observeItemCount()

        // application(_:open:) は didFinishLaunching の直後に来ることがあるので、
        // URL 受信の有無が確定するまで 1 ターン待ってから判断する。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.showWindowOnLaunch && !self.launchedToHandleURL {
                self.showWindow()
            } else {
                self.armFocusYield()
            }
        }
    }

    /// `open -a` やログイン項目から起動されると、ウィンドウが無くてもアプリが前面に出て
    /// メニューバーとキーボードフォーカスを持っていってしまう。すぐ自分から降りて返す。
    ///
    /// 前面化は起動直後の deactivate() に間に合わず後から来ることがあるので、
    /// 「降りる予定」を立てておき applicationDidBecomeActive でも拾う。
    /// ユーザーが自分でアイコンを押したときまで降りないよう、予定は短時間で失効させる。
    private func armFocusYield() {
        pendingFocusYield = true
        yieldFocusIfPending()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.pendingFocusYield = false
        }
    }

    private func yieldFocusIfPending() {
        guard pendingFocusYield, NSApp.isActive else { return }
        pendingFocusYield = false
        NSApp.deactivate()
    }

    /// 自分がデフォルトブラウザのときに他アプリから渡される URL。
    /// 指定ドメインはキューへ積み、それ以外はそのままブラウザへ受け流す。
    func application(_ application: NSApplication, open urls: [URL]) {
        launchedToHandleURL = true

        let domains = ConfigStore.load().domains
        var toQueue: [URL] = []

        for url in urls {
            if QueueRouter.shouldQueue(url, domains: domains) {
                toQueue.append(url)
                continue
            }
            switch BrowserResolver.open(url) {
            case .opened:
                break
            case .noBrowserConfigured:
                // 開けないなら捨てずにキューへ逃がす
                toQueue.append(url)
            }
        }

        guard !toQueue.isEmpty else { return }
        store.add(toQueue.map(\.absoluteString))
        flashStatusItem()
    }

    // メニューバーに常駐するので、ウィンドウを閉じても終了しない
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 既に起動中のアプリに対して `open -a` された時（= CLI から URL 追加された時）に呼ばれる
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // システム設定側でデフォルトブラウザが変わっている可能性があるので取り直す
        store.refreshBrowserState()
        yieldFocusIfPending()
    }

    /// URL を受け取ったことが分かるように、メニューバーのアイコンを一瞬光らせる
    private func flashStatusItem() {
        guard let button = statusItem?.button else { return }
        button.highlight(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            button.highlight(false)
        }
    }

    // MARK: - ウィンドウ

    private func buildWindow() {
        let hosting = NSHostingView(rootView: QueueView().environmentObject(store))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        win.title = "URL Queue"
        win.contentView = hosting
        win.isReleasedWhenClosed = false
        // 別の Space に置き去りだと、開いたつもりでも画面に出てこない。
        // 呼ばれたら今見ている Space へ連れてくる。
        win.collectionBehavior.insert(.moveToActiveSpace)
        win.center()
        win.setFrameAutosaveName("UrlQueueMainWindow")
        window = win
    }

    @objc func showWindow() {
        // 明示的に開くよう頼まれた。もう降りない。
        pendingFocusYield = false
        popover?.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - メニューバー

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "list.bullet.rectangle",
                                   accessibilityDescription: "URL Queue")
            button.imagePosition = .imageLeading
            button.action = #selector(togglePopover)
            button.target = self
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentSize = NSSize(width: 380, height: 300)
        pop.contentViewController = NSHostingController(
            rootView: MenuBarContent(onOpenWindow: { [weak self] in self?.showWindow() })
                .environmentObject(store))
        popover = pop
    }

    @objc private func togglePopover() {
        // ユーザーが自分でアイコンを押した。降りるとポップオーバーが閉じてしまう。
        pendingFocusYield = false
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// 件数をメニューバーのタイトルに出し、URL が増えたら Dock アイコンを跳ねさせる
    private func observeItemCount() {
        store.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] items in
                guard let self else { return }
                self.statusItem?.button?.title = items.isEmpty ? "" : " \(items.count)"
                self.bounceIfItemsArrived(items)
            }
            .store(in: &cancellables)
    }

    /// 新しい URL が増えたときだけ Dock アイコンを 1 回バウンドさせる。
    /// 件数ではなく ID の差分で見るので、同時に追加と削除が起きても取りこぼさない。
    private func bounceIfItemsArrived(_ items: [QueueItem]) {
        let ids = Set(items.map(\.id))
        defer { knownItemIDs = ids }

        // 起動直後の初回ロードは「増えた」とみなさない（起動時は Dock が自前で跳ねる）
        guard let known = knownItemIDs else { return }
        guard !ids.subtracting(known).isEmpty else { return }

        // informationalRequest は 1 秒だけ跳ねる。前面にいるときは macOS 側が無視する。
        _ = NSApp.requestUserAttention(.informationalRequest)
    }

    // MARK: - メインメニュー（Cmd+Q / Cmd+W などを有効にする）

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "URL Queue について", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "一覧を表示", action: #selector(showWindow), keyEquivalent: "0").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "URL Queue を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "編集")
        editMenu.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "ウインドウ")
        windowMenu.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "しまう", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

/// ポップオーバーの中身。一覧 + ウィンドウを開くフッタ。
private struct MenuBarContent: View {
    @EnvironmentObject var store: QueueStore
    let onOpenWindow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            QueueView(compact: true)
            Divider()
            HStack {
                Button("ウインドウで開く", action: onOpenWindow)
                Spacer()
                Button("終了") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}
