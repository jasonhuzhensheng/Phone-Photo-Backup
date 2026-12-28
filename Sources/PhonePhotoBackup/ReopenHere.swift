import AppKit

@_silgen_name("CGSMainConnectionID") private func rhMainConnection() -> Int32
@_silgen_name("CGSCopyManagedDisplaySpaces") private func rhDisplaySpaces(_ c: Int32) -> CFArray

/// 主窗口用这个类（参数和 NSWindow 一样），才能真正叠在别的 App 的全屏桌面上而不切走桌面：
/// 普通 NSWindow 不管怎么设桌面属性，一激活系统就会把那块屏滑回普通桌面，或把窗口甩到别的屏（实测，2026-12-15）。
/// 平时和普通窗口一样，只在叠全屏时临时带上「不激活型面板」。SwiftUI 的 WindowGroup 换不了，会退回切桌面的做法。
class HereWindow: NSPanel {
    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        isFloatingPanel = false; hidesOnDeactivate = false; becomesKeyOnlyIfNeeded = false; isExcludedFromWindowsMenu = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 点图标在当前位置打开：复用已有窗口，跟到鼠标所在的屏幕和当前桌面（Space）。
/// 用法：启动时调 `ReopenHere.install()`；
/// `applicationShouldHandleReopen` 里 `return ReopenHere.handleReopen()`。
/// 本项目用 Swift 6 严格并发：整个类型标成 @MainActor，通知回调（已在主队列）用 assumeIsolated 进来，逻辑与模板一致。
@MainActor
enum ReopenHere {
    private static var observer: NSObjectProtocol?
    /// 带 --background 启动的（MCP 调用时在后台拉起）
    static let launchedInBackground = CommandLine.arguments.contains("--background")
    private static var miniObserver: NSObjectProtocol?

    /// 启动时调用一次。之后每个主窗口都会在 App 被激活时跟到当前桌面，
    /// 而不是把人带去窗口原来所在的桌面。
    static func install() {
        guard observer == nil else { return }
        // 被 MCP / 网关在后台拉起时（open -g -j … --args --background）：藏起来，不显示窗口、不抢焦点
        if launchedInBackground { DispatchQueue.main.async { if !NSApp.isActive { NSApp.hide(nil) } } }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { note in
            nonisolated(unsafe) let object = note.object   // 回调已在主线程
            MainActor.assumeIsolated { if let w = object as? NSWindow { mark(w) } }
        }
        // 最小化的窗口还原时（点图标或点 Dock 里的缩略图），也跟到鼠标所在的屏幕。
        // SwiftUI 在窗口全部最小化时会自己处理点图标，不经过 applicationShouldHandleReopen，所以在这里接。
        miniObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main
        ) { note in
            nonisolated(unsafe) let object = note.object   // 回调已在主线程
            MainActor.assumeIsolated {
            guard let w = object as? NSWindow, isMainWindow(w), let screen = mouseScreen() else { return }
            // 目标屏正显示全屏桌面：普通的跟随会让窗口落到那块屏背后的隐藏桌面上，要按「叠在全屏上」显示
            if isShowingFullScreen(screen), !w.styleMask.contains(.fullScreen) { prepare(w, for: screen); showOverFullScreen(w, on: screen) }
            else { follow(w, to: screen) }
            }
        }
        NSApp.windows.forEach(mark)
        watchActivation()
        parkWhileHidden()
    }

    /// App 被隐藏（⌘H、后台拉起）时把主窗口撤下，显示回来时再放回。
    /// 隐藏着的窗口内容一刷新，程序坞就要重截一次窗口图：2026-12-27 AI硬件 后台每 5 秒刷新，
    /// 程序坞每分钟重画 25 次，占 65% CPU，拖慢整台电脑。撤下的窗口不进窗口服务器，没人截图。
    private static var parked: [NSWindow] = []
    private static var hideObservers: [NSObjectProtocol] = []
    private static func parkWhileHidden() {
        guard hideObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        hideObservers.append(nc.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
            let ws = NSApp.windows.filter { $0.isVisible && isMainWindow($0) }
            ws.forEach { $0.orderOut(nil) }
            parked += ws
            }
        })
        hideObservers.append(nc.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
            let ws = parked; parked = []
            ws.forEach { $0.orderFront(nil) }
            }
        })
    }

    /// `applicationShouldHandleReopen` 里直接 `return ReopenHere.handleReopen()`。
    /// App 已经在运行时，系统每次 `open` 它都会发一个「重新打开」事件，后台的 `open -g`（MCP、网关、
    /// 菜单栏管家查状态时拉起）也一样。只看这个事件就弹窗口，窗口会跳到鼠标当时所在的屏幕上。
    /// 这里分开两种：前台打开（访达双击、`open` 不带 -g、管家面板点一下）事件里带「要激活」标记 'aapd'；
    /// 点 Dock 图标时 App 已被激活。只有这两种才显示窗口，后台打开一律不弹。
    static func handleReopen() -> Bool {
        if userAskedReopen() {
            if bring(userAsked: true) { return false }
            followNewWindow()
            return true
        }
        // 激活有时晚一步到：稍后再看一次，真被激活了才显示
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if NSApp.isActive { bring(userAsked: true) } }
        return false
    }

    /// 没有现成的窗口，交给系统新建（SwiftUI 关掉的窗口、后台启动还没建过窗口的）：系统会按上次的位置放，
    /// 不一定在点图标的那块屏，所以等它出现再带过来（AI存储云 实测，2026-12-15）。最多等 5 秒。
    private static func followNewWindow(triesLeft: Int = 50) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if openMainWindows().isEmpty { if triesLeft > 1 { followNewWindow(triesLeft: triesLeft - 1) } } else { bring(userAsked: true) }
        }
    }

    /// 这次「重新打开」是不是用户要打开（前台 open 带 'aapd'，或点 Dock 图标时 App 已被激活）。
    /// 自己写 applicationShouldHandleReopen 的 App，开头先 `guard ReopenHere.userAskedReopen() else { return ReopenHere.handleReopen() }`。
    static func userAskedReopen() -> Bool {
        let aapd = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(0x6161_7064))?.booleanValue ?? false   // 'aapd'
        return aapd || NSApp.isActive
    }

    /// 把已有窗口带到当前屏幕和当前桌面并置前。没有可用窗口时返回 false，交给系统默认处理（新开窗口）。
    /// userAsked：确定是用户要打开（前台 open / 点图标），后台拉起的也要显示
    @discardableResult
    static func bring(userAsked: Bool = false) -> Bool {
        // 后台拉起、Jason 还没点过图标（App 没被激活）：启动时这次 bring 不显示窗口
        if launchedInBackground && !NSApp.isActive && !userAsked { return true }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        let all = NSApp.windows.filter(isMainWindow)
        var targets = all.filter { $0.isVisible || $0.isMiniaturized }
        // 窗口都被关掉了：重新显示一个，不新开第二个。
        if targets.isEmpty, let closed = all.first(where: { !isSettings($0) }) { targets = [closed] }
        guard !targets.isEmpty else { return false }

        let screen = targetScreen()
        for w in targets {
            mark(w)
            if w.isMiniaturized {
                // 还原前先换好桌面属性：目标屏是全屏桌面时，窗口要「加入所有桌面」才会出现在这个全屏桌面上
                if let screen, !w.styleMask.contains(.fullScreen) { prepare(w, for: screen) }
                w.deminiaturize(nil)
            } else if let screen { follow(w, to: screen) }
        }
        let front = targets.first(where: { $0.isMainWindow }) ?? targets[0]
        if let screen, normal[ObjectIdentifier(front)] != nil { showOverFullScreen(front, on: screen); return true }
        for w in targets where w !== front { w.orderFront(nil) }
        front.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    // MARK: 叠在别的 App 的全屏桌面上
    // 目标屏正显示别的 App 的全屏桌面时，普通窗口要「加入所有桌面」才能叠在上面；只用 moveToActiveSpace 会落到
    // 全屏后面，或者被系统弹回原来那块屏（实测，2026-12-15）。而且要先收起再显示才会加入当前这个全屏桌面：
    // 换到另一个全屏桌面后，isOnActiveSpace 仍是 true，屏幕上其实没有，所以判断「看不看得见」要问窗口服务器。

    /// 这块屏现在显示的是不是全屏桌面（桌面类型 4）
    static func isShowingFullScreen(_ screen: NSScreen) -> Bool {
        let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard let id = CGDisplayCreateUUIDFromDisplayID(num)?.takeRetainedValue() else { return false }
        let uuid = CFUUIDCreateString(nil, id) as String
        let all = rhDisplaySpaces(rhMainConnection()) as? [[String: Any]] ?? []
        let d = all.first { $0["Display Identifier"] as? String == uuid } ?? (all.count == 1 ? all[0] : nil)
        return ((d?["Current Space"] as? [String: Any])?["type"] as? NSNumber)?.intValue == 4
    }

    /// 窗口此刻真的显示在屏幕上（不是在别的桌面）
    static func isOnScreen(_ w: NSWindow) -> Bool {
        guard w.isVisible, !w.isMiniaturized, w.windowNumber > 0 else { return false }
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.windowNumber)) as? [[String: Any]]
        return (info?.first?[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
    }

    /// 窗口就在该在的地方：目标屏、看得见
    static func isHere(_ w: NSWindow) -> Bool { w.screen == targetScreen() && isOnScreen(w) }

    /// 正在「收起再显示」挪窗口。设了「最后一个窗口关掉就退出」的 App 要写成
    /// `applicationShouldTerminateAfterLastWindowClosed { !ReopenHere.isMoving }`，不然系统以为窗口关了，App 会直接退出（AI黄果 实测，2026-12-15）。
    static var isMoving: Bool { Date() < movingUntil }
    private static var movingUntil = Date.distantPast
    private static func hideToMove(_ w: NSWindow) { movingUntil = Date().addingTimeInterval(1.5); w.orderOut(nil) }

    /// 显示窗口之前调：按目标屏是不是全屏桌面换好窗口的桌面属性，需要时先收起。之后再摆位置、makeKeyAndOrderFront。
    static func prepare(_ w: NSWindow, for screen: NSScreen) {
        guard !w.styleMask.contains(.fullScreen) else { return }
        let key = ObjectIdentifier(w), over = isShowingFullScreen(screen)
        if over, normal[key] == nil, !w.collectionBehavior.contains(.canJoinAllSpaces) { normal[key] = (Weak(w), w.collectionBehavior) }
        let changes = over ? !w.collectionBehavior.contains(.canJoinAllSpaces) : normal[key] != nil
        if w.isVisible, !w.isMiniaturized, changes || (over && (w.screen != screen || !isOnScreen(w))) { hideToMove(w) }
        if over {
            w.collectionBehavior.subtract([.moveToActiveSpace, .fullScreenPrimary, .fullScreenNone])
            w.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            if w is HereWindow { w.styleMask.insert(.nonactivatingPanel) }
        } else { restore(w) }
    }

    /// 在全屏桌面上显示（已经 prepare 过）。App 刚被激活时系统会把它的窗口甩到没有全屏的屏上，
    /// 所以先激活、等这一下过去再显示，之后再复查几次。已经激活的直接显示。
    static func showOverFullScreen(_ w: NSWindow, on screen: NSScreen) {
        overToken += 1
        let panel = w is HereWindow   // 面板自己拿键盘，不激活 App（一激活就会切走桌面）
        let token = overToken, wait = panel || NSApp.isActive ? 0 : 0.1
        func put() {
            if !isHere(w) { prepare(w, for: screen); if w.screen != screen { move(w, to: screen) } }
            w.makeKeyAndOrderFront(nil)
        }
        if wait > 0, w.isVisible, !isHere(w) { hideToMove(w) }
        if !panel { NSApp.activate(ignoringOtherApps: true) }
        if wait == 0 { put() } else { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { if token == overToken { put() } } }
        for delay in [0.1, 0.25, 0.5, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + delay) {
                if token == overToken, panel || NSApp.isActive, w.isVisible, !w.isMiniaturized, targetScreen() == screen, !isHere(w) { put() }
            }
        }
    }
    private static var overToken = 0

    private struct Weak { weak var w: NSWindow?; init(_ w: NSWindow) { self.w = w } }
    /// 叠在全屏上的窗口原来的桌面属性，离开全屏桌面后还原
    private static var normal: [ObjectIdentifier: (Weak, NSWindow.CollectionBehavior)] = [:]
    private static func restore(_ w: NSWindow) {
        if let (ref, old) = normal.removeValue(forKey: ObjectIdentifier(w)), ref.w === w {
            if w is HereWindow { w.styleMask.remove(.nonactivatingPanel) }
            w.collectionBehavior = old; mark(w)
        }
    }

    private static var lostAt = Date.distantPast
    private static func openMainWindows() -> [NSWindow] { NSApp.windows.filter { isMainWindow($0) && $0.isVisible && !$0.isMiniaturized } }
    private static var pushed: (window: ObjectIdentifier, screen: NSScreen, at: Date)?
    /// AI程序坞 在窗口已经开着时，只从外面挪窗口、激活 App，不发「重新打开」；挪进全屏桌面会被系统弹回去。
    /// 所以激活后自己再看：窗口看不见、在假屏上，或刚被挪过来又弹走了，就带过来。平时 ⌘Tab 切换不会挪窗口。
    private static func watchActivation() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didMoveNotification, object: nil, queue: .main) { n in
            nonisolated(unsafe) let object = n.object
            MainActor.assumeIsolated {
            guard let w = object as? NSWindow, NSEvent.pressedMouseButtons == 0, let s = targetScreen(), w.screen == s else { return }
            pushed = (ObjectIdentifier(w), s, Date())
            }
        }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
            // 激活前一个窗口都看不见：系统会自己挑块屏放，多半不是鼠标所在的屏
            let open = openMainWindows()
            lostAt = !open.isEmpty && !open.contains(where: isOnScreen) ? Date() : .distantPast
            // 激活后系统自己还会搬一次窗口，比这个通知晚，所以隔一会儿再查
            for delay in [0, 0.05, 0.1, 0.2, 0.6] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if needsRescue() { bring(userAsked: true) } } }
            }
        }
        // 从全屏桌面切回普通桌面：不再跟着所有桌面跑
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
            for (ref, _) in Array(normal.values) {
                if let w = ref.w, let s = w.screen, isOnScreen(w), !isShowingFullScreen(s) { restore(w) }
            }
            }
        }
    }

    /// 开着的主窗口里，没有一个是他看得见的（或刚被 AI程序坞 挪过来又弹走了）
    static func needsRescue() -> Bool {
        guard NSApp.isActive, let target = targetScreen() else { return false }
        let open = openMainWindows()
        guard !open.isEmpty, !open.contains(where: { $0.styleMask.contains(.fullScreen) || isHere($0) }) else { return false }
        if Date().timeIntervalSince(lostAt) < 2 { return true }
        if let p = pushed, p.screen == target, Date().timeIntervalSince(p.at) < 2, open.contains(where: { ObjectIdentifier($0) == p.window }) { return true }
        return !open.contains { isOnScreen($0) && !($0.screen?.localizedName.localizedCaseInsensitiveContains("UGREEN") ?? false) }
    }

    /// 窗口不在目标屏幕上就挪过去。
    private static func follow(_ w: NSWindow, to screen: NSScreen) {
        guard !w.styleMask.contains(.fullScreen) else { return }
        prepare(w, for: screen)
        guard w.screen != screen else { return }
        move(w, to: screen)
        // 系统恢复窗口位置有时会晚一步把它放回原处，过一会儿再确认几次。
        for delay in [0.25, 0.7, 1.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if w.isVisible, !w.isMiniaturized, w.screen != screen { move(w, to: screen) }
            }
        }
    }

    private static func isMainWindow(_ w: NSWindow) -> Bool {
        // 关掉的窗口 canBecomeMain 会变成 false（纯 AppKit 实测），隐藏时不看这一项
        (w.canBecomeMain || !w.isVisible) && (!(w is NSPanel) || w is HereWindow) && w.styleMask.contains(.titled)
    }

    private static func isSettings(_ w: NSWindow) -> Bool {
        (w.identifier?.rawValue ?? "").localizedCaseInsensitiveContains("settings")
    }

    private static func mark(_ w: NSWindow) {
        guard isMainWindow(w), !w.styleMask.contains(.fullScreen),
              !w.collectionBehavior.contains(.canJoinAllSpaces) else { return }
        w.collectionBehavior.insert(.moveToActiveSpace)
    }

    /// 开发测试时不借 Jason 的鼠标：`ugreen run / open` 进行中、且放行锁里点名了本 App
    /// （一行 `ugreen-target-v1=<bundleID>`）时，窗口直接去 UGREEN 测试屏。
    /// ugreen 靠可执行文件里有没有 "ugreen-target-v1=" 这串字判断 App 支不支持，不支持的才借鼠标，所以这串字不要改。
    private static func testScreen() -> NSScreen? {
        guard let me = Bundle.main.bundleIdentifier else { return nil }
        let wanted = "ugreen-target-v1=\(me)"
        let dir = NSHomeDirectory() + "/Library/Caches/ugreen/pause"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        for n in names {
            guard let pid = pid_t(n), kill(pid, 0) == 0 || errno == EPERM,
                  let text = try? String(contentsOfFile: dir + "/" + n, encoding: .utf8),
                  text.split(separator: "\n").contains(where: { $0 == wanted }) else { continue }
            return NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains("UGREEN") }
        }
        return nil
    }

    /// 窗口该出现在哪块屏：平时是鼠标所在的屏；本 App 是 ugreen 测试目标时是 UGREEN。
    /// 自己摆窗口位置的 App（首次建窗口等）用这个，不要直接读 NSEvent.mouseLocation。
    static func targetScreen() -> NSScreen? { mouseScreen() }

    private static func mouseScreen() -> NSScreen? {
        if let t = testScreen() { return t }
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }

    /// 挪到目标屏幕：尺寸不超过可见区域，保持在原屏幕上的相对位置。
    private static func move(_ w: NSWindow, to screen: NSScreen) {
        let area = screen.visibleFrame
        var f = w.frame
        f.size.width = min(f.width, area.width)
        f.size.height = min(f.height, area.height)
        if let old = w.screen?.visibleFrame, old.width > f.width, old.height > f.height {
            let rx = (w.frame.minX - old.minX) / (old.width - w.frame.width)
            let ry = (w.frame.minY - old.minY) / (old.height - w.frame.height)
            f.origin.x = area.minX + max(0, min(1, rx)) * (area.width - f.width)
            f.origin.y = area.minY + max(0, min(1, ry)) * (area.height - f.height)
        } else {
            f.origin.x = area.midX - f.width / 2
            f.origin.y = area.midY - f.height / 2
        }
        w.setFrame(f, display: true)
    }
}
