import Cocoa
import ApplicationServices
import ServiceManagement
import QuartzCore

@_silgen_name("CoreDockSendNotification")
private func CoreDockSendNotification(_ notification: CFString, _ unknown: UnsafeMutableRawPointer?) -> Int32

// MARK: - 设置

let kSyntheticMarker: Int64 = 0x5343_524C // "SCRL"，用于识别本程序合成的事件

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    private init() {
        d.register(defaults: [
            "enabled": true,
            "reverseVertical": true,
            "reverseHorizontal": false,
            "smooth": true,
            "smoothness": 1,   // 0 低 / 1 中 / 2 高
            "speed": 1.0,
            "wechatZoom": true,
            "dockPreview": true,
            "dockPeek": true,
            "dockClickToggle": true,
            "dockDragActivate": true,
            "altTab": true,
            "cmdDShowDesktop": true,
            "wechatZoomDocs": true,
            "wechatZoomInvert": false,
            "wechatZoomTitles": [String](),
        ])
    }

    // 窗口管理（程序坞预览 + ⌥+Tab）
    var dockPreview: Bool {
        get { d.bool(forKey: "dockPreview") }
        set { d.set(newValue, forKey: "dockPreview") }
    }
    var dockPeek: Bool {
        get { d.bool(forKey: "dockPeek") }
        set { d.set(newValue, forKey: "dockPeek") }
    }
    var dockClickToggle: Bool {
        get { d.bool(forKey: "dockClickToggle") }
        set { d.set(newValue, forKey: "dockClickToggle") }
    }
    var dockDragActivate: Bool {
        get { d.bool(forKey: "dockDragActivate") }
        set { d.set(newValue, forKey: "dockDragActivate") }
    }
    var altTab: Bool {
        get { d.bool(forKey: "altTab") }
        set { d.set(newValue, forKey: "altTab") }
    }
    var cmdDShowDesktop: Bool {
        get { d.bool(forKey: "cmdDShowDesktop") }
        set { d.set(newValue, forKey: "cmdDShowDesktop") }
    }

    // 微信滚轮缩放
    var wechatZoom: Bool {
        get { d.bool(forKey: "wechatZoom") }
        set { d.set(newValue, forKey: "wechatZoom") }
    }
    var wechatZoomDocs: Bool {
        get { d.bool(forKey: "wechatZoomDocs") }
        set { d.set(newValue, forKey: "wechatZoomDocs") }
    }
    var wechatZoomInvert: Bool {
        get { d.bool(forKey: "wechatZoomInvert") }
        set { d.set(newValue, forKey: "wechatZoomInvert") }
    }
    var wechatZoomTitles: [String] {
        get { d.stringArray(forKey: "wechatZoomTitles") ?? [] }
        set { d.set(newValue, forKey: "wechatZoomTitles") }
    }

    /// 内置猜测的预览窗口标题（精确匹配）
    static let builtinZoomTitles: Set<String> = [
        "图片", "图片查看", "图片查看器", "查看图片", "图片预览", "预览", "文件预览",
        "图片和视频", "Image", "Images", "Image Viewer", "Preview", "Photo",
    ]
    private static let fileTitleRegex = try! NSRegularExpression(
        pattern: #"\.(pdf|docx?|xlsx?|pptx?|txt|md|csv|rtf|key|pages|numbers|png|jpe?g|gif|heic|webp|bmp|tiff?)\s*$"#,
        options: [.caseInsensitive])

    enum ZoomMatch { case none, user, auto }

    func zoomMatch(_ rawTitle: String) -> ZoomMatch {
        let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if wechatZoomTitles.contains(t) { return .user }
        if Settings.builtinZoomTitles.contains(t) { return .auto }
        if wechatZoomDocs,
           Settings.fileTitleRegex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil {
            return .auto
        }
        return .none
    }

    var enabled: Bool {
        get { d.bool(forKey: "enabled") }
        set { d.set(newValue, forKey: "enabled") }
    }
    var reverseVertical: Bool {
        get { d.bool(forKey: "reverseVertical") }
        set { d.set(newValue, forKey: "reverseVertical") }
    }
    var reverseHorizontal: Bool {
        get { d.bool(forKey: "reverseHorizontal") }
        set { d.set(newValue, forKey: "reverseHorizontal") }
    }
    var smooth: Bool {
        get { d.bool(forKey: "smooth") }
        set { d.set(newValue, forKey: "smooth") }
    }
    var smoothness: Int {
        get { d.integer(forKey: "smoothness") }
        set { d.set(newValue, forKey: "smoothness") }
    }
    var speed: Double {
        get { d.double(forKey: "speed") }
        set { d.set(newValue, forKey: "speed") }
    }

    /// 每 1/120 秒消耗剩余距离的比例，越小越“丝滑”（拖尾越长）
    var decayPerFrame: Double {
        switch smoothness {
        case 0: return 0.28
        case 2: return 0.10
        case 3: return 0.06
        case 4: return 0.038
        default: return 0.17
        }
    }
}

// MARK: - 滚动引擎

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    return ScrollEngine.shared.handle(type: type, event: event)
}

final class ScrollEngine {
    static let shared = ScrollEngine()

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let eventSource: CGEventSource? = {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = kSyntheticMarker
        return s
    }()

    // 平滑滚动状态
    private var remainingY = 0.0, remainingX = 0.0
    private var fracY = 0.0, fracX = 0.0
    private var lastTick = CACurrentMediaTime()
    private var lastFlags: CGEventFlags = []
    private var timer: DispatchSourceTimer?

    private let basePixelsPerNotch = 44.0

    var isRunning: Bool { tap != nil }

    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
                 | CGEventMask(1 << CGEventType.keyDown.rawValue)
                 | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                        place: .headInsertEventTap,
                                        options: .defaultTap,
                                        eventsOfInterest: mask,
                                        callback: tapCallback,
                                        userInfo: nil) else {
            return false
        }
        tap = t
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    /// 长期运行保活：事件监听被系统禁用时（超时/睡眠唤醒等）重新启用
    func ensureEnabled() {
        if let t = tap, !CGEvent.tapIsEnabled(tap: t) {
            CGEvent.tapEnable(tap: t, enable: true)
        }
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if type == .keyDown || type == .flagsChanged {
            // ⌘ + D：调用系统原生“显示桌面”（再按一次恢复窗口）
            if type == .keyDown && Settings.shared.enabled && Settings.shared.cmdDShowDesktop {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let flags = event.flags
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if keyCode == 2 && !isRepeat &&
                   flags.contains(.maskCommand) &&
                   flags.intersection([.maskShift, .maskAlternate, .maskControl]).isEmpty {
                    DockPreviewController.shared.hide()
                    WindowSwitcher.shared.dismiss(commit: false)
                    _ = CoreDockSendNotification("com.apple.showdesktop.awake" as CFString, nil)
                    return nil
                }
            }
            return WindowSwitcher.shared.handle(type: type, event: event)
        }
        guard type == .scrollWheel else { return Unmanaged.passUnretained(event) }

        // 本程序自己合成的事件直接放行
        if event.getIntegerValueField(.eventSourceUserData) == kSyntheticMarker {
            return Unmanaged.passUnretained(event)
        }

        let s = Settings.shared
        guard s.enabled else { return Unmanaged.passUnretained(event) }

        let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)

        // 触控板 / 妙控鼠标：连续 + 带手势阶段 → 完全不碰
        if isContinuous && (phase != 0 || momentum != 0) {
            return Unmanaged.passUnretained(event)
        }

        // 微信图片/文档预览窗口：滚轮 → ⌘+滚轮（缩放）
        if s.wechatZoom && WeChatZoom.shared.isPreviewWindow(at: event.location) {
            if s.wechatZoomInvert {
                negateAxis(event, vertical: true)
                negateAxis(event, vertical: false)
            }
            var f = event.flags
            f.insert(.maskCommand)
            event.flags = f
            return Unmanaged.passUnretained(event)
        }

        let signV: Double = s.reverseVertical ? -1 : 1
        let signH: Double = s.reverseHorizontal ? -1 : 1
        let flags = event.flags
        let hasOtherModifier = !flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty

        // 鼠标滚轮 + 平滑开启（同时兼容普通档位鼠标和罗技等高精度滚轮鼠标；触控板已在上面放行）
        // 如果鼠标在系统下拉菜单/弹出框上（窗口层级 >= 20），不做平滑拆分，避免一格滚几十项
        if s.smooth && !hasOtherModifier && !isPopupMenu(at: event.location) {
            var ty = 0.0
            var tx = 0.0
            if isContinuous {
                // 高精度鼠标（如罗技 G HUB）：直接读取像素增量，转为带惯性的平滑滚动
                let py = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
                let px = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
                if py != 0 || px != 0 {
                    ty = py * 1.5 * s.speed
                    tx = px * 1.5 * s.speed
                } else {
                    let fy = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
                    let fx = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
                    ty = fy * 15.0 * s.speed
                    tx = fx * 15.0 * s.speed
                }
            } else {
                var dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
                var dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
                if dy == 0 && dx == 0 {
                    let fy = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
                    let fx = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
                    dy = fy == 0 ? 0 : (fy > 0 ? 1 : -1)
                    dx = fx == 0 ? 0 : (fx > 0 ? 1 : -1)
                }
                ty = notchDistance(dy)
                tx = notchDistance(dx)
            }
            var outFlags = flags
            // Shift + 滚轮 → 横向滚动
            if flags.contains(.maskShift) && tx == 0 {
                tx = ty; ty = 0
                outFlags.remove(.maskShift)
            }
            addTarget(dy: ty * signV, dx: tx * signH, flags: outFlags)
            return nil
        }

        // 其余情况（关闭平滑 / 高精度滚轮 / 带修饰键）：只做方向反转
        if s.reverseVertical { negateAxis(event, vertical: true) }
        if s.reverseHorizontal { negateAxis(event, vertical: false) }
        return Unmanaged.passUnretained(event)
    }

    private func notchDistance(_ d: Double) -> Double {
        guard d != 0 else { return 0 }
        // 系统加速后的 delta 可能 >1，做温和压缩
        let mag = abs(d)
        let scaled = 1 + (mag - 1) * 0.6
        return (d > 0 ? 1 : -1) * scaled * basePixelsPerNotch * Settings.shared.speed
    }

    private func negateAxis(_ e: CGEvent, vertical: Bool) {
        let dF: CGEventField = vertical ? .scrollWheelEventDeltaAxis1 : .scrollWheelEventDeltaAxis2
        let fF: CGEventField = vertical ? .scrollWheelEventFixedPtDeltaAxis1 : .scrollWheelEventFixedPtDeltaAxis2
        let pF: CGEventField = vertical ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventPointDeltaAxis2
        let d = e.getIntegerValueField(dF)
        let f = e.getDoubleValueField(fF)
        let p = e.getIntegerValueField(pF)
        e.setIntegerValueField(dF, value: -d)
        e.setDoubleValueField(fF, value: -f)
        e.setIntegerValueField(pF, value: -p)
    }

    // MARK: 动画

    private func addTarget(dy: Double, dx: Double, flags: CGEventFlags) {
        // 反向滚动时立即抛弃剩余距离，手感更跟手
        if dy != 0 && remainingY * dy < 0 { remainingY = 0; fracY = 0 }
        if dx != 0 && remainingX * dx < 0 { remainingX = 0; fracX = 0 }
        remainingY += dy
        remainingX += dx
        lastFlags = flags
        startTimerIfNeeded()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        lastTick = CACurrentMediaTime()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 120), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        remainingX = 0; remainingY = 0
        fracX = 0; fracY = 0
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 0.001), 0.05)
        lastTick = now
        let k = Settings.shared.decayPerFrame
        let factor = 1 - pow(1 - k, dt * 120)

        func step(_ remaining: inout Double, _ frac: inout Double) -> Int32 {
            var move = remaining * factor
            if abs(remaining) <= 1.0 { move = remaining }
            remaining -= move
            frac += move
            let out = frac.rounded(.towardZero)
            frac -= out
            return Int32(out)
        }

        let outY = step(&remainingY, &fracY)
        let outX = step(&remainingX, &fracX)

        if outY != 0 || outX != 0 {
            post(dy: outY, dx: outX)
        }
        if abs(remainingY) < 0.01 && abs(remainingX) < 0.01 {
            stopTimer()
        }
    }

    private var lastPopupCheck: CFTimeInterval = 0
    private var lastPopupPoint = CGPoint(x: -1, y: -1)
    private var lastPopupResult = false

    /// 检测鼠标下方是否为下拉菜单 / 弹出列表（NSMenu / <select> 等，位于 kCGPopUpMenuWindowLevel = 101）
    private func isPopupMenu(at p: CGPoint) -> Bool {
        let now = CACurrentMediaTime()
        if now - lastPopupCheck < 0.15 && abs(p.x - lastPopupPoint.x) < 4 && abs(p.y - lastPopupPoint.y) < 4 {
            return lastPopupResult
        }
        lastPopupCheck = now
        lastPopupPoint = p
        var hitPopup = false
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] {
            for w in list {
                let layer = w[kCGWindowLayer as String] as? Int ?? 0
                // 仅检查真正的弹出菜单层（101），跳过 Dock(20) 等全屏透明层
                guard layer >= 95 && layer <= 110 else { continue }
                if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
                guard let bd = w[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: bd), r.contains(p) else { continue }
                hitPopup = true
                break
            }
        }
        lastPopupResult = hitPopup
        return hitPopup
    }

    private func post(dy: Int32, dx: Int32) {
        guard let e = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel,
                              wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.flags = lastFlags
        e.setIntegerValueField(.eventSourceUserData, value: kSyntheticMarker)
        e.post(tap: .cgSessionEventTap)
    }
}

// MARK: - 微信预览窗口识别

final class WeChatZoom {
    static let shared = WeChatZoom()
    static let bundleID = "com.tencent.xinWeChat"

    private var lastCheck: CFTimeInterval = 0
    private var lastPoint = CGPoint(x: -1, y: -1)
    private var lastResult = false

    func isPreviewWindow(at p: CGPoint) -> Bool {
        let now = CACurrentMediaTime()
        if now - lastCheck < 0.3 && abs(p.x - lastPoint.x) < 3 && abs(p.y - lastPoint.y) < 3 {
            return lastResult
        }
        lastCheck = now
        lastPoint = p
        lastResult = compute(p)
        return lastResult
    }

    private func compute(_ p: CGPoint) -> Bool {
        guard let (pid, bounds) = topWindow(at: p),
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == Self.bundleID,
              let title = axTitle(pid: pid, bounds: bounds) else { return false }
        return Settings.shared.zoomMatch(title) != .none
    }

    /// 鼠标下方最上层的普通窗口（CG 坐标，左上角原点）
    private func topWindow(at p: CGPoint) -> (pid_t, CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0 && layer < 20 else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            guard let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd), r.contains(p),
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            return (pid, r)
        }
        return nil
    }

    private func axTitle(pid: pid_t, bounds: CGRect) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var best: (String, CGFloat)?
        for win in Self.axWindows(app) {
            guard let f = Self.axFrame(win) else { continue }
            let diff = abs(f.minX - bounds.minX) + abs(f.minY - bounds.minY)
                     + abs(f.width - bounds.width) + abs(f.height - bounds.height)
            if diff < 8, best == nil || diff < best!.1 {
                best = (Self.axString(win, kAXTitleAttribute) ?? "", diff)
            }
        }
        return best?.0
    }

    /// 当前打开的所有微信窗口标题（用于菜单里“学习”）
    func currentWindowTitles() -> [String] {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first
        else { return [] }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        var seen = Set<String>(), out = [String]()
        for w in Self.axWindows(ax) {
            let t = (Self.axString(w, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if seen.insert(t).inserted { out.append(t) }
        }
        return out
    }

    static func axWindows(_ app: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
              let arr = v as? [AXUIElement] else { return [] }
        return arr
    }

    static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    static func axFrame(_ el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var permissionTimer: Timer?
    private var healthTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        if !tryStartEngine() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                if self.tryStartEngine() {
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                }
            }
        }

        healthTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            ScrollEngine.shared.ensureEnabled()
        }
        healthTimer?.tolerance = 5
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            ScrollEngine.shared.ensureEnabled()
        }
    }

    @discardableResult
    private func tryStartEngine() -> Bool {
        guard AXIsProcessTrusted() else { updateIcon(); return false }
        let ok = ScrollEngine.shared.start()
        if ok {
            DockPreviewController.shared.start()
            requestScreenCaptureOnce()
        }
        updateIcon()
        return ok
    }

    private func requestScreenCaptureOnce() {
        let key = "askedScreenCapture"
        guard (Settings.shared.dockPreview || Settings.shared.altTab),
              !ScreenCaptureCache.hasPermission,
              !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        CGRequestScreenCaptureAccess()
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let running = ScrollEngine.shared.isRunning
        let enabled = Settings.shared.enabled
        let name = running ? "computermouse.fill" : "exclamationmark.triangle"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "ScrollTuner")
        img?.isTemplate = true
        button.image = img
        button.appearsDisabled = !(running && enabled)
        button.toolTip = running ? (enabled ? "ScrollTuner：运行中" : "ScrollTuner：已暂停") : "ScrollTuner：需要辅助功能权限"
    }

    // 每次打开菜单时重建，保证状态最新
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = Settings.shared

        if !ScrollEngine.shared.isRunning {
            menu.addItem(item("⚠️ 需要“辅助功能”权限（点此打开设置）", #selector(openAccessibility)))
            menu.addItem(.separator())
        }

        menu.addItem(item(s.enabled ? "已启用" : "已暂停", #selector(toggleEnabled), on: s.enabled))
        menu.addItem(.separator())

        let header = NSMenuItem(title: "鼠标滚轮（不影响触控板）", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(item("反转垂直滚动", #selector(toggleReverseV), on: s.reverseVertical))
        menu.addItem(item("反转水平滚动", #selector(toggleReverseH), on: s.reverseHorizontal))
        menu.addItem(.separator())
        menu.addItem(item("平滑滚动", #selector(toggleSmooth), on: s.smooth))

        let smoothMenu = NSMenu()
        for (i, title) in ["低（跟手）", "中", "高（丝滑）", "极高（顺滑）", "极致（黄油）"].enumerated() {
            let it = item(title, #selector(setSmoothness(_:)), on: s.smoothness == i)
            it.tag = i
            smoothMenu.addItem(it)
        }
        let smoothItem = NSMenuItem(title: "平滑程度", action: nil, keyEquivalent: "")
        smoothItem.submenu = smoothMenu
        smoothItem.isEnabled = s.smooth
        menu.addItem(smoothItem)

        let speedMenu = NSMenu()
        for v in [0.5, 0.75, 1.0, 1.5, 2.0, 3.0] {
            let it = item(String(format: "%gx", v), #selector(setSpeed(_:)), on: abs(s.speed - v) < 0.001)
            it.representedObject = v
            speedMenu.addItem(it)
        }
        let speedItem = NSMenuItem(title: "滚动距离", action: nil, keyEquivalent: "")
        speedItem.submenu = speedMenu
        speedItem.isEnabled = s.smooth
        menu.addItem(speedItem)

        menu.addItem(.separator())
        let wxItem = NSMenuItem(title: "微信预览：滚轮直接缩放", action: nil, keyEquivalent: "")
        wxItem.submenu = buildWeChatMenu()
        wxItem.state = s.wechatZoom ? .on : .off
        menu.addItem(wxItem)

        menu.addItem(.separator())
        let winHeader = NSMenuItem(title: "窗口管理", action: nil, keyEquivalent: "")
        winHeader.isEnabled = false
        menu.addItem(winHeader)
        menu.addItem(item("程序坞悬停窗口预览", #selector(toggleDockPreview), on: s.dockPreview))
        if s.dockPreview {
            menu.addItem(item("   悬停预览时临时置顶窗口", #selector(toggleDockPeek), on: s.dockPeek))
        }
        menu.addItem(item("再次单击程序坞图标最小化应用", #selector(toggleDockClickToggle), on: s.dockClickToggle))
        menu.addItem(item("拖文件到程序坞悬停 1 秒切出应用", #selector(toggleDockDragActivate), on: s.dockDragActivate))
        menu.addItem(item("⌥ + Tab 窗口切换器", #selector(toggleAltTab), on: s.altTab))
        menu.addItem(item("⌘ + D 显示桌面", #selector(toggleCmdD), on: s.cmdDShowDesktop))
        if (s.dockPreview || s.altTab) && !ScreenCaptureCache.hasPermission {
            menu.addItem(item("   ⚠️ 授予“屏幕录制”权限以显示实时画面", #selector(openScreenCapture)))
        }

        menu.addItem(.separator())
        menu.addItem(item("开机自动启动", #selector(toggleLoginItem),
                          on: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())
        menu.addItem(item("退出 ScrollTuner", #selector(quit), key: "q"))
    }

    private func buildWeChatMenu() -> NSMenu {
        let s = Settings.shared
        let m = NSMenu()
        m.addItem(item("启用", #selector(toggleWeChatZoom), on: s.wechatZoom))
        m.addItem(item("文档预览也缩放（按文件名识别）", #selector(toggleWeChatDocs), on: s.wechatZoomDocs))
        m.addItem(item("反转缩放方向", #selector(toggleWeChatInvert), on: s.wechatZoomInvert))
        m.addItem(.separator())

        let hint = NSMenuItem(title: "当前打开的微信窗口（勾选 = 滚轮缩放）：", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)

        let titles = WeChatZoom.shared.currentWindowTitles()
        if titles.isEmpty {
            let none = NSMenuItem(title: "   （微信未运行，或没有打开的窗口）", action: nil, keyEquivalent: "")
            none.isEnabled = false
            m.addItem(none)
        }
        for t in titles {
            let match = s.zoomMatch(t)
            let label = (t.isEmpty ? "（无标题窗口）" : t) + (match == .auto ? "  — 自动识别" : "")
            let it = item("   " + label, #selector(toggleZoomTitle(_:)), on: match != .none)
            it.representedObject = t
            if match == .auto { it.isEnabled = false; it.action = nil }
            m.addItem(it)
        }

        let learned = s.wechatZoomTitles.filter { !titles.contains($0) }
        if !learned.isEmpty {
            m.addItem(.separator())
            let h2 = NSMenuItem(title: "已保存的窗口（点击移除）：", action: nil, keyEquivalent: "")
            h2.isEnabled = false
            m.addItem(h2)
            for t in learned {
                let it = item("   " + (t.isEmpty ? "（无标题窗口）" : t), #selector(toggleZoomTitle(_:)), on: true)
                it.representedObject = t
                m.addItem(it)
            }
        }
        m.addItem(.separator())
        let tip = NSMenuItem(title: "提示：先在微信里打开一张图片，再来这里勾选它的窗口", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        m.addItem(tip)
        return m
    }

    @objc private func toggleDockPreview() {
        Settings.shared.dockPreview.toggle()
        if !Settings.shared.dockPreview { DockPreviewController.shared.hide() }
    }
    @objc private func toggleDockPeek() { Settings.shared.dockPeek.toggle() }
    @objc private func toggleDockClickToggle() { Settings.shared.dockClickToggle.toggle() }
    @objc private func toggleDockDragActivate() { Settings.shared.dockDragActivate.toggle() }
    @objc private func toggleAltTab() {
        Settings.shared.altTab.toggle()
        if !Settings.shared.altTab { WindowSwitcher.shared.dismiss(commit: false) }
    }
    @objc private func toggleCmdD() { Settings.shared.cmdDShowDesktop.toggle() }
    @objc private func openScreenCapture() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func toggleWeChatZoom() { Settings.shared.wechatZoom.toggle() }
    @objc private func toggleWeChatDocs() { Settings.shared.wechatZoomDocs.toggle() }
    @objc private func toggleWeChatInvert() { Settings.shared.wechatZoomInvert.toggle() }
    @objc private func toggleZoomTitle(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        var list = Settings.shared.wechatZoomTitles
        if let i = list.firstIndex(of: t) { list.remove(at: i) } else { list.append(t) }
        Settings.shared.wechatZoomTitles = list
    }

    private func item(_ title: String, _ action: Selector, on: Bool = false, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        it.state = on ? .on : .off
        return it
    }

    @objc private func toggleEnabled() { Settings.shared.enabled.toggle(); updateIcon() }
    @objc private func toggleReverseV() { Settings.shared.reverseVertical.toggle() }
    @objc private func toggleReverseH() { Settings.shared.reverseHorizontal.toggle() }
    @objc private func toggleSmooth() { Settings.shared.smooth.toggle() }
    @objc private func setSmoothness(_ sender: NSMenuItem) { Settings.shared.smoothness = sender.tag }
    @objc private func setSpeed(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? Double { Settings.shared.speed = v }
    }

    @objc private func toggleLoginItem() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "无法修改开机启动设置"
            a.informativeText = "\(error.localizedDescription)\n\n请确认 ScrollTuner 位于“应用程序”文件夹中；也可以在 系统设置 → 通用 → 登录项 中手动添加。"
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
    }

    @objc private func openAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
