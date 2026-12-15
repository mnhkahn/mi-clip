import Cocoa
import Carbon
import ScreenCaptureKit
import UniformTypeIdentifiers

private let capture = CaptureController()
@_cdecl("clip_capture_start") public func captureStart() { capture.registerShortcut() }
@_cdecl("clip_capture_open") public func captureOpen() { capture.begin() }
@_cdecl("clip_capture_settings") public func captureSettings() { capture.settings() }
@_cdecl("clip_capture_stop") public func captureStop() { capture.stop() }

private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
private func paintControl(_ bounds: CGRect, title: String, pressed: Bool) {
    NSColor(white: pressed ? 0.32 : 0.22, alpha: 1).setFill()
    NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5).fill()
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white]
    let size = (title as NSString).size(withAttributes: attributes)
    (title as NSString).draw(at: CGPoint(x: max(4, (bounds.width-size.width)/2), y: (bounds.height-size.height)/2), withAttributes: attributes)
}
private final class CaptureButton: NSButton {
    override func draw(_ dirtyRect: NSRect) { paintControl(bounds, title: title, pressed: isHighlighted) }
}
private final class CaptureIconButton: NSButton {
    var tint: NSColor = .labelColor
    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted || state == .on {
            (state == .on ? NSColor.controlAccentColor.withAlphaComponent(0.25) : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        guard let image else { return }
        let rect = CGRect(x: bounds.midX-image.size.width/2, y: bounds.midY-image.size.height/2,
                          width: image.size.width, height: image.size.height)
        let context = NSGraphicsContext.current?.cgContext
        if image.isTemplate { context?.beginTransparencyLayer(auxiliaryInfo: nil) }
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        if image.isTemplate {
            tint.setFill()
            rect.fill(using: .sourceAtop)
            context?.endTransparencyLayer()
        }
    }
}

private final class CaptureStylePicker: NSObject {
    let button = CaptureIconButton()
    let popover = NSPopover()
    private let images: [NSImage]
    private let labels: [String]
    private let name: String
    private(set) var index: Int
    var onChange: (() -> Void)?

    init(_ name: String, labels: [String], index: Int = 0, draw: @escaping (Int, CGRect) -> Void) {
        self.name = name
        self.labels = labels
        self.index = index
        images = labels.indices.map { index in
            NSImage(size: CGSize(width: 26, height: 24), flipped: false) { rect in
                draw(index, rect)
                return true
            }
        }
        super.init()
        button.isBordered = false
        button.target = self; button.action = #selector(toggle)
        button.widthAnchor.constraint(equalToConstant: 36).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        updateButton()
        popover.behavior = .transient
    }

    private func updateButton() {
        button.image = images[index]
        let label = "\(name) · \(labels[index])"
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.needsDisplay = true
    }

    @objc private func toggle() {
        if popover.isShown { close(); return }
        let options = labels.indices.map { index in
            let option = CaptureIconButton(image: images[index], target: self, action: #selector(choose(_:)))
            option.isBordered = false
            option.tag = index
            option.toolTip = labels[index]; option.setAccessibilityLabel(labels[index])
            option.state = index == self.index ? .on : .off
            option.widthAnchor.constraint(equalToConstant: 32).isActive = true
            option.heightAnchor.constraint(equalToConstant: 30).isActive = true
            return option
        }
        let row = NSStackView(views: options)
        row.alignment = .centerY
        row.spacing = 3
        row.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        let controller = NSViewController()
        row.frame.size = row.fittingSize
        controller.view = row
        popover.contentViewController = controller
        popover.contentSize = row.frame.size
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }

    @objc private func choose(_ sender: NSButton) {
        close()
        index = sender.tag
        updateButton()
        onChange?()
    }

    func close() { popover.close() }
}
private func button(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
    let result = CaptureButton(title: title, target: target, action: action)
    result.bezelStyle = .rounded; return result
}
private func notify(_ message: String) {
    let alert = NSAlert(); alert.messageText = "Clip 截图"; alert.informativeText = message
    alert.runModal()
}
private func screenRect(_ screen: NSScreen) -> CGRect {
    let top = NSScreen.screens.first!.frame.maxY
    return CGRect(x: screen.frame.minX, y: top-screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
}
private func captureImage(screen: NSScreen, region: CGRect?, below: CGWindowID?, completion: @escaping (CGImage?) -> Void) {
    let rect = screenRect(screen)
    let requested = region.map { CGRect(x: rect.minX+$0.minX, y: rect.minY+$0.minY, width: $0.width, height: $0.height) } ?? rect
    if #available(macOS 14.0, *) {
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let identifier = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
                guard let display = content.displays.first(where: { $0.displayID == identifier }) else { completion(nil); return }
                let own = content.windows.filter { $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }
                let filter = SCContentFilter(display: display, excludingWindows: own)
                let config = SCStreamConfiguration()
                config.sourceRect = region ?? CGRect(origin: .zero, size: rect.size)
                config.width = Int(requested.width * screen.backingScaleFactor)
                config.height = Int(requested.height * screen.backingScaleFactor)
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                completion(image)
            } catch { completion(nil) }
        }
    } else {
        let image = CGWindowListCreateImage(requested, below == nil ? .optionOnScreenOnly : .optionOnScreenBelowWindow, below ?? kCGNullWindowID, [.bestResolution, .boundsIgnoreFraming])
        completion(image)
    }
}

private final class CaptureController: NSObject, NSWindowDelegate {
    var hotkey: EventHotKeyRef?
    var handler: EventHandlerRef?
    var overlays: [NSWindow] = []
    var toolbar: NSPanel?
    var editor: EditorController?
    var settingsWindow: NSWindow?
    var permissionWindow: NSWindow?
    var permissionStatus: NSTextField?
    var recorder: ShortcutRecorder?
    var settingStatus: NSTextField?
    var enabled: NSButton?
    var selectedView: SelectionView?
    var timer: Timer?
    var assembler: ScrollAssembler?
    var scrollMarks: [CaptureMark] = []
    var stableFrame: PixelFrame?
    var hudLabel: NSTextField?
    var preview: NSImageView?
    var sampling = false
    var previousApp: NSRunningApplication?
    var busy = false
    var capturing = false
    var recording = false
    var wakeObserver: NSObjectProtocol?
    var generation = 0
    var shortcutLabel: String { UserDefaults.standard.string(forKey: "capture.shortcutLabel") ?? "⌃⌘A" }
    func registerShortcut() {
        recording = false
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        if handler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == 0x434C4950, id.id == 1 else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async { capture.begin() }; return noErr
            }, 1, &event, nil, &handler)
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, !self.recording,
                      UserDefaults.standard.object(forKey: "capture.enabled") as? Bool != false else { return }
                self.registerShortcut()
            }
        }
        if UserDefaults.standard.object(forKey: "capture.enabled") as? Bool == false { settingStatus?.stringValue = "快捷键已关闭 · 可从菜单栏截图"; return }
        let key = UserDefaults.standard.object(forKey: "capture.key") as? UInt32 ?? UInt32(kVK_ANSI_A)
        let mods = UserDefaults.standard.object(forKey: "capture.mods") as? UInt32 ?? UInt32(controlKey | cmdKey)
        let result = RegisterEventHotKey(key, mods, EventHotKeyID(signature: 0x434C4950, id: 1), GetApplicationEventTarget(), 0, &hotkey)
        if result != noErr { hotkey = nil }
        settingStatus?.stringValue = result == noErr ? "\(shortcutLabel) 已启用" : "快捷键被占用或注册失败（\(result)），请修改或重试"
        if result != noErr && settingsWindow == nil {
            DispatchQueue.main.async { self.settings(); self.settingStatus?.stringValue = "\(self.shortcutLabel) 被占用或注册失败，请修改或重试" }
        }
    }
    func stop() {
        recording = false
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver); self.wakeObserver = nil }
        cancel(restoreFocus: false); if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
        settingsWindow?.delegate = nil; settingsWindow?.close(); settingsWindow = nil
        permissionWindow?.close(); permissionWindow = nil
    }
    func begin() {
        if busy {
            if let editor {
                editor.window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            if !overlays.isEmpty {
                overlays.forEach { $0.makeKeyAndOrderFront(nil) }
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            if assembler != nil {
                toolbar?.orderFrontRegardless()
                return
            }
            if capturing { return }
            busy = false
        }
        endRecording()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            showPermissionHelp()
            return
        }
        permissionWindow?.orderOut(nil)
        previousApp = NSWorkspace.shared.frontmostApplication
        busy = true; capturing = true; generation += 1
        let token = generation
        settingsWindow?.orderOut(nil)
        let screens = NSScreen.screens
        var images: [(NSScreen, CGImage)] = []
        func next(_ index: Int) {
            guard token == self.generation else { return }
            if index == screens.count {
                self.capturing = false
                guard !images.isEmpty else { self.cancel(restoreFocus: false); self.showPermissionHelp(captureFailed: true); return }
                for (screen, image) in images {
                    let panel = CapturePanel(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    panel.level = .screenSaver; panel.isOpaque = true; panel.hasShadow = false
                    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                    panel.isReleasedWhenClosed = false
                    let view = SelectionView(screen: screen, image: image, owner: self)
                    panel.contentView = view; self.overlays.append(panel)
                    panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
                }
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            captureImage(screen: screens[index], region: nil, below: nil) { image in
                if let image { images.append((screens[index], image)) }; next(index+1)
            }
        }
        next(0)
    }
    // Request access from this process so macOS identifies the running app.
    // The user still controls the system switch; never edit the TCC database.
    func showPermissionHelp(captureFailed: Bool = false) {
        if let permissionWindow {
            permissionWindow.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let panel = CapturePanel(contentRect: CGRect(x: 0, y: 0, width: 540, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "允许 Clip 截图"; panel.isReleasedWhenClosed = false
        let message = NSTextField(wrappingLabelWithString: captureFailed
            ? "暂时无法读取屏幕。请检查当前 Clip 的屏幕录制权限；如果已开启，可以先退出并重新打开 Clip。"
            : "Clip 已向 macOS 申请屏幕录制权限。打开授权设置后，开启 Clip 的开关；系统要求时退出并重新打开 Clip。")
        message.frame = CGRect(x: 20, y: 222, width: 500, height: 58); panel.contentView?.addSubview(message)
        let path = NSTextField(wrappingLabelWithString: "当前应用：\(Bundle.main.bundleURL.path)")
        path.isSelectable = true; path.font = .systemFont(ofSize: 11)
        path.frame = CGRect(x: 20, y: 174, width: 500, height: 42); panel.contentView?.addSubview(path)
        let hint = NSTextField(wrappingLabelWithString: "更新后旧授权可能失效。无需猜选哪个应用：点“定位当前 Clip”即可找到正在运行的这一份，必要时用它替换列表中的旧项。")
        hint.font = .systemFont(ofSize: 12); hint.frame = CGRect(x: 20, y: 112, width: 500, height: 55); panel.contentView?.addSubview(hint)
        for (title, action, x, width) in [
            ("打开授权设置", #selector(openScreenPermissionSettings), 20, 145),
            ("定位当前 Clip", #selector(revealCurrentApp), 175, 145),
            ("已允许，继续截图", #selector(resumeCapture), 330, 190)
        ] {
            let control = button(title, self, action)
            control.frame = CGRect(x: x, y: 70, width: width, height: 32); panel.contentView?.addSubview(control)
        }
        let repair = button("重新申请本应用授权", self, #selector(repairScreenPermission(_:)))
        repair.frame = CGRect(x: 20, y: 20, width: 170, height: 32); panel.contentView?.addSubview(repair)
        let status = NSTextField(wrappingLabelWithString: "仅在旧授权无法使用时重置 Clip 的屏幕录制授权。")
        status.font = .systemFont(ofSize: 11); status.frame = CGRect(x: 200, y: 14, width: 320, height: 42)
        panel.contentView?.addSubview(status); permissionStatus = status
        permissionWindow = panel; panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc func openScreenPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    @objc func revealCurrentApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
    @objc func resumeCapture() {
        guard CGPreflightScreenCaptureAccess() else {
            permissionStatus?.stringValue = "授权尚未生效。请开启 Clip 开关；若已开启，请退出并重新打开 Clip。"
            return
        }
        permissionWindow?.orderOut(nil); begin()
    }
    @objc func repairScreenPermission(_ sender: NSButton) {
        // Only a real installed app can reset its own entry. No global reset.
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier == "com.cyeam.miclip" else {
            permissionStatus?.stringValue = "请使用安装后的 Clip.app 申请授权。"; return
        }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "ScreenCapture", "com.cyeam.miclip"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        sender.isEnabled = false
        permissionStatus?.stringValue = "正在清理 Clip 的旧授权…"
        process.terminationHandler = { [weak self, weak sender] completed in
            let success = completed.terminationStatus == 0
            DispatchQueue.main.async {
                sender?.isEnabled = true
                guard let self else { return }
                guard success else {
                    self.permissionStatus?.stringValue = "无法重新申请，请在授权设置中替换旧 Clip。"; return
                }
                self.permissionStatus?.stringValue = "已清理 Clip 的旧授权。请重新允许；若未出现提示，请退出并重新打开 Clip 后截图。"
                _ = CGRequestScreenCaptureAccess()
                self.openScreenPermissionSettings()
            }
        }
        do { try process.run() } catch {
            sender.isEnabled = true
            permissionStatus?.stringValue = "无法重新申请，请在授权设置中替换旧 Clip。"
        }
    }
    func selected(_ view: SelectionView, replacing: Bool, resizeOffset: CGPoint) {
        guard let image = view.cropped(), let window = view.window else { return }
        if selectedView === view, let editor, !replacing {
            editor.updateRegion(image, selection: view.selection, offset: resizeOffset)
            return
        }
        editor?.removeInlineControls()
        if selectedView !== view { selectedView?.clearSelection() }
        selectedView = view
        editor = EditorController(image: image, overlay: view,
                                  onScroll: { [weak self] in self?.startScroll() },
                                  onClose: { [weak self] in self?.cancel() })
        window.makeKeyAndOrderFront(nil)
    }
    func showEditor(_ image: CGImage, marks: [CaptureMark] = []) {
        timer?.invalidate(); timer = nil; generation += 1
        overlays.forEach { $0.close() }; overlays.removeAll(); toolbar?.close(); toolbar = nil
        assembler = nil; stableFrame = nil; scrollMarks = []; selectedView = nil
        editor = EditorController(image: image, onClose: { [weak self] in self?.editor = nil; self?.busy = false })
        editor!.canvas.document.marks = marks
        editor!.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    @objc func startScroll() {
        guard let view = selectedView, let image = view.cropped() else { return }
        guard image.width * image.height <= ScrollAssembler.maxPixels else { notify("选区过大，请缩小选区。"); return }
        editor?.canvas.finishText()
        scrollMarks = editor?.canvas.document.marks ?? []
        // Transition to scrolling without ending the current capture session.
        editor?.removeInlineControls(); editor = nil
        assembler = ScrollAssembler(image); stableFrame = nil; sampling = false
        overlays.forEach { $0.orderOut(nil) }; toolbar?.close()
        let frame = view.screen.visibleFrame
        let panel = CapturePanel(contentRect: CGRect(x: frame.maxX-300, y: frame.minY+20, width: 280, height: 215), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "滚动截图 · 手动向下滚动"; panel.level = .floating; panel.isReleasedWhenClosed = false
        // Keep controls outside the selected area whenever possible; modern
        // capture explicitly excludes every Clip window.
        let label = NSTextField(wrappingLabelWithString: "缓慢向下滚动 · 完成后点击完成")
        label.frame = CGRect(x: 12, y: 164, width: 256, height: 42); panel.contentView?.addSubview(label); hudLabel = label
        let imageView = NSImageView(frame: CGRect(x: 12, y: 48, width: 256, height: 110)); imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = NSImage(cgImage: image, size: .zero); panel.contentView?.addSubview(imageView); preview = imageView
        let stack = NSStackView(views: [button("撤回", self, #selector(undoScroll)), button("完成", self, #selector(finishScroll)), button("取消", self, #selector(cancelAction))])
        stack.frame = CGRect(x: 12, y: 8, width: 256, height: 32); panel.contentView?.addSubview(stack)
        toolbar = panel; panel.orderFrontRegardless()
        previousApp?.activate(options: .activateIgnoringOtherApps) // Return focus for manual scrolling.
        panel.orderFrontRegardless()
        let token = generation
        timer = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: true) { [weak self] _ in self?.sample(token) }
    }
    func sample(_ token: Int) {
        guard token == generation, !sampling, let view = selectedView, assembler != nil else { return }
        sampling = true
        captureImage(screen: view.screen, region: view.selection, below: toolbar.map { CGWindowID($0.windowNumber) }) { [weak self] image in
            guard let self, token == self.generation, self.assembler != nil else { return }
            self.sampling = false
            guard let image else { self.hudLabel?.stringValue = "采集失败，请检查权限或取消"; return }
            let frame = PixelFrame(image)
            defer { self.stableFrame = frame }
            guard let previous = self.stableFrame, previous.difference(frame) < 1.5 else { return }
            switch self.assembler!.append(image) {
            case .unchanged: break
            case .appended(let height):
                self.hudLabel?.stringValue = "已截 \(height) 像素 · 继续向下滚动"
                self.preview?.image = NSImage(cgImage: self.assembler!.composed(), size: .zero)
            case .uncertain: self.hudLabel?.stringValue = "无法可靠拼接，请慢一点或返回上一位置；也可完成已有内容"
            case .limit: self.hudLabel?.stringValue = "已到长图容量上限，请点击完成"; self.timer?.invalidate()
            }
        }
    }
    @objc func undoScroll() {
        assembler?.undo(); stableFrame = nil
        if let assembler { preview?.image = NSImage(cgImage: assembler.composed(), size: .zero); hudLabel?.stringValue = "已撤回，请滚回最后保留的位置再继续" }
    }
    @objc func finishScroll() {
        guard let view = selectedView, assembler != nil else { return }
        timer?.invalidate(); timer = nil; generation += 1
        let token = generation
        hudLabel?.stringValue = "正在完成最后一帧…"
        captureImage(screen: view.screen, region: view.selection, below: toolbar.map { CGWindowID($0.windowNumber) }) { [weak self] image in
            guard let self, self.generation == token, self.assembler != nil else { return }
            if let image {
                let result = self.assembler!.append(image)
                if result == .uncertain { notify("最后一帧无法可靠拼接，将保留此前已完成的截图。") }
            }
            self.showEditor(self.assembler!.composed(), marks: self.scrollMarks)
        }
    }
    @objc func cancelAction() { cancel() }
    func cancel(restoreFocus: Bool = true) {
        let app = previousApp
        previousApp = nil
        generation += 1; timer?.invalidate(); timer = nil; sampling = false; capturing = false
        editor?.removeInlineControls()
        overlays.forEach { $0.close() }; overlays.removeAll(); toolbar?.close(); toolbar = nil
        if let editor, !editor.isInline { editor.window.close() }; editor = nil; selectedView = nil; assembler = nil; stableFrame = nil; scrollMarks = []; busy = false
        if restoreFocus { app?.activate(options: .activateIgnoringOtherApps) }
    }
    func settings() {
        if let settingsWindow { settingsWindow.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let panel = CapturePanel(contentRect: CGRect(x: 0, y: 0, width: 460, height: 205), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "截图快捷键"; panel.isReleasedWhenClosed = false
        let enable = NSButton(checkboxWithTitle: "启用全局截图快捷键", target: self, action: #selector(toggleShortcut))
        enable.state = UserDefaults.standard.object(forKey: "capture.enabled") as? Bool == false ? .off : .on
        enable.frame = CGRect(x: 20, y: 160, width: 400, height: 28); panel.contentView?.addSubview(enable); enabled = enable
        let record = ShortcutRecorder(frame: CGRect(x: 20, y: 110, width: 420, height: 38)); record.owner = self
        panel.contentView?.addSubview(record); recorder = record
        let status = NSTextField(wrappingLabelWithString: hotkey == nil ? "快捷键未注册，点击输入框修改或重试" : "\(shortcutLabel) 已启用")
        status.frame = CGRect(x: 20, y: 55, width: 420, height: 45); panel.contentView?.addSubview(status); settingStatus = status
        let retry = button("重试注册", self, #selector(retryShortcut)); retry.frame = CGRect(x: 20, y: 12, width: 110, height: 32); panel.contentView?.addSubview(retry)
        let hint = NSTextField(labelWithString: "先注册者优先；其他应用的监听可能无法检测。")
        hint.font = .systemFont(ofSize: 10); hint.frame = CGRect(x: 140, y: 18, width: 310, height: 20); panel.contentView?.addSubview(hint)
        panel.delegate = self
        settingsWindow = panel; panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func beginRecording() {
        recording = true
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        settingStatus?.stringValue = "请按新快捷键（包含 Command 或 Control）· Esc 取消"
    }
    func endRecording() {
        guard recording else { return }
        recording = false
        if settingsWindow?.firstResponder === recorder {
            settingsWindow?.makeFirstResponder(nil)
        }
        registerShortcut()
        recorder?.needsDisplay = true
    }
    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow { endRecording() }
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow {
            endRecording()
            if hotkey == nil && UserDefaults.standard.object(forKey: "capture.enabled") as? Bool != false {
                registerShortcut()
            }
        }
    }
    @objc func retryShortcut() { registerShortcut(); recorder?.needsDisplay = true }
    @objc func toggleShortcut() { UserDefaults.standard.set(enabled?.state == .on, forKey: "capture.enabled"); registerShortcut() }
    func shortcut(_ event: NSEvent) {
        if event.keyCode == 53 { endRecording(); return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) || flags.contains(.control), let key = event.charactersIgnoringModifiers, !key.isEmpty else { settingStatus?.stringValue = "请包含 Command 或 Control 修饰键"; return }
        var modifiers: UInt32 = 0; var label = ""
        if flags.contains(.control) { modifiers |= UInt32(controlKey); label += "⌃" }
        if flags.contains(.option) { modifiers |= UInt32(optionKey); label += "⌥" }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey); label += "⇧" }
        if flags.contains(.command) { modifiers |= UInt32(cmdKey); label += "⌘" }
        label += key.uppercased()
        UserDefaults.standard.set(UInt32(event.keyCode), forKey: "capture.key")
        UserDefaults.standard.set(modifiers, forKey: "capture.mods")
        UserDefaults.standard.set(label, forKey: "capture.shortcutLabel")
        recording = false
        if settingsWindow?.firstResponder === recorder { settingsWindow?.makeFirstResponder(nil) }
        registerShortcut(); recorder?.needsDisplay = true
    }
}

private final class ShortcutRecorder: NSView {
    weak var owner: CaptureController?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { owner?.beginRecording(); window?.makeFirstResponder(self); needsDisplay = true }
    override func resignFirstResponder() -> Bool { owner?.endRecording(); return super.resignFirstResponder() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { if window?.firstResponder === self { owner?.shortcut(event); return true }; return false }
    override func keyDown(with event: NSEvent) { owner?.shortcut(event) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        let label = "\(owner?.shortcutLabel ?? "")  · 点击后按新快捷键"
        (label as NSString).draw(at: CGPoint(x: 12, y: 10), withAttributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
    }
}

private final class SelectionOutline: NSView {
    weak var selectionView: SelectionView?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { selectionView?.drawOutline() }
}

private final class SelectionView: NSView {
    private enum Drag { case new, move, resize(Int, Int) }
    let screen: NSScreen
    let image: CGImage
    let outline = SelectionOutline()
    weak var owner: CaptureController?
    var selection = CGRect.zero
    private var start = CGPoint.zero
    private var original = CGRect.zero
    private var drag: Drag?
    private var didDrag = false
    private let handles = [(-1,-1), (0,-1), (1,-1), (-1,0), (1,0), (-1,1), (0,1), (1,1)]
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(screen: NSScreen, image: CGImage, owner: CaptureController) {
        self.screen = screen; self.image = image; self.owner = owner
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        outline.selectionView = self
        outline.frame = bounds; outline.autoresizingMask = [.width, .height]
        addSubview(outline)
        let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp, .mouseMoved, .cursorUpdate],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }
    private func dragMode(at point: CGPoint) -> Drag {
        if let (x, y) = handle(at: point) { return .resize(x, y) }
        return selection.contains(point) ? .move : .new
    }
    private func cursor(at point: CGPoint) -> NSCursor {
        if let drag {
            if case .move = drag { return .closedHand }
            return .crosshair
        }
        let hit = hitTest(convert(point, to: superview))
        if hit === self {
            if case .move = dragMode(at: point) { return .openHand }
            return .crosshair
        }
        if hit is EditorCanvas { return .crosshair }
        if hit is NSTextView { return .iBeam }
        return .arrow
    }
    override func cursorUpdate(with event: NSEvent) {
        cursor(at: convert(event.locationInWindow, from: nil)).set()
    }
    override func mouseMoved(with event: NSEvent) {
        cursorUpdate(with: event)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSImage(cgImage: image, size: bounds.size).draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        NSColor.black.withAlphaComponent(0.42).setFill()
        let path = NSBezierPath(rect: bounds)
        if !selection.isEmpty { path.appendRect(selection) }
        path.windingRule = .evenOdd; path.fill()
    }
    private func handlePoint(_ x: Int, _ y: Int) -> CGPoint {
        CGPoint(x: selection.midX + CGFloat(x) * selection.width/2,
                y: selection.midY + CGFloat(y) * selection.height/2)
    }
    private func handle(at point: CGPoint) -> (Int, Int)? {
        guard !selection.isEmpty else { return nil }
        return handles.min(by: { lhs, rhs in
            let a = handlePoint(lhs.0, lhs.1), b = handlePoint(rhs.0, rhs.1)
            return hypot(a.x-point.x, a.y-point.y) < hypot(b.x-point.x, b.y-point.y)
        }).flatMap { x, y in
            let center = handlePoint(x, y)
            return hypot(point.x-center.x, point.y-center.y) <= 7 ? (x, y) : nil
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        let local = convert(point, from: superview)
        // Keep the handles interactive even while an annotation tool is active.
        if hit is EditorCanvas, handle(at: local) != nil { return self }
        return hit
    }
    func drawOutline() {
        if selection.isEmpty {
            ("拖动框选截图区域 · Esc 取消" as NSString).draw(at: CGPoint(x: 24, y: 24), withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.white])
            return
        }
        NSColor.systemBlue.setStroke()
        let border = NSBezierPath(rect: selection); border.lineWidth = 1.5; border.stroke()
        for (x, y) in handles {
            let p = handlePoint(x, y)
            let dot = NSBezierPath(ovalIn: CGRect(x: p.x-3, y: p.y-3, width: 6, height: 6))
            NSColor.systemBlue.setFill(); dot.fill(); NSColor.white.setStroke(); dot.stroke()
        }
        let pixels = pixelRect()
        let text = "\(Int(pixels.width)) × \(Int(pixels.height))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black]
        let width = text.size(withAttributes: attrs).width+14
        let roomBelow = selection.maxY + EditorController.inlineBarHeight + 14 <= bounds.maxY
        let labelY = selection.minY >= 28 && roomBelow ? selection.minY-28 : selection.minY+7
        let label = CGRect(x: min(selection.minX, bounds.maxX-width), y: labelY, width: width, height: 21)
        NSColor.white.setFill(); NSBezierPath(roundedRect: label, xRadius: 4, yRadius: 4).fill()
        text.draw(at: CGPoint(x: label.minX+7, y: label.minY+3), withAttributes: attrs)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        start = convert(event.locationInWindow, from: nil); original = selection; didDrag = false
        drag = dragMode(at: start)
        cursorUpdate(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let location = convert(event.locationInWindow, from: nil)
        let point = CGPoint(x: min(max(0, location.x), bounds.width), y: min(max(0, location.y), bounds.height))
        didDrag = true
        owner?.editor?.setInlineVisible(false)
        let dx = point.x-start.x, dy = point.y-start.y
        switch drag {
        case .move:
            selection = original.offsetBy(dx: min(max(dx, -original.minX), bounds.width-original.maxX),
                                          dy: min(max(dy, -original.minY), bounds.height-original.maxY))
        case .resize(let x, let y):
            let left = x < 0 ? max(0, min(original.minX+dx, original.maxX-4)) : original.minX
            let right = x > 0 ? min(bounds.maxX, max(original.maxX+dx, original.minX+4)) : original.maxX
            let top = y < 0 ? max(0, min(original.minY+dy, original.maxY-4)) : original.minY
            let bottom = y > 0 ? min(bounds.maxY, max(original.maxY+dy, original.minY+4)) : original.maxY
            selection = CGRect(x: left, y: top, width: right-left, height: bottom-top)
        case .new:
            selection = CGRect(x: min(point.x,start.x), y: min(point.y,start.y), width: abs(point.x-start.x), height: abs(point.y-start.y))
        }
        needsDisplay = true; outline.needsDisplay = true
        cursorUpdate(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        defer {
            drag = nil
            cursorUpdate(with: event)
        }
        guard didDrag else { return }
        guard selection.width >= 4 && selection.height >= 4 else {
            selection = original; needsDisplay = true; outline.needsDisplay = true
            owner?.editor?.setInlineVisible(true)
            return
        }
        let pixels = pixelRect()
        let sx = CGFloat(image.width)/bounds.width, sy = CGFloat(image.height)/bounds.height
        selection = CGRect(x: pixels.minX/sx, y: pixels.minY/sy, width: pixels.width/sx, height: pixels.height/sy)
        var offset = CGPoint.zero
        if case .resize = drag {
            offset = CGPoint(x: (original.minX-selection.minX)*sx, y: (original.minY-selection.minY)*sy)
        }
        let replacing: Bool
        if case .new = drag { replacing = true } else { replacing = false }
        owner?.selected(self, replacing: replacing, resizeOffset: offset)
        needsDisplay = true; outline.needsDisplay = true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { owner?.cancel() }
        else if event.keyCode == 36, owner?.selectedView === self { owner?.editor?.copyImage() }
        else { super.keyDown(with: event) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard owner?.selectedView === self else { return false }
        return owner?.editor?.canvas.performKeyEquivalent(with: event) ?? false
    }
    func clearSelection() {
        selection = .zero; needsDisplay = true; outline.needsDisplay = true
    }
    private func pixelRect() -> CGRect {
        let sx = CGFloat(image.width)/bounds.width, sy = CGFloat(image.height)/bounds.height
        return CGRect(x: selection.minX*sx, y: selection.minY*sy, width: selection.width*sx, height: selection.height*sy).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    func cropped() -> CGImage? { image.cropping(to: pixelRect()) }
}

private final class EditorController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let canvas: EditorCanvas
    let scroll = NSScrollView()
    let onClose: () -> Void
    let onScroll: (() -> Void)?
    private static let palette: [NSColor] = [.systemRed, .systemYellow, .systemBlue, .black, .white]
    private static let strokes: [CGFloat] = [1, 3, 6]
    private static let fontSizes: [CGFloat] = [16, 24, 36, 48, 72]
    let colors = CaptureStylePicker("颜色", labels: ["红色", "黄色", "蓝色", "黑色", "白色"]) { index, rect in
        let swatch = NSBezierPath(ovalIn: rect.insetBy(dx: 4.5, dy: 3.5))
        EditorController.palette[index].setFill(); swatch.fill()
        NSColor.labelColor.withAlphaComponent(0.4).setStroke(); swatch.stroke()
    }
    let widths = CaptureStylePicker("线宽", labels: ["细框", "中框", "粗框"], index: 1) { index, rect in
        NSColor.labelColor.setFill()
        let width = EditorController.strokes[index]
        NSBezierPath(roundedRect: CGRect(x: rect.minX+2, y: rect.midY-width/2, width: rect.width-4, height: width),
                     xRadius: width/2, yRadius: width/2).fill()
    }
    let fonts = CaptureStylePicker("字号", labels: EditorController.fontSizes.map { String(Int($0)) }, index: 1) { index, rect in
        let title = "A" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: [11, 13, 16, 19, 22][index], weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let size = title.size(withAttributes: attributes)
        title.draw(at: CGPoint(x: rect.midX-size.width/2, y: rect.midY-size.height/2), withAttributes: attributes)
    }
    let isInline: Bool
    static let inlineBarHeight: CGFloat = 36
    private var inlineTools: NSVisualEffectView?
    private var toolButtons: [EditorCanvas.Tool: NSButton] = [:]
    init(image: CGImage, overlay: SelectionView? = nil, onScroll: (() -> Void)? = nil, onClose: @escaping () -> Void) {
        self.onClose = onClose; self.onScroll = onScroll
        isInline = overlay != nil
        canvas = EditorCanvas(image: image)
        window = overlay?.window ?? CapturePanel(contentRect: CGRect(x: 0, y: 0, width: 960, height: 700), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        canvas.owner = self
        for picker in [colors, widths, fonts] { picker.onChange = { [weak self] in self?.styleChanged() } }
        if let overlay {
            installInlineControls(in: overlay)
            return
        }
        window.title = "截图标注"; window.isReleasedWhenClosed = false; window.delegate = self
        window.minSize = CGSize(width: 850, height: 400)
        window.appearance = NSAppearance(named: .darkAqua)
        let root = window.contentView!
        let redact = button("打码", self, #selector(redactTool))
        redact.toolTip = "拖动框选，用不透明黑色遮挡内容"
        var controls: [NSView] = [button("选择", self, #selector(selectTool)), button("画框", self, #selector(rectTool)), button("文字", self, #selector(textTool)), redact, colors.button, widths.button, fonts.button, button("撤销", self, #selector(undo)), button("重做", self, #selector(redo)), button("−", self, #selector(zoomOut)), button("+", self, #selector(zoomIn))]
        if onScroll != nil { controls.append(button("滚动截图", self, #selector(scrollCapture))) }
        controls += [button("复制", self, #selector(copyImage)), button("保存", self, #selector(saveImage))]
        // Keep annotation and output controls on separate rows. A single row
        // depends on AppKit's platform-specific intrinsic control widths and
        // can detach or clip buttons when the editor is narrowed.
        let annotationTools = NSStackView(views: Array(controls.prefix(7)))
        let outputTools = NSStackView(views: Array(controls.dropFirst(7)))
        for row in [annotationTools, outputTools] {
            row.spacing = 6; row.detachesHiddenViews = false
            row.heightAnchor.constraint(equalToConstant: 34).isActive = true
        }
        let tools = NSStackView(views: [annotationTools, outputTools])
        tools.orientation = .vertical; tools.alignment = .leading
        tools.detachesHiddenViews = false
        tools.spacing = 6; tools.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tools)
        scroll.translatesAutoresizingMaskIntoConstraints = false; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.backgroundColor = NSColor(white: 0.10, alpha: 1)
        scroll.documentView = canvas; root.addSubview(scroll)
        NSLayoutConstraint.activate([tools.topAnchor.constraint(equalTo: root.topAnchor, constant: 8), tools.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8), tools.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -8), scroll.topAnchor.constraint(equalTo: tools.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        canvas.setZoom(min(1, 900 / CGFloat(image.width)))
        window.center(); window.makeFirstResponder(canvas)
    }
    private func installInlineControls(in overlay: SelectionView) {
        let bar = NSVisualEffectView()
        bar.material = .popover; bar.blendingMode = .withinWindow; bar.state = .active
        bar.wantsLayer = true; bar.layer?.cornerRadius = 8; bar.layer?.masksToBounds = true
        func icon(_ symbol: String, _ title: String, _ action: Selector, tool: EditorCanvas.Tool? = nil, tint: NSColor? = nil) -> NSButton {
            let control = CaptureIconButton(title: title, target: self, action: action)
            control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
            control.imagePosition = .imageOnly
            control.toolTip = title; control.setAccessibilityLabel(title)
            control.tint = tint ?? .labelColor
            control.isBordered = false
            if let tool {
                control.setButtonType(.toggle)
                toolButtons[tool] = control
            }
            control.widthAnchor.constraint(equalToConstant: 31).isActive = true
            control.heightAnchor.constraint(equalToConstant: 28).isActive = true
            return control
        }
        let tools = NSStackView(views: [
            icon("viewfinder", "移动选区或标注", #selector(selectTool), tool: .select),
            icon("rectangle", "画框", #selector(rectTool), tool: .rectangle),
            icon("textformat", "文字", #selector(textTool), tool: .text),
            icon("rectangle.fill", "打码", #selector(redactTool), tool: .redact),
            colors.button, widths.button, fonts.button,
            icon("arrow.uturn.backward", "撤销", #selector(undo)),
            icon("arrow.uturn.forward", "重做", #selector(redo)),
            icon("rectangle.portrait.on.rectangle.portrait", "滚动截图", #selector(scrollCapture)),
            icon("arrow.down.to.line", "保存", #selector(saveImage)),
            icon("xmark", "取消", #selector(closeEditing), tint: .systemRed),
            icon("checkmark", "完成并复制", #selector(copyImage), tint: .systemGreen),
        ])
        tools.alignment = .centerY
        tools.spacing = 2
        tools.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 5)
        bar.addSubview(tools)
        let size = tools.fittingSize
        bar.frame.size = CGSize(width: size.width, height: Self.inlineBarHeight)
        tools.frame = CGRect(x: 0, y: (bar.bounds.height-size.height)/2, width: size.width, height: size.height)
        overlay.addSubview(canvas, positioned: .below, relativeTo: overlay.outline)
        overlay.addSubview(bar)
        inlineTools = bar
        updateRegion(canvas.document.image, selection: overlay.selection, offset: .zero)
        selectTool()
    }
    func updateRegion(_ image: CGImage, selection: CGRect, offset: CGPoint) {
        canvas.finishText()
        canvas.document.replaceImage(image, offset: offset)
        canvas.zoom = selection.width / CGFloat(image.width)
        canvas.frame = selection; canvas.needsDisplay = true
        if let bar = inlineTools, let bounds = canvas.superview?.bounds {
            let gap: CGFloat = 7
            let x = max(bounds.minX+gap, min(selection.maxX-bar.frame.width, bounds.maxX-bar.frame.width-gap))
            let below = selection.maxY+gap
            let above = selection.minY-bar.frame.height-gap
            let y = below+bar.frame.height <= bounds.maxY-gap ? below
                : max(bounds.minY+gap, above)
            bar.setFrameOrigin(CGPoint(x: x, y: y))
        }
        setInlineVisible(true)
    }
    func setInlineVisible(_ visible: Bool) {
        if !visible {
            canvas.finishText()
            closeStylePickers()
        }
        canvas.isHidden = !visible; inlineTools?.isHidden = !visible
    }
    func removeInlineControls() {
        guard isInline else { return }
        closeStylePickers()
        canvas.finishText()
        canvas.removeFromSuperview(); inlineTools?.removeFromSuperview()
    }
    private func closeStylePickers() {
        for picker in [colors, widths, fonts] { picker.close() }
    }
    func windowWillClose(_ notification: Notification) { closeStylePickers(); onClose() }
    @objc func closeEditing() { if isInline { onClose() } else { window.close() } }
    private func setTool(_ tool: EditorCanvas.Tool) {
        canvas.finishText(); canvas.tool = tool
        for (kind, control) in toolButtons { control.state = kind == tool ? .on : .off }
        window.makeFirstResponder(canvas)
    }
    @objc func selectTool() { setTool(.select) }
    @objc func rectTool() { setTool(.rectangle) }
    @objc func textTool() { setTool(.text) }
    @objc func redactTool() { setTool(.redact) }
    @objc func scrollCapture() { onScroll?() }
    private func styleChanged() {
        canvas.finishText()
        canvas.color = Self.palette[colors.index]
        canvas.stroke = Self.strokes[widths.index]
        canvas.fontSize = Self.fontSizes[fonts.index]
        if let index = canvas.selected {
            canvas.document.checkpoint()
            canvas.document.marks[index].color = canvas.color
            canvas.document.marks[index].lineWidth = canvas.stroke
            canvas.document.marks[index].fontSize = canvas.fontSize
            canvas.needsDisplay = true
        }
    }
    @objc func undo() { canvas.finishText(); canvas.document.undo(); canvas.selected = nil; canvas.needsDisplay = true }
    @objc func redo() { canvas.finishText(); canvas.document.redo(); canvas.selected = nil; canvas.needsDisplay = true }
    @objc func zoomIn() { canvas.finishText(); canvas.setZoom(min(3, canvas.zoom * 1.25)) }
    @objc func zoomOut() { canvas.finishText(); canvas.setZoom(max(0.05, canvas.zoom / 1.25)) }
    @objc func copyImage() {
        canvas.finishText()
        let bitmap = canvas.document.render()
        guard var data = bitmap.representation(using: .png, properties: [:]) else { notify("无法生成图片"); return }
        if data.count > 32 * 1024 * 1024 {
            let alert = NSAlert(); alert.messageText = "图片超过 32 MiB 同步上限"; alert.informativeText = "可以缩小后复制，或取消并保存原图。"; alert.addButton(withTitle: "缩小并复制"); alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn, let original = bitmap.cgImage else { return }
            var scale: CGFloat = 0.75
            repeat {
                let width = max(1, Int(CGFloat(original.width)*scale)), height = max(1, Int(CGFloat(original.height)*scale))
                guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                ctx.interpolationQuality = .high; ctx.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let scaled = ctx.makeImage(), let encoded = NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:]) else { return }
                data = encoded; scale *= 0.75
            } while data.count > 32 * 1024 * 1024 && scale > 0.01
        }
        guard data.count <= 32 * 1024 * 1024 else { notify("图片过大，请保存原图"); return }
        let item = NSPasteboardItem(); item.setData(data, forType: .png)
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.writeObjects([item]) {
            if isInline { onClose() } else { window.title = "截图已复制 · 可在已连接设备取用" }
        } else { notify("写入剪贴板失败") }
    }
    @objc func saveImage() {
        canvas.finishText()
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]; panel.nameFieldStringValue = "截图-\(Int(Date().timeIntervalSince1970)).png"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                guard let data = self.canvas.document.render().representation(using: .png, properties: [:]) else { throw NSError(domain: "Capture", code: 1) }
                try data.write(to: url, options: .atomic)
                if self.isInline { self.onClose() } else { self.window.title = "截图已保存" }
            } catch { notify("保存失败：\(error.localizedDescription)") }
        }
    }
}

private final class EditorCanvas: NSView {
    enum Tool { case select, rectangle, text, redact }
    var document: CaptureDocument
    weak var owner: EditorController?
    var tool: Tool = .rectangle
    var selected: Int?
    var color: NSColor = .systemRed
    var stroke: CGFloat = 3
    var fontSize: CGFloat = 24
    var zoom: CGFloat = 1
    var start = CGPoint.zero
    var original = CGRect.zero
    var resizing = false
    var dragging = false
    var textView: NSTextView?
    var textIndex: Int?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(image: CGImage) { document = CaptureDocument(image: image); super.init(frame: CGRect(x: 0, y: 0, width: image.width, height: image.height)) }
    required init?(coder: NSCoder) { fatalError() }
    func setZoom(_ value: CGFloat) { zoom = value; frame.size = CGSize(width: CGFloat(document.image.width)*zoom, height: CGFloat(document.image.height)*zoom); needsDisplay = true }
    func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(0, p.x/zoom), CGFloat(document.image.width)), y: min(max(0, p.y/zoom), CGFloat(document.image.height)))
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState(); context.scaleBy(x: zoom, y: zoom)
        let imageRect = CGRect(x: 0, y: 0, width: document.image.width, height: document.image.height)
        NSImage(cgImage: document.image, size: imageRect.size).draw(in: imageRect, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        for (index, mark) in document.marks.enumerated() where index != textIndex { drawMark(mark) }
        if let selected, document.marks.indices.contains(selected) {
            let rect = document.marks[selected].rect
            NSColor.systemBlue.setStroke(); let path = NSBezierPath(rect: rect.insetBy(dx: -3/zoom, dy: -3/zoom)); path.lineWidth = 1/zoom; path.stroke()
            NSColor.systemBlue.setFill(); NSBezierPath(rect: CGRect(x: rect.maxX-4/zoom, y: rect.maxY-4/zoom, width: 8/zoom, height: 8/zoom)).fill()
        }
        context.restoreGState()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === self, owner?.isInline == true, tool == .select {
            let local = convert(point, from: superview)
            let pixel = CGPoint(x: local.x/zoom, y: local.y/zoom)
            if mark(at: pixel) == nil { return nil }
        }
        return hit
    }
    private func mark(at point: CGPoint) -> Int? {
        document.marks.indices.reversed().first { document.marks[$0].rect.insetBy(dx: -8/zoom, dy: -8/zoom).contains(point) }
    }
    override func mouseDown(with event: NSEvent) {
        finishText(); window?.makeFirstResponder(self); start = location(event); dragging = false
        if tool == .select {
            selected = mark(at: start)
            if let selected {
                if event.clickCount == 2 && document.marks[selected].kind == .text { editText(selected); return }
                original = document.marks[selected].rect
                resizing = CGRect(x: original.maxX-12/zoom, y: original.maxY-12/zoom, width: 24/zoom, height: 24/zoom).contains(start)
                document.checkpoint(); dragging = true
            }
        } else if tool == .text {
            document.checkpoint()
            document.marks.append(CaptureMark(kind: .text, rect: CGRect(x: start.x, y: start.y, width: min(360, CGFloat(document.image.width)-start.x), height: min(180, CGFloat(document.image.height)-start.y)), color: color, fontSize: fontSize))
            selected = document.marks.count-1; editText(selected!, checkpoint: false)
        } else {
            document.checkpoint(); document.marks.append(CaptureMark(kind: tool == .redact ? .redact : .rectangle, rect: CGRect(origin: start, size: .zero), color: color, lineWidth: stroke))
            selected = document.marks.count-1; dragging = true
        }
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging, let selected else { return }; let p = location(event)
        if tool == .rectangle || tool == .redact { document.marks[selected].rect = CGRect(x: min(start.x,p.x), y: min(start.y,p.y), width: abs(start.x-p.x), height: abs(start.y-p.y)) }
        else if resizing { document.marks[selected].rect.size = CGSize(width: max(4,p.x-original.minX), height: max(4,p.y-original.minY)) }
        else {
            document.marks[selected].rect = original.offsetBy(dx: min(max(p.x-start.x,-original.minX),CGFloat(document.image.width)-original.maxX), dy: min(max(p.y-start.y,-original.minY),CGFloat(document.image.height)-original.maxY))
        }
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        if dragging, let selected, document.marks[selected].rect.width < 2 || document.marks[selected].rect.height < 2 { document.marks.remove(at: selected); self.selected = nil }
        dragging = false; needsDisplay = true
    }
    func editText(_ index: Int, checkpoint: Bool = true) {
        if checkpoint { document.checkpoint() }; textIndex = index
        let mark = document.marks[index]
        let text = NSTextView(frame: CGRect(x: mark.rect.minX*zoom, y: mark.rect.minY*zoom, width: max(40,mark.rect.width*zoom), height: max(40,mark.rect.height*zoom)))
        text.string = mark.text; text.font = .systemFont(ofSize: mark.fontSize*zoom); text.textColor = mark.color
        text.backgroundColor = NSColor(white: 0.1, alpha: 0.85); text.isRichText = false; text.isVerticallyResizable = false; text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        addSubview(text); textView = text; window?.makeFirstResponder(text); needsDisplay = true
    }
    func finishText() {
        guard let textView, let index = textIndex else { return }
        textView.unmarkText()
        document.marks[index].text = textView.string
        let mark = document.marks[index]
        let size = (mark.text as NSString).boundingRect(with: CGSize(width: mark.rect.width, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: mark.fontSize)]).size
        document.marks[index].rect.size.height = min(CGFloat(document.image.height)-mark.rect.minY, max(mark.fontSize+4, ceil(size.height)+4))
        textView.removeFromSuperview(); self.textView = nil; textIndex = nil
        if document.marks[index].text.isEmpty { document.marks.remove(at: index); selected = nil }
        needsDisplay = true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command),
              window?.firstResponder === self ||
              (owner?.isInline == true && window?.firstResponder is SelectionView) else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": owner?.copyImage()
        case "s": owner?.saveImage()
        case "z": if event.modifierFlags.contains(.shift) { owner?.redo() } else { owner?.undo() }
        default: return false
        }; return true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {
            if let selected { document.checkpoint(); document.marks.remove(at: selected); self.selected = nil; needsDisplay = true }
        } else if event.keyCode == 53 { owner?.closeEditing() }
        else if event.keyCode == 36, owner?.isInline == true { owner?.copyImage() }
        else { super.keyDown(with: event) }
    }
}

#if CAPTURE_TEST
func captureRunUITests(image: CGImage, output: URL) throws {
    func mouse(_ type: NSEvent.EventType, in view: NSView, at point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    let controller = CaptureController()
    controller.busy = true
    let selection = SelectionView(screen: NSScreen.main!, image: image, owner: controller)
    let overlay = CapturePanel(contentRect: CGRect(x: 0, y: 0, width: 720, height: 540), styleMask: [.borderless], backing: .buffered, defer: false)
    overlay.level = .screenSaver
    overlay.isReleasedWhenClosed = false; overlay.contentView = selection
    selection.frame.size = CGSize(width: 720, height: 540)
    controller.overlays = [overlay]
    func dragSelection(from start: CGPoint, to end: CGPoint) {
        selection.mouseDown(with: mouse(.leftMouseDown, in: selection, at: start))
        if start != end { selection.mouseDragged(with: mouse(.leftMouseDragged, in: selection, at: end)) }
        selection.mouseUp(with: mouse(.leftMouseUp, in: selection, at: end))
    }
    func expectHover(_ cursor: NSCursor, at point: CGPoint) {
        overlay.sendEvent(mouse(.mouseMoved, in: selection, at: point))
        precondition(NSCursor.current === cursor, "unexpected hover cursor at \(point)")
    }
    dragSelection(from: CGPoint(x: 60, y: 60), to: CGPoint(x: 60, y: 60))
    precondition(controller.editor == nil, "an empty click must not capture")
    dragSelection(from: CGPoint(x: 120, y: 60), to: CGPoint(x: 540, y: 360))
    let inline = controller.editor!
    let inlineCanvas = inline.canvas
    let bar = selection.subviews.compactMap { $0 as? NSVisualEffectView }.first!
    overlay.contentView!.layoutSubtreeIfNeeded()
    let buttons = (bar.subviews.first as! NSStackView).arrangedSubviews
    precondition(buttons.allSatisfy { abs($0.convert($0.bounds, to: bar).midY - bar.bounds.midY) <= 0.5 },
                 "the tool buttons must share the toolbar's vertical center: \(buttons.map { $0.convert($0.bounds, to: bar).midY }) vs \(bar.bounds.midY)")
    precondition(inline.window === overlay && inlineCanvas.superview === selection,
                 "the editor must stay on the screenshot overlay")
    precondition(inlineCanvas.document.image.width == 140 && inlineCanvas.document.image.height == 100)
    precondition(controller.overlays.count == 1 && controller.busy)
    precondition(inline.onScroll != nil && controller.selectedView === selection)
    precondition(selection.bounds.contains(bar.frame) && bar.frame.minY > selection.selection.maxY)
    let movePoint = CGPoint(x: 250, y: 190)
    precondition(selection.hitTest(selection.convert(movePoint, to: selection.superview)) === selection, "unmarked pixels must let the user move the selection")
    expectHover(.crosshair, at: CGPoint(x: 60, y: 60))
    expectHover(.crosshair, at: CGPoint(x: selection.selection.minX, y: selection.selection.midY))
    expectHover(.arrow, at: CGPoint(x: bar.frame.minX+2, y: bar.frame.midY))
    expectHover(.openHand, at: movePoint)
    let moveEnd = CGPoint(x: 265, y: 205)
    selection.mouseDown(with: mouse(.leftMouseDown, in: selection, at: movePoint))
    precondition(NSCursor.current === NSCursor.closedHand)
    selection.mouseDragged(with: mouse(.leftMouseDragged, in: selection, at: moveEnd))
    precondition(NSCursor.current === NSCursor.closedHand)
    selection.mouseUp(with: mouse(.leftMouseUp, in: selection, at: moveEnd))
    precondition(NSCursor.current === NSCursor.openHand)
    precondition(controller.editor === inline && selection.selection.origin == CGPoint(x: 135, y: 75))
    expectHover(.crosshair, at: CGPoint(x: 125, y: 190))
    expectHover(.openHand, at: CGPoint(x: 545, y: 190))
    inline.rectTool()
    expectHover(.crosshair, at: moveEnd)
    inline.widths.popover.animates = false
    inline.widths.button.performClick(nil)
    precondition(inline.widths.popover.isShown, "stroke previews must open on the capture overlay")
    let strokes = (inline.widths.popover.contentViewController!.view as! NSStackView).arrangedSubviews
    (strokes[2] as! NSButton).performClick(nil)
    precondition(!inline.widths.popover.isShown)
    let markStart = CGPoint(x: 60, y: 60), markEnd = CGPoint(x: 180, y: 120)
    inlineCanvas.mouseDown(with: mouse(.leftMouseDown, in: inlineCanvas, at: markStart))
    inlineCanvas.mouseDragged(with: mouse(.leftMouseDragged, in: inlineCanvas, at: markEnd))
    inlineCanvas.mouseUp(with: mouse(.leftMouseUp, in: inlineCanvas, at: markEnd))
    precondition(inlineCanvas.document.marks.first?.rect == CGRect(x: 20, y: 20, width: 40, height: 20))
    precondition(inlineCanvas.document.marks.first?.lineWidth == 6, "the chosen stroke preview must apply to new marks")
    let leftHandle = CGPoint(x: selection.selection.minX, y: selection.selection.midY)
    precondition(selection.hitTest(selection.convert(leftHandle, to: selection.superview)) === selection, "resize handles must work even while drawing")
    dragSelection(from: leftHandle, to: CGPoint(x: leftHandle.x-30, y: leftHandle.y))
    precondition(inlineCanvas.document.image.width == 150)
    precondition(inlineCanvas.document.marks.first?.rect.origin == CGPoint(x: 30, y: 20),
                 "resizing must keep existing marks over the same screen pixels")
    inline.undo(); precondition(inlineCanvas.document.marks.isEmpty)
    inline.redo(); precondition(inlineCanvas.document.marks.first?.rect.minX == 30)
    overlay.displayIfNeeded()
    if let preview = selection.bitmapImageRepForCachingDisplay(in: selection.bounds) {
        selection.cacheDisplay(in: selection.bounds, to: preview)
        try preview.representation(using: .png, properties: [:])?.write(
            to: output.deletingLastPathComponent().appendingPathComponent("inline-capture.png"))
    }
    inline.selectTool()
    dragSelection(from: CGPoint(x: 240, y: 240), to: CGPoint(x: 240, y: 390))
    precondition(selection.bounds.contains(bar.frame) && bar.frame.maxY < selection.selection.minY,
                 "the toolbar must move above a selection near the bottom edge")
    inline.closeEditing()
    precondition(!controller.busy && controller.editor == nil && controller.selectedView == nil && controller.overlays.isEmpty)

    var scrollRequested = false
    let editor = EditorController(image: image, onScroll: { scrollRequested = true }, onClose: {})
    editor.window.setContentSize(CGSize(width: 960, height: 700))
    editor.window.makeKeyAndOrderFront(nil)
    editor.scrollCapture(); precondition(scrollRequested)
    editor.redactTool()
    let canvas = editor.canvas
    canvas.mouseDown(with: mouse(.leftMouseDown, in: canvas, at: CGPoint(x: 100, y: 90)))
    canvas.mouseDragged(with: mouse(.leftMouseDragged, in: canvas, at: CGPoint(x: 30, y: 30)))
    canvas.mouseUp(with: mouse(.leftMouseUp, in: canvas, at: CGPoint(x: 30, y: 30)))
    precondition(canvas.document.marks.count == 1 && canvas.document.marks[0].kind == .redact)
    precondition(canvas.document.marks[0].rect == CGRect(x: 30, y: 30, width: 70, height: 60))
    // Changing the text/frame color must never make redaction transparent.
    editor.colors.popover.animates = false
    editor.colors.button.performClick(nil)
    precondition(editor.colors.popover.isShown)
    let swatches = (editor.colors.popover.contentViewController!.view as! NSStackView).arrangedSubviews
    (swatches[4] as! NSButton).performClick(nil)
    precondition(editor.colors.index == 4 && canvas.color == .white, "selecting a swatch must update the annotation color")
    precondition(!editor.colors.popover.isShown, "selecting a swatch must close the palette")
    let redacted = PixelFrame(canvas.document.render().cgImage!)
    let original = PixelFrame(image)
    for y in 0..<image.height { for x in 0..<image.width {
        let i = (y * image.width + x) * 4
        if (30..<100).contains(x) && (30..<90).contains(y) {
            precondition(Array(redacted.bytes[i..<i+4]) == [0, 0, 0, 255], "exported redaction must fully cover the source pixels")
        } else {
            precondition(redacted.bytes[i..<i+4] == original.bytes[i..<i+4], "redaction must preserve pixels outside its bounds")
        }
    } }
    editor.undo(); editor.undo(); precondition(canvas.document.marks.isEmpty)
    editor.redo(); precondition(canvas.document.marks[0].kind == .redact)
    editor.canvas.document.marks = [
        CaptureMark(kind: .rectangle, rect: CGRect(x: 20, y: 20, width: 160, height: 60), color: .systemRed),
        CaptureMark(kind: .text, rect: CGRect(x: 20, y: 110, width: 210, height: 60), text: "截图 Test", color: .white),
        CaptureMark(kind: .redact, rect: CGRect(x: 30, y: 85, width: 120, height: 20))
    ]
    editor.canvas.selected = 1
    editor.canvas.editText(1)
    editor.canvas.textView!.string = "中文输入\n第二行"
    editor.canvas.finishText()
    precondition(editor.canvas.document.marks[1].text == "中文输入\n第二行")
    editor.undo(); precondition(editor.canvas.document.marks[1].text == "截图 Test")
    editor.redo(); precondition(editor.canvas.document.marks[1].text == "中文输入\n第二行")
    editor.canvas.setZoom(2)
    precondition(editor.canvas.frame.width == CGFloat(image.width)*2)
    editor.window.contentView!.layoutSubtreeIfNeeded()
    let toolbar = editor.window.contentView!.subviews.compactMap { $0 as? NSStackView }.first!
    for width: CGFloat in [850, 960, 1200, 850] {
        editor.window.setContentSize(CGSize(width: width, height: 700))
        editor.window.contentView!.layoutSubtreeIfNeeded()
        let root = editor.window.contentView!
        // Half a point allows AppKit's subpixel rounding at row boundaries.
        let visibleBounds = root.bounds.insetBy(dx: -0.5, dy: -0.5)
        var controlCount = 0
        for row in toolbar.arrangedSubviews.compactMap({ $0 as? NSStackView }) {
            for control in row.arrangedSubviews {
                controlCount += 1
                let rect = control.convert(control.bounds, to: root)
                precondition(control.superview === row && !control.isHidden && control.frame.width >= control.fittingSize.width - 0.5 && control.frame.height > 0 && visibleBounds.contains(rect), "all editor controls must remain visible and fit at window width \(width): \(control), frame \(rect), content \(root.bounds)")
            }
        }
        precondition(controlCount == 14, "no editor tools may be detached when the window shrinks")
        precondition(editor.scroll.frame.maxY <= toolbar.frame.minY + 0.5, "the toolbar must not overlap the image")
    }
    editor.window.displayIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    let view = editor.window.contentView!
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
    try rep.representation(using: .png, properties: [:])!.write(to: output)
    editor.window.close()
    // Register a rarely used test chord twice. The second registration must
    // fail rather than stealing the first registration; release our own ref.
    var first: EventHotKeyRef?, second: EventHotKeyRef?
    let mods = UInt32(cmdKey | controlKey | optionKey | shiftKey)
    let result = RegisterEventHotKey(UInt32(kVK_F19), mods, EventHotKeyID(signature: 0x54455354, id: 100), GetApplicationEventTarget(), 0, &first)
    if result == noErr {
        defer { if let first { UnregisterEventHotKey(first) }; if let second { UnregisterEventHotKey(second) } }
        precondition(RegisterEventHotKey(UInt32(kVK_F19), mods, EventHotKeyID(signature: 0x54455354, id: 101), GetApplicationEventTarget(), 0, &second) != noErr)
    }

    // Recording a shortcut must automatically restore the global hotkey when
    // cancelled by Esc or when the settings window loses focus.
    let defaults = UserDefaults.standard
    let savedKeys = ["capture.enabled", "capture.key", "capture.mods", "capture.shortcutLabel"]
    let savedDefaults = Dictionary(uniqueKeysWithValues: savedKeys.map { ($0, defaults.object(forKey: $0)) })
    defer {
        for (key, value) in savedDefaults {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
    defaults.set(true, forKey: "capture.enabled")
    defaults.set(UInt32(kVK_F18), forKey: "capture.key")
    defaults.set(mods, forKey: "capture.mods")
    defaults.set("⌃⌥⇧⌘F18", forKey: "capture.shortcutLabel")
    let shortcutController = CaptureController()
    defer { shortcutController.stop() }
    shortcutController.registerShortcut()
    if shortcutController.hotkey != nil {
        shortcutController.settings()
        shortcutController.beginRecording()
        precondition(shortcutController.recording && shortcutController.hotkey == nil, "recording must temporarily unregister the hotkey")
        shortcutController.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: shortcutController.settingsWindow))
        precondition(!shortcutController.recording && shortcutController.hotkey != nil, "losing focus during recording must restore the global hotkey")
        shortcutController.beginRecording()
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: shortcutController.settingsWindow!.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        shortcutController.shortcut(esc)
        precondition(!shortcutController.recording && shortcutController.hotkey != nil, "pressing Esc during recording must restore the global hotkey")
    }
    print("PASS: inline toolbar, movable selection, resize with annotations and undo, close cleanup, scroll entry, opaque redaction pixels and undo/redo, native editor layout, Chinese multiline text commit, zoom, non-stealing hotkey registration and recording recovery")
}
#endif
