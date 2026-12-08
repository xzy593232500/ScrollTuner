import Cocoa
import ApplicationServices
import ScreenCaptureKit

// 私有但被广泛使用的 API：从 AX 窗口元素拿到 CGWindowID
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - 通用 AX 辅助函数

func axAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

func axBool(_ el: AXUIElement, _ attr: String) -> Bool {
    (axAttr(el, attr) as? Bool) ?? false
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

/// AX 坐标（左上角原点）→ Cocoa 坐标（左下角原点）
func cocoaRect(fromAX ax: CGRect) -> NSRect {
    let primaryH = NSScreen.screens.first?.frame.height ?? 0
    return NSRect(x: ax.minX, y: primaryH - ax.maxY, width: ax.width, height: ax.height)
}

/// Cocoa 鼠标坐标（左下角原点）→ CG/AX 坐标（左上角原点）
func cgPoint(fromCocoa p: NSPoint) -> CGPoint {
    let primaryH = NSScreen.screens.first?.frame.height ?? 0
    return CGPoint(x: p.x, y: primaryH - p.y)
}

// MARK: - 统一窗口模型

struct AppWindow {
    let app: NSRunningApplication
    let ax: AXUIElement?
    let wid: CGWindowID?
    let title: String
    let minimized: Bool
    let frame: CGRect
}

// MARK: - 窗口枚举与控制（程序坞预览 & ⌥+Tab 共用）

enum WindowRegistry {
    private static let queue = DispatchQueue(label: "com.xujiayi.scrolltuner.winreg", qos: .userInteractive)

    /// 异步枚举单个应用的全部窗口
    static func windowsAsync(for app: NSRunningApplication, completion: @escaping ([AppWindow]) -> Void) {
        queue.async {
            let res = windowsSync(for: app)
            DispatchQueue.main.async { completion(res) }
        }
    }

    /// 异步枚举所有正在运行应用的窗口（按从前到后的 Z-order 排序，用于 ⌥+Tab）
    static func allWindowsAsync(completion: @escaping ([AppWindow]) -> Void) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != myPID && !$0.isTerminated
        }
        let appByPID = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, $0) })

        queue.async {
            // 1. 通过 CGWindowList 拿到全局 Z-order（最前面在索引 0）
            var zRank: [CGWindowID: Int] = [:]
            var cgByPID: [pid_t: [CGWinInfo]] = [:]
            if let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                for (idx, w) in raw.enumerated() {
                    guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                          appByPID[pid] != nil else { continue }
                    let layer = w[kCGWindowLayer as String] as? Int ?? -1
                    guard layer == 0 else { continue }
                    if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
                    guard let wid = w[kCGWindowNumber as String] as? CGWindowID,
                          let bd = w[kCGWindowBounds as String] as? NSDictionary,
                          let r = CGRect(dictionaryRepresentation: bd),
                          r.width >= 80, r.height >= 50 else { continue }
                    zRank[wid] = idx
                    let name = (w[kCGWindowName as String] as? String) ?? ""
                    let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
                    cgByPID[pid, default: []].append(CGWinInfo(wid: wid, title: name, bounds: r, onScreen: onScreen))
                }
            }

            // 2. 合并各应用窗口
            var all: [AppWindow] = []
            for app in apps {
                let wins = mergeWindows(for: app, cgList: cgByPID[app.processIdentifier] ?? [])
                all.append(contentsOf: wins)
            }

            // 3. 按 Z-order 排序（未最小化优先按前到后，最小化排在后面）
            all.sort { a, b in
                if a.minimized != b.minimized { return !a.minimized }
                let ra = a.wid.flatMap { zRank[$0] } ?? Int.max
                let rb = b.wid.flatMap { zRank[$0] } ?? Int.max
                return ra < rb
            }

            DispatchQueue.main.async { completion(all) }
        }
    }

    private struct CGWinInfo {
        let wid: CGWindowID
        let title: String
        let bounds: CGRect
        let onScreen: Bool
    }

    static func windowsSync(for app: NSRunningApplication) -> [AppWindow] {
        let pid = app.processIdentifier
        var cgList: [CGWinInfo] = []
        if let raw = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in raw {
                guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner == pid else { continue }
                let layer = w[kCGWindowLayer as String] as? Int ?? -1
                guard layer == 0 else { continue }
                if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
                guard let wid = w[kCGWindowNumber as String] as? CGWindowID,
                      let bd = w[kCGWindowBounds as String] as? NSDictionary,
                      let r = CGRect(dictionaryRepresentation: bd),
                      r.width >= 80, r.height >= 50 else { continue }
                let name = (w[kCGWindowName as String] as? String) ?? ""
                let onScreen = (w[kCGWindowIsOnscreen as String] as? Bool) ?? false
                cgList.append(CGWinInfo(wid: wid, title: name, bounds: r, onScreen: onScreen))
            }
        }
        return mergeWindows(for: app, cgList: cgList)
    }

    private static func mergeWindows(for app: NSRunningApplication, cgList: [CGWinInfo]) -> [AppWindow] {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.2)
        var out: [AppWindow] = []
        var usedWIDs = Set<CGWindowID>()

        for w in WeChatZoom.axWindows(ax) {
            guard WeChatZoom.axString(w, kAXRoleAttribute) == "AXWindow" else { continue }
            let sub = WeChatZoom.axString(w, kAXSubroleAttribute) ?? ""
            guard let f = WeChatZoom.axFrame(w), f.width >= 150, f.height >= 100 else { continue }

            let hasClose = axAttr(w, kAXCloseButtonAttribute) != nil
            let hasMin = axAttr(w, kAXMinimizeButtonAttribute) != nil
            let rawTitle = WeChatZoom.axString(w, kAXTitleAttribute) ?? ""

            // 只保留真正的主窗口（标准窗口，或带标题且尺寸正常的对话框）；过滤浮层/面板/幽灵窗
            let isValidSubrole: Bool
            if sub == "AXStandardWindow" {
                isValidSubrole = true
            } else if sub == "AXDialog" {
                isValidSubrole = !rawTitle.isEmpty && f.width >= 220 && f.height >= 140
            } else if sub.isEmpty {
                isValidSubrole = hasClose && !rawTitle.isEmpty
            } else {
                isValidSubrole = false
            }
            guard isValidSubrole else { continue }
            guard hasClose || hasMin || !rawTitle.isEmpty else { continue }

            var wid: CGWindowID = 0
            var matchedID: CGWindowID? = _AXUIElementGetWindow(w, &wid) == .success && wid != 0 ? wid : nil
            if matchedID == nil {
                if let m = cgList.first(where: {
                    !usedWIDs.contains($0.wid) &&
                    abs($0.bounds.minX - f.minX) < 6 && abs($0.bounds.minY - f.minY) < 6 &&
                    abs($0.bounds.width - f.width) < 6 && abs($0.bounds.height - f.height) < 6
                }) {
                    matchedID = m.wid
                }
            }
            // 必须有真实的 WindowServer 窗口 ID，否则既无法截图预览也不是有效窗口
            guard let id = matchedID else { continue }
            usedWIDs.insert(id)

            var title = rawTitle
            if title.isEmpty, let cg = cgList.first(where: { $0.wid == id }) {
                title = cg.title
            }
            out.append(AppWindow(app: app, ax: w, wid: id, title: title,
                                 minimized: axBool(w, kAXMinimizedAttribute), frame: f))
        }
        return out
    }

    static func focus(_ w: AppWindow) {
        if let axWin = w.ax {
            if w.minimized {
                AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        }
        let axApp = AXUIElementCreateApplication(w.app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        w.app.activate()
        if let axWin = w.ax {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            }
        }
    }

    static func close(_ w: AppWindow) {
        guard let axWin = w.ax else { return }
        if let btn = axAttr(axWin, kAXCloseButtonAttribute), CFGetTypeID(btn) == AXUIElementGetTypeID() {
            AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
        }
    }
}

// MARK: - 共享截图与预热缓存（ScreenCaptureKit）

final class ScreenCaptureCache {
    static let shared = ScreenCaptureCache()
    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    private var thumbCache: [CGWindowID: CGImage] = [:]
    private var fullCache: [CGWindowID: CGImage] = [:]
    private var cachedContent: SCShareableContent?
    private var contentTimestamp: CFTimeInterval = 0

    private var thumbTask: Task<Void, Never>?
    private var fullTask: Task<Void, Never>?
    private var warmObserver: Any?

    func cachedThumb(_ id: CGWindowID) -> CGImage? { thumbCache[id] }
    func cachedFull(_ id: CGWindowID) -> CGImage? { fullCache[id] ?? thumbCache[id] }

    /// 启动事件驱动的缓存预热：仅在切换应用时顺手缓存，平时零定时唤醒、极低功耗
    func startWarming() {
        guard warmObserver == nil else { return }
        warmObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.scheduleWarm(for: app, delay: 0.45)
        }
        // 启动时先预热一次当前所有可见窗口
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.warmAllVisible()
        }
    }

    private func scheduleWarm(for app: NSRunningApplication, delay: TimeInterval) {
        guard Self.hasPermission,
              (Settings.shared.dockPreview || Settings.shared.altTab),
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            WindowRegistry.windowsAsync(for: app) { wins in
                let ids = wins.filter { !$0.minimized }.prefix(4).compactMap { $0.wid }
                self?.warmCapture(ids: Array(ids))
            }
        }
    }

    private func warmAllVisible() {
        guard Self.hasPermission, (Settings.shared.dockPreview || Settings.shared.altTab) else { return }
        WindowRegistry.allWindowsAsync { [weak self] wins in
            let ids = wins.filter { !$0.minimized }.prefix(12).compactMap { $0.wid }
            self?.warmCapture(ids: Array(ids))
        }
    }

    private func warmCapture(ids: [CGWindowID]) {
        guard !ids.isEmpty, Self.hasPermission else { return }
        Task(priority: .utility) {
            guard let content = await self.shareableContent(maxAge: 2.0) else { return }
            let map = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            for id in ids {
                guard let w = map[id] else { continue }
                if let img = await Self.captureOne(window: w, maxSize: CGSize(width: 210, height: 132), scale: 2.0) {
                    await MainActor.run { self.thumbCache[id] = img }
                }
            }
        }
    }

    /// 批量截取缩略图（带 2 秒 SCShareableContent 缓存，避免每次悬停重复 IPC 卡顿）
    func captureThumbs(_ ids: [CGWindowID], maxSize: CGSize,
                       completion: @escaping (CGWindowID, CGImage) -> Void) {
        thumbTask?.cancel()
        guard Self.hasPermission, !ids.isEmpty else { return }
        thumbTask = Task {
            guard let content = await self.shareableContent(maxAge: 1.5) else { return }
            if Task.isCancelled { return }
            let map = Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
            for id in ids {
                if Task.isCancelled { return }
                guard let w = map[id] else { continue }
                if let img = await Self.captureOne(window: w, maxSize: maxSize, scale: 2.0) {
                    if Task.isCancelled { return }
                    await MainActor.run {
                        self.thumbCache[id] = img
                        completion(id, img)
                    }
                }
            }
        }
    }

    /// 截取高清原尺寸画面（用于悬停 Aero Peek）
    func captureFull(_ id: CGWindowID, completion: @escaping (CGImage) -> Void) {
        fullTask?.cancel()
        guard Self.hasPermission else { return }
        fullTask = Task {
            guard let content = await self.shareableContent(maxAge: 1.5),
                  let w = content.windows.first(where: { $0.windowID == id })
            else { return }
            if Task.isCancelled { return }
            let maxSize = CGSize(width: min(w.frame.width, 1536), height: min(w.frame.height, 1080))
            if let img = await Self.captureOne(window: w, maxSize: maxSize, scale: 1.25) {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.fullCache[id] = img
                    completion(img)
                }
            }
        }
    }

    private func shareableContent(maxAge: CFTimeInterval) async -> SCShareableContent? {
        let now = CACurrentMediaTime()
        if let c = cachedContent, now - contentTimestamp < maxAge {
            return c
        }
        if let fresh = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
            cachedContent = fresh
            contentTimestamp = CACurrentMediaTime()
            return fresh
        }
        return cachedContent
    }

    private static func captureOne(window w: SCWindow, maxSize: CGSize, scale: CGFloat) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        let aspect = max(w.frame.width, 1) / max(w.frame.height, 1)
        var tw = maxSize.width, th = tw / aspect
        if th > maxSize.height { th = maxSize.height; tw = th * aspect }
        cfg.width = max(Int(tw * scale), 2)
        cfg.height = max(Int(th * scale), 2)
        cfg.scalesToFit = true
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true

        if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
            return img
        }
        cfg.ignoreShadowsSingleWindow = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }
}
