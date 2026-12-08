import Cocoa
import ApplicationServices
import QuartzCore

// MARK: - ⌥ + Tab 窗口切换器（类似 Windows Alt+Tab / AltTab）

final class WindowSwitcher {
    static let shared = WindowSwitcher()

    private let panel: NSPanel
    private let container = NSView()
    private var tiles: [TileView] = []
    private var windows: [AppWindow] = []
    private var selectedIndex = 0
    private var cols = 1
    private var isActive = false
    private var isLoading = false
    private var pendingCommit = false
    private var pendingStep = 0
    private var generation = 0

    private init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 16
        fx.layer?.masksToBounds = true
        fx.layer?.borderWidth = 0.5
        fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        container.autoresizingMask = [.width, .height]
        fx.addSubview(container)
        panel.contentView = fx
    }

    /// 由 ScrollEngine 的 CGEventTap 调用，处理 ⌥+Tab 及切换期间的按键
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let s = Settings.shared
        guard s.enabled, s.altTab else {
            if isActive { dismiss(commit: false) }
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let hasOpt = flags.contains(.maskAlternate)
        let hasOther = !flags.intersection([.maskCommand, .maskControl]).isEmpty

        if type == .flagsChanged {
            if (isActive || isLoading) && !hasOpt {
                if isLoading {
                    pendingCommit = true
                } else {
                    dismiss(commit: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        // 触发：⌥ + Tab（或 ⌥ + Shift + Tab）
        if keyCode == 48 && hasOpt && !hasOther {
            let delta = flags.contains(.maskShift) ? -1 : 1
            if !isActive && !isLoading {
                begin(initialDelta: delta)
            } else if isLoading {
                pendingStep += delta
            } else {
                step(delta)
            }
            return nil
        }

        // 切换器打开时拦截导航与操作键
        if isActive || isLoading {
            switch keyCode {
            case 53: // Esc 取消
                dismiss(commit: false)
                return nil
            case 36: // Return 立即确认
                dismiss(commit: true)
                return nil
            case 123: // ←
                if isActive { step(-1) }
                return nil
            case 124: // →
                if isActive { step(1) }
                return nil
            case 126: // ↑
                if isActive { step(-cols) }
                return nil
            case 125: // ↓
                if isActive { step(cols) }
                return nil
            case 13 where hasOpt: // ⌥ + W 关闭选中窗口
                if isActive { closeSelected() }
                return nil
            default:
                break
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func begin(initialDelta: Int) {
        DockPreviewController.shared.hide()
        isLoading = true
        pendingCommit = false
        pendingStep = initialDelta
        generation += 1
        let gen = generation

        WindowRegistry.allWindowsAsync { [weak self] wins in
            guard let self, self.generation == gen else { return }
            self.isLoading = false
            let list = Array(wins.prefix(20))
            guard !list.isEmpty else {
                self.pendingCommit = false
                return
            }
            self.windows = list
            let count = list.count
            let idx = ((self.pendingStep % count) + count) % count
            self.selectedIndex = idx

            // 极快按了一下 ⌥+Tab 就松手：直接切过去，不闪弹窗
            if self.pendingCommit {
                self.pendingCommit = false
                WindowRegistry.focus(list[idx])
                return
            }
            self.showHUD(gen: gen)
        }
    }

    private func showHUD(gen: Int) {
        isActive = true
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main ?? NSScreen.screens[0]

        let inset: CGFloat = 14, gap: CGFloat = 10
        let tw = TileView.size.width, th = TileView.size.height
        let maxCols = max(1, min(5, Int((screen.frame.width * 0.86 - inset * 2 + gap) / (tw + gap))))
        cols = min(windows.count, maxCols)
        let rows = Int(ceil(Double(windows.count) / Double(cols)))
        let size = NSSize(
            width: inset * 2 + CGFloat(cols) * tw + CGFloat(max(cols - 1, 0)) * gap,
            height: inset * 2 + CGFloat(rows) * th + CGFloat(max(rows - 1, 0)) * gap
        )

        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        container.frame = NSRect(origin: .zero, size: size)

        for (i, w) in windows.enumerated() {
            let tile = TileView(info: w)
            let r = i / cols, c = i % cols
            // 最后一行居中对齐
            let itemsInRow = (r == rows - 1) ? (windows.count - r * cols) : cols
            let rowWidth = CGFloat(itemsInRow) * tw + CGFloat(max(itemsInRow - 1, 0)) * gap
            let rowStartX = (size.width - rowWidth) / 2
            tile.frame.origin = NSPoint(
                x: rowStartX + CGFloat(c) * (tw + gap),
                y: size.height - inset - th - CGFloat(r) * (th + gap)
            )
            tile.isSelected = (i == selectedIndex)
            tile.onClick = { [weak self] in
                self?.selectedIndex = i
                self?.dismiss(commit: true)
            }
            tile.onClose = { [weak self] in
                self?.selectedIndex = i
                self?.closeSelected()
            }
            container.addSubview(tile)
            tiles.append(tile)
        }

        let sf = screen.visibleFrame
        let origin = NSPoint(x: sf.midX - size.width / 2, y: sf.midY - size.height / 2)
        panel.alphaValue = 0
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.panel.animator().alphaValue = 1
        }

        let ids = windows.filter { !$0.minimized }.compactMap { $0.wid }
        ScreenCaptureCache.shared.captureThumbs(ids, maxSize: TileView.thumbSize) { [weak self] id, img in
            guard let self, self.generation == gen else { return }
            self.tiles.first { $0.info.wid == id }?.setThumbnail(img)
        }
    }

    private func step(_ delta: Int) {
        guard !windows.isEmpty else { return }
        if selectedIndex < tiles.count { tiles[selectedIndex].isSelected = false }
        let count = windows.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
        if selectedIndex < tiles.count { tiles[selectedIndex].isSelected = true }
    }

    private func closeSelected() {
        guard selectedIndex < windows.count else { return }
        let target = windows[selectedIndex]
        WindowRegistry.close(target)
        windows.remove(at: selectedIndex)
        if windows.isEmpty {
            dismiss(commit: false)
        } else {
            selectedIndex = min(selectedIndex, windows.count - 1)
            generation += 1
            showHUD(gen: generation)
        }
    }

    func dismiss(commit: Bool) {
        let target: AppWindow? = (commit && isActive && selectedIndex < windows.count) ? windows[selectedIndex] : nil
        isActive = false
        isLoading = false
        pendingCommit = false
        generation += 1
        let gen = generation

        if let target {
            WindowRegistry.focus(target)
        }

        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.panel.orderOut(nil)
        })
    }
}
