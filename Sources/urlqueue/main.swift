import AppKit

/// GUI を起動する。main.swift のトップレベルは main スレッドで走るので
/// assumeIsolated で @MainActor に入る。
func launchGUI(showWindow: Bool) -> Never {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        delegate.showWindowOnLaunch = showWindow
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // delegate は app が強参照しないので保持しておく
        retainedDelegate = delegate
        app.run()
    }
    exit(0)
}

var retainedDelegate: AnyObject?

// 引数なし（Finder / open -a からの起動）→ GUI
// 引数あり（シェルからの起動）→ CLI
let args = Array(CommandLine.arguments.dropFirst())

if args.isEmpty || args.first == "gui" {
    // 起動時はメニューバーに常駐するだけで、ウィンドウは出さずフォーカスも奪わない。
    // 明示的に頼まれたとき（urlqueue window / add --front）だけ --window が付く。
    // --background は以前からの呼び出しを壊さないために受け付けるだけで、今は既定の挙動。
    launchGUI(showWindow: args.contains("--window"))
} else {
    exit(CLI.run(args))
}
