import Cocoa
import ApplicationServices
import QuartzCore

// MARK: - 可靠的程序坞悬停追踪器（鼠标命中检测，不依赖易失效的 Dock AXObserver）

final class DockHoverTracker {
    static let shared = DockHoverTracker()
    var onHover: ((NSRunningApplication?, CGRect) -> Void)?

    private var moveMonitor: Any?
    private var clickMonitor: Any?
    private var lastCheck: CFTimeInterval = 0
    private var lastReportedPID: pid_t?
    private var dockPID: pid_t = 0
    private var dockAX: AXUIElement?

    // 单击已激活应用图标最小化（再点一次缩回去）
    private var pendingHideApp: NSRunningApplication?
    private var mouseDownPoint: NSPoint = .zero
    private var mouseDownTime: CFTimeInterval = 0

    // 拖文件到程序坞图标悬停 1 秒自动切出应用
    // 使用左键按下期间的定时轮询（Finder 拖拽会话会吞掉全局 leftMouseDragged 事件，定时轮询不受影响）
    private var startedDragInDock = false
    private var dragPollTimer: Timer?
    private var dragHoverPID: pid_t?
    private var dragHoverStart: CFTimeInterval = 0
    private var dragActivatedPID: pid_t?

    func start() {
        if moveMonitor == nil {
            moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                self?.handleMouseMove()
            }
        }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
                self?.handleDockClick(e)
            }
        }
    }

    private func startDragPolling() {
        stopDragPolling()
        guard Settings.shared.enabled, Settings.shared.dockDragActivate, !startedDragInDock else { return }
        dragPollTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.pollDragOverDock()
        }
    }

    private func stopDragPolling() {
        dragPollTimer?.invalidate()
        dragPollTimer = nil
        dragHoverPID = nil
        dragHoverStart = 0
        dragActivatedPID = nil
    }

    private func pollDragOverDock() {
        // 鼠标左键已松开（即使 Finder 吞掉了 leftMouseUp 也能可靠结束）
        guard (NSEvent.pressedMouseButtons & 1) != 0 else {
            stopDragPolling()
            return
        }
        guard Settings.shared.enabled, Settings.shared.dockDragActivate else { return }

        let pt = NSEvent.mouseLocation
        guard let (app, _) = hitDockApp(atCocoa: pt) else {
            dragHoverPID = nil
            dragHoverStart = 0
            dragActivatedPID = nil
            return
        }

        let pid = app.processIdentifier
        // 已在前台且有可见窗口，或本次悬停已激活过
        if pid == dragActivatedPID { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid &&
           !app.isHidden && hasVisibleWindow(pid: pid) {
            dragHoverPID = pid
            dragActivatedPID = pid
            return
        }

        let now = CACurrentMediaTime()
        if pid != dragHoverPID {
            dragHoverPID = pid
            dragHoverStart = now
            return
        }

        if now - dragHoverStart >= 1.0 {
            dragActivatedPID = pid
            activateForDrop(app)
        }
    }

    private func activateForDrop(_ app: NSRunningApplication) {
        DockPreviewController.shared.hide()
        if app.isHidden { app.unhide() }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        app.activate()

        // 如果窗口被最小化或关到后台（如微信），先尝试取消最小化，再发送系统 reopen 事件唤起主窗口
        if !hasVisibleWindow(pid: app.processIdentifier) {
            WindowRegistry.windowsAsync(for: app) { wins in
                if let first = wins.first(where: { $0.minimized }) ?? wins.first {
                    WindowRegistry.focus(first)
                }
            }
            if let url = app.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            }
        }
    }

    private func handleDockClick(_ event: NSEvent) {
        let pt = NSEvent.mouseLocation

        if event.type == .leftMouseDown {
            stopDragPolling()
            pendingHideApp = nil
            let hit = hitDockApp(atCocoa: pt)
            startedDragInDock = (hit != nil)

            if !startedDragInDock {
                startDragPolling()
            }

            guard Settings.shared.enabled, Settings.shared.dockClickToggle else { return }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty, let (app, _) = hit else { return }
            // 仅当该应用当前已经在最前台且至少有一个可见窗口时，才记录为“再次点击最小化”
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
                  !app.isHidden,
                  hasVisibleWindow(pid: app.processIdentifier) else { return }
            pendingHideApp = app
            mouseDownPoint = pt
            mouseDownTime = CACurrentMediaTime()
        } else if event.type == .leftMouseUp {
            stopDragPolling()
            startedDragInDock = false
            guard Settings.shared.enabled, Settings.shared.dockClickToggle else {
                pendingHideApp = nil
                return
            }
            guard let app = pendingHideApp else { return }
            pendingHideApp = nil
            let dist = hypot(pt.x - mouseDownPoint.x, pt.y - mouseDownPoint.y)
            let dt = CACurrentMediaTime() - mouseDownTime
            // 排除拖拽图标或长按菜单，仅响应干脆的单击
            guard dist < 8 && dt < 0.45 else { return }
            DockPreviewController.shared.hide()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
                // 最小化该应用的可见主窗口，走系统原生的神奇效果/缩放动画
                WindowRegistry.windowsAsync(for: app) { wins in
                    let visible = wins.filter { !$0.minimized }
                    for w in visible {
                        guard let axWin = w.ax else { continue }
                        let err = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                        if err != .success,
                           let btn = axAttr(axWin, kAXMinimizeButtonAttribute),
                           CFGetTypeID(btn) == AXUIElementGetTypeID() {
                            AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                        }
                    }
                }
            }
        }
    }

    private func hasVisibleWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return false }
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner == pid else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            guard let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd),
                  r.width >= 100, r.height >= 80 else { continue }
            return true
        }
        return false
    }

    private func hitDockApp(atCocoa pt: NSPoint) -> (NSRunningApplication, CGRect)? {
        guard isNearAnyScreenEdge(pt, margin: 130) else { return nil }
        guard let dockAX = currentDockAX() else { return nil }
        let cg = cgPoint(fromCocoa: pt)
        guard isDockVisible(at: cg, cocoaPoint: pt, dockPID: dockPID) else { return nil }
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(dockAX, Float(cg.x), Float(cg.y), &el) == .success,
              let hit = el,
              WeChatZoom.axString(hit, kAXSubroleAttribute) == "AXApplicationDockItem",
              let app = resolveRunningApp(from: hit) else { return nil }
        return (app, WeChatZoom.axFrame(hit) ?? .zero)
    }

    private func handleMouseMove() {
        let now = CACurrentMediaTime()
        guard now - lastCheck >= 0.035 else { return }
        lastCheck = now

        guard Settings.shared.dockPreview, Settings.shared.enabled else { return }
        let pt = NSEvent.mouseLocation

        guard let (app, frame) = hitDockApp(atCocoa: pt) else {
            if lastReportedPID != nil {
                lastReportedPID = nil
                onHover?(nil, .zero)
            }
            return
        }

        let pid = app.processIdentifier
        if pid != lastReportedPID {
            lastReportedPID = pid
            onHover?(app, frame)
        }
    }

    private func isDockVisible(at cgPt: CGPoint, cocoaPoint: NSPoint, dockPID: pid_t) -> Bool {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cocoaPoint) }) else { return false }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screenCG = CGRect(
            x: screen.frame.minX,
            y: primaryH - screen.frame.maxY,
            width: screen.frame.width,
            height: screen.frame.height
        )
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? pid_t, owner == dockPID else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            // 程序坞栏本身位于 kCGDockWindowLevel (20)
            guard layer >= 18 && layer <= 25 else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            guard let bd = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bd) else { continue }
            let visible = r.intersection(screenCG)
            // 排除藏在屏幕外/只露 1-2px 感应边的隐藏状态
            if visible.width >= 40 && visible.height >= 20 && visible.contains(cgPt) {
                return true
            }
        }
        return false
    }

    private func isNearAnyScreenEdge(_ pt: NSPoint, margin: CGFloat) -> Bool {
        for s in NSScreen.screens {
            let f = s.frame
            if f.contains(pt) {
                if pt.y - f.minY <= margin || pt.x - f.minX <= margin || f.maxX - pt.x <= margin {
                    return true
                }
            }
        }
        return false
    }

    private func currentDockAX() -> AXUIElement? {
        if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            if dock.processIdentifier != dockPID || dockAX == nil {
                dockPID = dock.processIdentifier
                let ax = AXUIElementCreateApplication(dockPID)
                AXUIElementSetMessagingTimeout(ax, 0.1)
                dockAX = ax
            }
            return dockAX
        }
        return nil
    }

    private func resolveRunningApp(from item: AXUIElement) -> NSRunningApplication? {
        // 1. 通过 URL 匹配 bundleURL 或 bundleIdentifier（兼容 Safari 等 Cryptex 路径应用）
        if let urlRef = axAttr(item, kAXURLAttribute), CFGetTypeID(urlRef) == CFURLGetTypeID() {
            let url = (urlRef as! CFURL) as URL
            let std = url.standardizedFileURL.resolvingSymlinksInPath()
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == std
            }) {
                return app
            }
            if let bid = Bundle(url: url)?.bundleIdentifier,
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                return app
            }
        }
        // 2. 兜底：通过图标标题匹配 localizedName（兼容访达等系统应用）
        if let title = WeChatZoom.axString(item, kAXTitleAttribute), !title.isEmpty {
            if let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular && $0.localizedName == title
            }) {
                return app
            }
        }
        return nil
    }
}

// MARK: - 临时前端预览浮窗（Windows Aero Peek 逻辑）

final class PeekOverlay: NSPanel {
    private let imageView = NSImageView()
    private var generation = 0
    private var isShowing = false

    init() {
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: true)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        imageView.imageScaling = .scaleAxesIndependently
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 10
        imageView.layer?.masksToBounds = true
        imageView.layer?.borderWidth = 0.5
        imageView.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        contentView = imageView
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(window: AppWindow) {
        guard let wid = window.wid, ScreenCaptureCache.hasPermission else { return }
        let targetFrame = cocoaRect(fromAX: window.frame)
        guard targetFrame.width >= 80, targetFrame.height >= 50 else { return }

        generation += 1
        let gen = generation

        if let cached = ScreenCaptureCache.shared.cachedFull(wid) {
            present(image: cached, frame: targetFrame)
        }
        if !window.minimized {
            ScreenCaptureCache.shared.captureFull(wid) { [weak self] img in
                guard let self, self.generation == gen else { return }
                self.present(image: img, frame: targetFrame)
            }
        }
    }

    private func present(image: CGImage, frame: NSRect) {
        imageView.image = NSImage(cgImage: image, size: frame.size)
        setFrame(frame, display: true)
        if !isShowing {
            isShowing = true
            alphaValue = 0
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = 1
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                self.animator().alphaValue = 1
            }
        }
    }

    func hide(immediate: Bool = false) {
        generation += 1
        let gen = generation
        guard isShowing || isVisible else { return }
        isShowing = false
        if immediate {
            alphaValue = 0
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.orderOut(nil)
        })
    }
}

// MARK: - 固定高度横向滚动预览条

final class HorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard let doc = documentView, doc.frame.width > contentView.bounds.width + 1 else {
            super.scrollWheel(with: event)
            return
        }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX : event.scrollingDeltaY
        let step = event.hasPreciseScrollingDeltas ? delta : delta * 18
        var origin = contentView.bounds.origin
        let maxX = max(0, doc.frame.width - contentView.bounds.width)
        origin.x = min(max(origin.x - step, 0), maxX)
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
    }
}

final class PreviewPanel: NSPanel {
    let scrollView = HorizontalScrollView()
    let documentView = NSView()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        level = .popUpMenu
        isFloatingPanel = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 0.5
        fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.verticalScrollElasticity = .none
        scrollView.autoresizingMask = [.width, .height]
        scrollView.documentView = documentView
        fx.addSubview(scrollView)

        contentView = fx
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class TileView: NSView {
    static let thumbSize = CGSize(width: 210, height: 132)
    static let size = CGSize(width: thumbSize.width + 16, height: thumbSize.height + 16 + 24)

    let info: AppWindow
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    private let imageView = NSImageView()
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    var isSelected = false { didSet { updateHighlight() } }
    private var hovering = false { didSet { updateHighlight(); onHover?(hovering) } }

    init(info: AppWindow) {
        self.info = info
        super.init(frame: NSRect(origin: .zero, size: TileView.size))
        wantsLayer = true
        layer?.cornerRadius = 8

        let appIcon = info.app.icon
        let W = TileView.size.width, H = TileView.size.height

        iconView.frame = NSRect(x: 8, y: H - 8 - 16, width: 16, height: 16)
        iconView.image = appIcon?.copy() as? NSImage
        addSubview(iconView)

        label.frame = NSRect(x: 30, y: H - 8 - 17, width: W - 30 - 30, height: 17)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        let t = info.title.isEmpty ? (info.app.localizedName ?? "（无标题）") : info.title
        label.stringValue = info.minimized ? "\(t)（已最小化）" : t
        label.toolTip = t
        addSubview(label)

        closeButton.frame = NSRect(x: W - 8 - 18, y: H - 8 - 18, width: 18, height: 18)
        closeButton.bezelStyle = .regularSquare
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭")
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.isHidden = true
        closeButton.toolTip = "关闭窗口"
        addSubview(closeButton)

        imageView.frame = NSRect(x: 8, y: 8, width: TileView.thumbSize.width, height: TileView.thumbSize.height)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = 5
        imageView.layer?.masksToBounds = true
        imageView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.18).cgColor
        addSubview(imageView)

        if let id = info.wid, let img = ScreenCaptureCache.shared.cachedThumb(id) {
            setThumbnail(img)
        } else {
            let fallback = appIcon?.copy() as? NSImage
            fallback?.size = NSSize(width: 56, height: 56)
            imageView.image = fallback
            imageView.imageScaling = .scaleNone
        }
        if info.minimized { imageView.alphaValue = 0.6 }

        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    func setThumbnail(_ cg: CGImage) {
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    private func updateHighlight() {
        if isSelected {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.32).cgColor
            layer?.borderWidth = 1.5
            layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        } else if hovering {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
        } else {
            layer?.backgroundColor = nil
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
        closeButton.isHidden = !((hovering || isSelected) && info.ax != nil)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onClick?() }
    }
    @objc private func closeTapped() { onClose?() }
}

// MARK: - 程序坞预览控制器

final class DockPreviewController {
    static let shared = DockPreviewController()

    private let panel = PreviewPanel()
    private let peek = PeekOverlay()
    private var tiles: [TileView] = []
    private var currentApp: NSRunningApplication?
    private var hoveredPID: pid_t?
    private var showWork: DispatchWorkItem?
    private var peekShowWork: DispatchWorkItem?
    private var peekHideWork: DispatchWorkItem?
    private var monitorTimer: Timer?
    private var outsideSince: CFTimeInterval?
    private var generation = 0
    private var isShowing = false
    private var clickMonitor: Any?
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        DockHoverTracker.shared.onHover = { [weak self] app, frame in self?.hover(app, frame) }
        DockHoverTracker.shared.start()
        ScreenCaptureCache.shared.startWarming()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.isShowing else { return }
            if !self.panel.frame.contains(NSEvent.mouseLocation) { self.hide() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.hide()
        }
    }

    private func hover(_ app: NSRunningApplication?, _ frame: CGRect) {
        showWork?.cancel()
        hoveredPID = app?.processIdentifier
        guard Settings.shared.dockPreview, Settings.shared.enabled, let app else { return }
        if isShowing && currentApp?.processIdentifier == app.processIdentifier { return }
        let delay = isShowing ? 0.03 : 0.16
        let work = DispatchWorkItem { [weak self] in self?.requestShow(app, itemFrame: frame) }
        showWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func requestShow(_ app: NSRunningApplication, itemFrame: CGRect) {
        generation += 1
        let gen = generation
        WindowRegistry.windowsAsync(for: app) { [weak self] wins in
            guard let self, self.generation == gen else { return }
            self.render(app: app, wins: Array(wins.prefix(30)), itemFrame: itemFrame, gen: gen)
        }
    }

    private func render(app: NSRunningApplication, wins: [AppWindow], itemFrame: CGRect, gen: Int) {
        guard !wins.isEmpty else { hide(); return }
        currentApp = app
        cancelPeek(immediate: false)

        let screen = screenFor(itemFrame)
        let inset: CGFloat = 10, gap: CGFloat = 8
        let tw = TileView.size.width, th = TileView.size.height
        let fixedHeight = th + inset * 2
        let contentWidth = inset * 2 + CGFloat(wins.count) * tw + CGFloat(max(wins.count - 1, 0)) * gap
        let panelWidth = min(contentWidth, screen.frame.width - 40)
        let panelSize = NSSize(width: panelWidth, height: fixedHeight)

        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        panel.documentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: fixedHeight)
        panel.scrollView.contentView.scroll(to: .zero)

        for (i, w) in wins.enumerated() {
            let tile = TileView(info: w)
            tile.frame.origin = NSPoint(x: inset + CGFloat(i) * (tw + gap), y: inset)
            tile.onClick = { [weak self] in
                self?.cancelPeek(immediate: true)
                WindowRegistry.focus(w)
                self?.hide()
            }
            tile.onClose = { [weak self] in
                self?.cancelPeek(immediate: true)
                WindowRegistry.close(w)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard let self, self.isShowing, self.generation == gen else { return }
                    self.requestShow(app, itemFrame: itemFrame)
                }
            }
            tile.onHover = { [weak self] hovering in
                self?.handleTileHover(w, hovering: hovering)
            }
            panel.documentView.addSubview(tile)
            tiles.append(tile)
        }

        let targetOrigin = origin(for: panelSize, itemFrame: itemFrame, screen: screen)
        let targetFrame = NSRect(origin: targetOrigin, size: panelSize)
        panel.scrollView.frame = NSRect(origin: .zero, size: panelSize)

        if !isShowing {
            isShowing = true
            panel.alphaValue = 0
            panel.setFrame(targetFrame, display: true)
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.panel.animator().alphaValue = 1
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.10
                self.panel.animator().alphaValue = 1
            }
        }

        startMonitor()

        let ids = wins.filter { !$0.minimized }.compactMap { $0.wid }
        ScreenCaptureCache.shared.captureThumbs(ids, maxSize: TileView.thumbSize) { [weak self] id, img in
            guard let self, self.generation == gen else { return }
            self.tiles.first { $0.info.wid == id }?.setThumbnail(img)
        }
    }

    private func handleTileHover(_ window: AppWindow, hovering: Bool) {
        guard Settings.shared.dockPeek else { return }
        if hovering {
            peekHideWork?.cancel()
            peekShowWork?.cancel()
            let delay = peek.isVisible ? 0.02 : 0.10
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isShowing else { return }
                self.peek.show(window: window)
            }
            peekShowWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            peekShowWork?.cancel()
            peekHideWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.peek.hide(immediate: false)
            }
            peekHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
        }
    }

    private func cancelPeek(immediate: Bool) {
        peekShowWork?.cancel()
        peekHideWork?.cancel()
        peek.hide(immediate: immediate)
    }

    func hide() {
        showWork?.cancel()
        cancelPeek(immediate: false)
        currentApp = nil
        monitorTimer?.invalidate()
        monitorTimer = nil
        outsideSince = nil

        generation += 1
        let gen = generation
        guard isShowing || panel.isVisible else { return }
        isShowing = false

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.panel.orderOut(nil)
        })
    }

    private func startMonitor() {
        outsideSince = nil
        guard monitorTimer == nil else { return }
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self else { return }
            let inPanel = self.panel.frame.insetBy(dx: -8, dy: -8).contains(NSEvent.mouseLocation)
            if inPanel || self.hoveredPID != nil {
                self.outsideSince = nil
            } else {
                let now = CACurrentMediaTime()
                if self.outsideSince == nil { self.outsideSince = now }
                if now - self.outsideSince! > 0.22 { self.hide() }
            }
        }
    }

    private func screenFor(_ axFrame: CGRect) -> NSScreen {
        let r = cocoaRect(fromAX: axFrame)
        let c = NSPoint(x: r.midX, y: r.midY)
        return NSScreen.screens.first { $0.frame.contains(c) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func origin(for size: NSSize, itemFrame: CGRect, screen: NSScreen) -> NSPoint {
        let item = cocoaRect(fromAX: itemFrame)
        let sf = screen.frame
        let dB = item.minY - sf.minY, dL = item.minX - sf.minX, dR = sf.maxX - item.maxX
        var o: NSPoint
        if dB <= dL && dB <= dR {
            o = NSPoint(x: item.midX - size.width / 2, y: item.maxY + 6)
        } else if dL < dR {
            o = NSPoint(x: item.maxX + 6, y: item.midY - size.height / 2)
        } else {
            o = NSPoint(x: item.minX - 6 - size.width, y: item.midY - size.height / 2)
        }
        o.x = min(max(o.x, sf.minX + 8), sf.maxX - size.width - 8)
        o.y = min(max(o.y, sf.minY + 8), sf.maxY - size.height - 8)
        return o
    }
}
