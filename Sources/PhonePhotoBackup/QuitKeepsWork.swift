import AppKit

/// 前后端分离（2026-12-21，T-174）：菜单 / ⌘Q 退出时还有活在跑，就关窗口、隐藏，App 在后台把活跑完再自己退；
/// 中途点图标重新打开就不退了。⌥⌘Q、注销关机、脚本或安装发来的退出（AppleEvent）照常立刻退。
///
/// 用法（复制进 App 的 Sources，像 ReopenHere.swift 一样）：
///   1. 启动时告诉它怎么数「在跑的活」：`QuitKeepsWork.activeCount = { state.runningCount }`
///   2. AppDelegate 里：
///        func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply { QuitKeepsWork.reply(s) }
///   3. 想在退出前存盘的，放进 `QuitKeepsWork.beforeHide`。
@MainActor
enum QuitKeepsWork {
    static var activeCount: () -> Int = { 0 }
    static var beforeHide: () -> Void = {}
    private static var waiting: Timer?
    private static var leaving = false
    /// 测试用：带环境变量 QUIT_KEEPS_WORK_TEST=<秒> 启动，就当有一件活要跑这么多秒（不花钱就能测隐藏、跑完自退）
    private static let fakeUntil: Date? = ProcessInfo.processInfo.environment["QUIT_KEEPS_WORK_TEST"]
        .flatMap(Double.init).map { Date().addingTimeInterval($0) }
    private static func busy() -> Int { activeCount() + ((fakeUntil.map { Date() < $0 } ?? false) ? 1 : 0) }

    nonisolated static func reply(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { decide(sender) }
    }

    private static func decide(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if leaving { return .terminateNow }
        let fromMenu = NSAppleEventManager.shared().currentAppleEvent == nil
        guard fromMenu, !NSEvent.modifierFlags.contains(.option), busy() > 0 else { return .terminateNow }
        beforeHide()
        for w in sender.windows where w.isVisible && !(w is NSPanel) { w.close() }
        sender.hide(nil)
        waiting?.invalidate()
        waiting = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in   // 不碰 Timer 参数：Swift 6 下跨隔离传它会报数据竞争
            MainActor.assumeIsolated {
                // 用户又把窗口打开了：不退了
                if NSApp.windows.contains(where: { $0.isVisible && !($0 is NSPanel) }) { waiting?.invalidate(); waiting = nil; return }
                guard busy() == 0 else { return }
                waiting?.invalidate(); waiting = nil
                leaving = true
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }
}
