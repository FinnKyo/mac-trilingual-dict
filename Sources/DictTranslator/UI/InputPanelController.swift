import AppKit
import SwiftUI

/// 输入翻译窗：⌥A 输入、截图 / ⌥D / 划词的结果都显示在这里（划词时跟着选区，其余在屏幕右上角）
@MainActor
final class InputPanelController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = InputPanelController()

    let vm = LookupViewModel()
    @Published var pinned = false
    @Published var statusMessage: String?
    @Published var focusToken = 0
    /// 下一次聚焦输入框时把光标放在末尾（划词、截图带入文字时，方便直接修改）；否则保持全选
    private(set) var caretAtEnd = false

    static let width: CGFloat = 480
    private var width: CGFloat { Self.width }
    /// 标题栏 + 输入框 + 状态行的实时测量高度（随多行输入动态变化，避免硬编码导致底部裁切）
    private var chromeHeight: CGFloat = 90
    private let preferredResultHeight: CGFloat = 520
    /// 结果区最大高度：不超过 520，且保证整个窗口不超出屏幕
    @Published private(set) var resultMaxHeight: CGFloat = 520
    private lazy var panel: FloatingPanel = makePanel()
    private var hasPositioned = false

    /// 窗口哪条边固定：窗口随内容变高时往另一侧长
    private enum Anchor {
        case top(CGFloat)      // 顶边固定，向下长（屏幕右上角、选区下方、拖动之后）
        case bottom(CGFloat)   // 底边固定，向上长（选区上方）
    }
    private var anchor: Anchor = .top(0)
    private var originX: CGFloat = 0
    private var visibleFrame: NSRect = .zero
    /// 屏幕在当前位置允许的最大总高度
    private var rawAvailableHeight: CGFloat = 650
    /// 结合结果区上限后的窗口最大高度
    private var availableHeight: CGFloat {
        min(rawAvailableHeight, chromeHeight + preferredResultHeight)
    }
    /// 程序自己移动窗口时 windowDidMove 也会触发，要和用户拖动区分开
    private var isPlacing = false
    /// 窗口显示期间监听其他 App 里的鼠标点击，点到窗口外就收起
    private var outsideClickMonitor: Any?

    var isVisible: Bool { panel.isVisible }

    /// 输入法正在组字（拼音、假名还没上屏）
    var isComposingText: Bool {
        (panel.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    private func makePanel() -> FloatingPanel {
        let p = FloatingPanel(size: NSSize(width: width, height: 120))
        p.delegate = self
        p.onCancel = { [weak self] in self?.close() }
        p.level = .floating
        let root = InputTranslatorView(controller: self, vm: vm)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        p.contentView = hosting
        return p
    }

    func toggle() {
        if panel.isVisible, panel.isKeyWindow { close() } else { show() }
    }

    /// selection：划词时的选区（或小图标）位置，窗口跟着它走；为 nil（快捷键、截图、菜单）时放在屏幕右上角。
    /// 窗口固定（pinned）后保持用户放的位置
    func show(text: String? = nil, status: String? = nil, caretAtEnd: Bool = false, near selection: NSRect? = nil) {
        statusMessage = status
        self.caretAtEnd = caretAtEnd
        if !(pinned && hasPositioned) {
            if let selection { place(near: selection) } else { placeTopRight() }
            hasPositioned = true
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        startOutsideClickMonitor()
        if let text {
            vm.lookup(text)
        } else {
            // 上次关闭窗口时还没查完的，接着查
            vm.resumeIfInterrupted()
        }
        focusToken += 1
        // App 激活完成后系统可能把焦点交给其他窗口（如设置窗口），仅在当前面板丢焦点时再确认一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
            self.panel.makeKeyAndOrderFront(nil)
            self.focusToken += 1
        }
    }

    #if DEBUG
    /// 调试：向输入窗发送按键、读取状态（验证划词后能否直接编辑）
    func debugKey(_ chars: String) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 0) else { continue }
            panel.sendEvent(e)
        }
    }

    /// 调试：模拟 ⌘+字母，走 NSApp.sendEvent（和真实按键一样会先经过主菜单的快捷键）
    func debugCommand(_ key: String) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: panel.windowNumber, context: nil, characters: key,
                                           charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0) else { continue }
            NSApp.sendEvent(e)
        }
    }

    /// 调试：把输入窗内容截成 PNG（用于生成 README 的演示图）
    func debugShot(_ path: String) {
        guard let v = panel.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func debugState() -> String {
        let editor = panel.firstResponder as? NSTextView
        let caret = editor.map { "\($0.selectedRange().location),\($0.selectedRange().length)/\($0.string.utf16.count)" } ?? "-"
        return "frame=\(NSStringFromRect(panel.frame)) maxResult=\(Int(resultMaxHeight)) visible=\(panel.isVisible) key=\(panel.isKeyWindow) text=\(vm.text) input=\(vm.inputText) lang=\(vm.sourceLang) caret=\(caret) responder=\(type(of: (panel.firstResponder ?? panel) as AnyObject))"
    }
    #endif

    func close() {
        guard panel.isVisible else { return }
        hidePanel()
        // 把焦点还给之前的 App
        if NSApp.isActive, !NSApp.windows.contains(where: { $0.isVisible && !($0 is NSPanel) && $0.canBecomeMain }) {
            NSApp.hide(nil)
        }
    }

    /// 收起窗口并停止进行中的查询（下次打开时接着查）
    private func hidePanel() {
        stopOutsideClickMonitor()
        panel.orderOut(nil)
        vm.cancel()
    }

    /// 只靠「失去焦点」收起窗口不可靠：窗口是不激活 App 的浮动面板，系统没让本 App 成为前台时，
    /// 点击原来前台 App 的窗口不会让面板失去焦点，要点第二次才收起。所以直接监听窗口外的点击
    /// （全局监听只收到其他 App 的事件，点本 App 自己的窗口不算；鼠标事件不需要辅助功能权限）
    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible, !self.pinned else { return }
                self.hidePanel()
            }
        }
    }

    private func stopOutsideClickMonitor() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m) }
        outsideClickMonitor = nil
    }

    func updateChromeHeight(_ h: CGFloat) {
        let measured = max(60, ceil(h))
        guard abs(measured - chromeHeight) > 0.5 else { return }
        chromeHeight = measured
        recalcResultMaxHeight()
    }

    func updateHeight(_ contentHeight: CGFloat) {
        let h = ceil(min(max(contentHeight, 60), availableHeight))
        let target = frame(height: h)
        guard abs(panel.frame.height - target.height) > 0.5 || abs(panel.frame.minY - target.minY) > 0.5 else { return }
        setFrame(target)
    }

    // MARK: - 位置

    private func recalcResultMaxHeight() {
        let next = max(120, availableHeight - chromeHeight)
        if abs(next - resultMaxHeight) > 0.5 {
            resultMaxHeight = next
        }
    }

    private func frame(height h: CGFloat) -> NSRect {
        var y: CGFloat
        switch anchor {
        case .top(let top): y = top - h
        case .bottom(let bottom): y = bottom
        }
        // 最后保证完全落在屏幕可见范围内
        y = min(max(y, visibleFrame.minY), visibleFrame.maxY - h)
        return NSRect(x: originX, y: y, width: width, height: h)
    }

    private func setFrame(_ rect: NSRect) {
        isPlacing = true
        panel.setFrame(rect, display: true, animate: false)
        isPlacing = false
    }

    private func apply(_ anchor: Anchor, x: CGFloat, visibleFrame vf: NSRect, availableHeight available: CGFloat) {
        self.anchor = anchor
        originX = x
        visibleFrame = vf
        rawAvailableHeight = max(200, available)
        recalcResultMaxHeight()
        setFrame(frame(height: min(panel.frame.height, availableHeight)))
    }

    /// ⌥A / ⌥S / ⌥D / 菜单：屏幕右上角（鼠标所在的屏幕）
    private func placeTopRight() {
        let screen = NSScreen.screen(containing: NSEvent.mouseLocation)
        let vf = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 12, dy: 12)
        apply(.top(vf.maxY), x: vf.maxX - width, visibleFrame: vf, availableHeight: vf.height)
    }

    /// 划词：在选区下方；下方放不下就放上方；上下都不够则贴着屏幕放，可以盖住选区
    private func place(near selection: NSRect) {
        let screen = NSScreen.screen(containing: NSPoint(x: selection.midX, y: selection.midY))
        let vf = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 4, dy: 4)
        let x = min(max(selection.minX - 16, vf.minX), vf.maxX - width)

        let desired = chromeHeight + preferredResultHeight
        let spaceBelow = selection.minY - 4 - vf.minY
        let spaceAbove = vf.maxY - (selection.maxY + 4)
        let minUseful: CGFloat = 320
        if spaceBelow >= desired || (spaceBelow >= spaceAbove && spaceBelow >= minUseful) {
            apply(.top(selection.minY - 4), x: x, visibleFrame: vf, availableHeight: spaceBelow)
        } else if spaceAbove >= minUseful {
            apply(.bottom(selection.maxY + 4), x: x, visibleFrame: vf, availableHeight: spaceAbove)
        } else {
            apply(.top(min(selection.minY - 4 + desired / 2, vf.maxY)), x: x, visibleFrame: vf, availableHeight: vf.height)
        }
    }

    // MARK: NSWindowDelegate

    /// 用户拖动窗口后：顶边固定在当前位置、向下长，并按新位置重算最大高度（不移动窗口，允许拖到屏幕边缘）
    func windowDidMove(_ notification: Notification) {
        guard !isPlacing else { return }
        let f = panel.frame
        let vf = ((panel.screen ?? NSScreen.main)?.visibleFrame ?? f).insetBy(dx: 4, dy: 4)
        anchor = .top(f.maxY)
        originX = f.minX
        visibleFrame = vf
        rawAvailableHeight = max(f.maxY - vf.minY, 200)
        recalcResultMaxHeight()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !pinned else { return }
        // 系统截图、权限弹窗等也会让窗口失去焦点，稍等再判断
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, !self.pinned, !self.panel.isKeyWindow else { return }
            self.hidePanel()
        }
    }
}

/// 原生 NSTextView 输入框：自动随内容在 1~8 行间增高、正确处理输入法组字与回车提交（⇧⏎ / ⌥⏎ 换行）、同步定位光标无需延时 hack
private struct AutoGrowingTextView: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let caretAtEnd: Bool
    @Binding var measuredHeight: CGFloat
    let onSubmit: () -> Void

    static let font = NSFont.systemFont(ofSize: 16)
    static let minHeight: CGFloat = 22
    static let maxHeight: CGFloat = 176   // 约 8 行

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false

        let tv = SubmitTextView()
        tv.delegate = context.coordinator
        tv.onSubmit = { [weak coord = context.coordinator] in coord?.parent.onSubmit() }
        tv.font = Self.font
        tv.textColor = .labelColor
        tv.insertionPointColor = .labelColor
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainerInset = NSSize(width: 0, height: 1)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.placeholderText = placeholder
        tv.string = text

        scroll.documentView = tv
        context.coordinator.textView = tv
        context.coordinator.updateHeight(for: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = context.coordinator.textView else { return }
        if !tv.hasMarkedText(), tv.string != text {
            tv.string = text
            tv.needsDisplay = true
            context.coordinator.updateHeight(for: tv)
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            let caretEnd = caretAtEnd
            // 同步聚焦并定位光标（窗口刚显示时若尚未成为 key，异步到本轮布局末尾再做一次）
            let applyFocus = {
                guard let window = tv.window else { return }
                if window.firstResponder !== tv {
                    window.makeFirstResponder(tv)
                }
                let len = tv.string.utf16.count
                if caretEnd {
                    tv.setSelectedRange(NSRange(location: len, length: 0))
                } else {
                    tv.setSelectedRange(NSRange(location: 0, length: len))
                }
                tv.scrollRangeToVisible(tv.selectedRange())
            }
            if tv.window != nil {
                applyFocus()
            } else {
                DispatchQueue.main.async(execute: applyFocus)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AutoGrowingTextView
        weak var textView: SubmitTextView?
        var lastFocusToken = -1

        init(_ parent: AutoGrowingTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            let newValue = tv.string
            if parent.text != newValue {
                parent.text = newValue
            }
            tv.needsDisplay = true
            updateHeight(for: tv)
        }

        func updateHeight(for tv: NSTextView) {
            guard let container = tv.textContainer, let layout = tv.layoutManager else { return }
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container).height + tv.textContainerInset.height * 2
            let clamped = min(max(ceil(used), AutoGrowingTextView.minHeight), AutoGrowingTextView.maxHeight)
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.measuredHeight = clamped
                }
            }
        }
    }

    final class SubmitTextView: NSTextView {
        var onSubmit: (() -> Void)?
        var placeholderText: String = ""

        override func keyDown(with event: NSEvent) {
            // Return / Enter（keyCode 36 / 76）：输入法未组字且未按 Shift/Option 时提交翻译；按 Shift/Option 插入换行
            if (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if mods.intersection([.shift, .option, .control]).isEmpty {
                    onSubmit?()
                    return
                }
                insertNewline(nil)
                return
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if string.isEmpty, !hasMarkedText(), !placeholderText.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font ?? AutoGrowingTextView.font,
                    .foregroundColor: NSColor.placeholderTextColor,
                ]
                (placeholderText as NSString).draw(at: NSPoint(x: 0, y: textContainerInset.height), withAttributes: attrs)
            }
        }
    }
}

struct InputTranslatorView: View {
    @ObservedObject var controller: InputPanelController
    @ObservedObject var vm: LookupViewModel
    @State private var inputHeight: CGFloat = AutoGrowingTextView.minHeight
    @State private var resultHeight: CGFloat = 0
    @State private var debounce: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                inputField
                if let msg = controller.statusMessage {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .reportHeight { controller.updateChromeHeight($0) }

            if vm.hasQuery {
                Divider()
                ScrollView {
                    ResultView(vm: vm, showSource: false)
                        .padding(12)
                        .reportHeight { resultHeight = $0 }
                }
                .frame(height: min(resultHeight, controller.resultMaxHeight))
            }
        }
        .frame(width: InputPanelController.width)
        .background(Theme.panelTint)
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.rule))
        .fixedSize(horizontal: false, vertical: true)
        .reportHeight { controller.updateHeight($0) }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image(systemName: "character.book.closed.fill")
                .foregroundStyle(Theme.accent)
                .font(.system(size: 12))
            Text("中日英辞典").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary)
            WindowDragArea().frame(maxWidth: .infinity).frame(height: 22)
            IconButton(systemName: "camera.viewfinder", help: "截图翻译") {
                AppController.shared.startScreenshot()
            }
            IconButton(systemName: controller.pinned ? "pin.fill" : "pin", help: controller.pinned ? "取消固定" : "固定窗口（失去焦点不关闭）") {
                controller.pinned.toggle()
            }
            IconButton(systemName: "xmark", help: "关闭 (Esc)") { controller.close() }
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    private var inputField: some View {
        HStack(alignment: .top, spacing: 6) {
            AutoGrowingTextView(
                text: $vm.inputText,
                placeholder: "输入中文 / English / 日本語，回车翻译",
                focusToken: controller.focusToken,
                caretAtEnd: controller.caretAtEnd,
                measuredHeight: $inputHeight,
                onSubmit: submit
            )
            .frame(height: inputHeight)
            .onChange(of: vm.inputText) { _, newValue in scheduleLookup(newValue) }
            if !vm.inputText.isEmpty {
                IconButton(systemName: "xmark.circle.fill", help: "清空") {
                    debounce?.cancel()
                    vm.clear()
                    controller.statusMessage = nil
                    controller.focusToken += 1
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func submit() {
        debounce?.cancel()
        let t = vm.inputText
        if QueryClassifier.normalize(t) != vm.text || !vm.hasQuery {
            vm.lookup(t)
        } else if vm.hasFailures {
            // 内容没变时回车重试失败的部分（网络断开后恢复等），保留手动指定的语言和词条
            vm.retry()
        }
    }

    private func scheduleLookup(_ value: String) {
        debounce?.cancel()
        let normalized = QueryClassifier.normalize(value)
        guard normalized != vm.text else { return }
        // 用户改了文字，「截图识别结果」等提示已不再对应当前内容
        controller.statusMessage = nil
        if normalized.isEmpty { vm.clear(); return }
        debounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            // 输入法还在组字时不查（否则打到一半的拼音「xue xi」会被当成英文查一遍），等文字上屏
            while !Task.isCancelled, controller.isComposingText {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard !Task.isCancelled, QueryClassifier.normalize(vm.inputText) == normalized else { return }
            vm.lookup(value)
        }
    }
}
