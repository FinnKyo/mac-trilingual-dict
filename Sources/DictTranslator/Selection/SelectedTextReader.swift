import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

let selectionLog = Logger(subsystem: "com.finn.DictTranslator", category: "selection")

/// 读取当前前台 App 中选中的文本
///
/// 依次尝试：
/// 1. 鼠标位置下的元素（及其父元素）的选中文本 —— 网页、聊天记录等不可编辑区域的选区在这里
/// 2. 键盘焦点元素的选中文本 —— 输入框、文本编辑器
/// 3. 模拟 ⌘C（仅当 App 的「拷贝」菜单可用时，避免无选区时发出提示音），读取后恢复剪贴板
@MainActor
enum SelectedTextReader {
    static func read(mouseLocation: NSPoint? = nil, allowCopyFallback: Bool = true) async -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        let name = app.bundleIdentifier ?? app.localizedName ?? "?"

        if let s = readViaAccessibility(mouseLocation: mouseLocation) {
            selectionLog.notice("[\(name, privacy: .public)] AX ok, \(s.count) chars")
            return s
        }

        // Chromium / Electron 默认不暴露辅助功能树，打开后重试一次
        if enableManualAccessibility(pid: pid) {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let s = readViaAccessibility(mouseLocation: mouseLocation) {
                selectionLog.notice("[\(name, privacy: .public)] AX ok after enabling manual AX")
                return s
            }
        }

        guard allowCopyFallback else { return nil }
        if copyMenuItemEnabled(pid: pid) == false {
            selectionLog.notice("[\(name, privacy: .public)] copy menu disabled, no selection")
            return nil
        }
        let s = await readViaCopy()
        selectionLog.notice("[\(name, privacy: .public)] ⌘C fallback -> \(s?.count ?? -1) chars")
        return s
    }

    // MARK: - Accessibility

    static func readViaAccessibility(mouseLocation: NSPoint?) -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)

        if let p = mouseLocation {
            // AX 坐标原点在主屏左上角
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            var element: AXUIElement?
            if AXUIElementCopyElementAtPosition(system, Float(p.x), Float(primaryHeight - p.y), &element) == .success,
               var current = element {
                // 现代浏览器与 Electron（Chrome / Notion / Slack）DOM 嵌套较深，最多向上走 30 层；到达 AXWebArea 后即可停止
                for _ in 0..<30 {
                    if let s = selectedText(of: current) { return s }
                    if let role: String = attribute(current, kAXRoleAttribute), role == "AXWebArea" { break }
                    guard let parent: AXUIElement = attribute(current, kAXParentAttribute) else { break }
                    current = parent
                }
            }
        }

        if let focused: AXUIElement = attribute(system, kAXFocusedUIElementAttribute),
           let s = selectedText(of: focused) {
            return s
        }
        return nil
    }

    private static func selectedText(of element: AXUIElement) -> String? {
        if let s: String = attribute(element, kAXSelectedTextAttribute) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        // WebKit / Chromium 的网页区域：通过文本标记范围读取选区
        var range: AnyObject?
        guard AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &range) == .success,
              let r = range else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXStringForTextMarkerRange" as CFString, r, &value) == .success,
              let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        if T.self == AXUIElement.self {
            guard let v = value, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement) as? T
        }
        return value as? T
    }

    private static var manualAXEnabledPIDs = Set<pid_t>()

    private static func enableManualAccessibility(pid: pid_t) -> Bool {
        // 清理已退出进程的 PID，防止长期常驻后集合无限增长或 PID 复用误判
        let alive = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        manualAXEnabledPIDs.formIntersection(alive)
        guard !manualAXEnabledPIDs.contains(pid) else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        let r1 = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        let r2 = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success
        if r1 || r2 {
            manualAXEnabledPIDs.insert(pid)
            return true
        }
        return false
    }

    /// 查找 App 菜单栏中快捷键为 ⌘C 的菜单项，返回其是否可用；找不到时返回 nil
    static func copyMenuItemEnabled(pid: pid_t) -> Bool? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        guard let menuBar: AXUIElement = attribute(appEl, kAXMenuBarAttribute) else { return nil }
        let topItems: [AXUIElement] = attribute(menuBar, kAXChildrenAttribute) ?? []
        // 「编辑」菜单通常在第 2~4 个，但不同语言名字不同，因此全部遍历
        for top in topItems {
            let menus: [AXUIElement] = attribute(top, kAXChildrenAttribute) ?? []
            for menu in menus {
                let items: [AXUIElement] = attribute(menu, kAXChildrenAttribute) ?? []
                for item in items {
                    guard let ch: String = attribute(item, kAXMenuItemCmdCharAttribute), ch.uppercased() == "C" else { continue }
                    let mods: Int = attribute(item, kAXMenuItemCmdModifiersAttribute) ?? 0
                    guard mods == 0 else { continue }   // 0 表示仅 ⌘
                    return attribute(item, kAXEnabledAttribute) ?? true
                }
            }
        }
        return nil
    }

    // MARK: - ⌘C

    private static var isReadingViaCopy = false
    /// 单个剪贴板数据项的备份上限（10 MB），避免之前复制过超大图片/文件承诺时卡死主线程
    private static let maxSavedBytesPerType = 10 * 1024 * 1024
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    /// 模拟 ⌘C 读取选中文本，读取后恢复剪贴板原内容（串行防重入，避免连按 ⌥D 破坏剪贴板）
    static func readViaCopy() async -> String? {
        guard !isReadingViaCopy else { return nil }
        isReadingViaCopy = true
        defer { isReadingViaCopy = false }

        let pb = NSPasteboard.general
        let oldChange = pb.changeCount
        let saved = savePasteboard(pb)

        postCommandC()

        var result: String?
        for _ in 0..<16 {   // 最多等 ~400ms
            try? await Task.sleep(nanoseconds: 25_000_000)
            if pb.changeCount != oldChange {
                // 部分 App 先清空再写入，稍等写完
                try? await Task.sleep(nanoseconds: 20_000_000)
                result = pb.string(forType: .string)
                break
            }
        }
        if pb.changeCount != oldChange {
            restorePasteboard(pb, items: saved)
        }
        let trimmed = result?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    private static func postCommandC() {
        // 完整模拟「按下 ⌘ → 按下 C → 松开 C → 松开 ⌘」，按当前键盘布局查找 C 的虚拟键码（兼容 Dvorak / Colemak）
        let src = CGEventSource(stateID: .hidSystemState)
        let cmd: CGKeyCode = CGKeyCode(kVK_Command)
        let keyC: CGKeyCode = virtualKeyCode(for: "c") ?? CGKeyCode(kVK_ANSI_C)
        let events: [(CGKeyCode, Bool)] = [(cmd, true), (keyC, true), (keyC, false), (cmd, false)]
        for (key, down) in events {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { continue }
            e.flags = (key == cmd && !down) ? [] : .maskCommand
            e.post(tap: .cgAnnotatedSessionEventTap)
        }
    }

    /// 按当前系统键盘布局反查指定 ASCII 字符对应的虚拟键码
    private static func virtualKeyCode(for targetChar: Character) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { bytes -> CGKeyCode? in
            guard let layoutPtr = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            let target = String(targetChar).lowercased()
            let kbdType = UInt32(LMGetKbdType())
            for code: UInt16 in 0..<128 {
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(layoutPtr, code, UInt16(kUCKeyActionDisplay), 0, kbdType,
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState,
                                            chars.count, &length, &chars)
                if status == noErr, length > 0 {
                    let s = String(utf16CodeUnits: chars, count: length).lowercased()
                    if s == target { return CGKeyCode(code) }
                }
            }
            return nil
        }
    }

    private static func savePasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                // 跳过延迟文件承诺等动态类型，避免迫使源 App 同步序列化大文件
                if type.rawValue.hasPrefix("com.apple.NSFilePromise") || type.rawValue.hasPrefix("dyn.") { continue }
                if let data = item.data(forType: type), data.count <= maxSavedBytesPerType {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private static func restorePasteboard(_ pb: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let newItems: [NSPasteboardItem] = items.enumerated().map { idx, dict in
            let item = NSPasteboardItem()
            for (type, data) in dict { item.setData(data, forType: type) }
            // 附加瞬时/自动生成标记，通知 Raycast / Paste / Maccy 等剪贴板历史工具忽略此次恢复
            if idx == 0 {
                item.setData(Data(), forType: transientType)
                item.setData(Data(), forType: autoGeneratedType)
            }
            return item
        }
        pb.writeObjects(newItems)
    }
}
