import AppKit
import ApplicationServices

import MoongladeCore

/// One app's windows, as Accessibility describes them. Used only while the
/// "Find the exact tab or pane in any app" setting is on, after a click.
struct AccessibilityWindows: HostWindows {
    static let enabledDefaultsKey = "findsPanesInAnyApp"

    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// Has macOS ask for the permission, which it does once: from then on only
    /// System Settings changes the answer.
    static func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    /// An element is its app's: two answers about the same one are equal.
    struct Element: Hashable {
        fileprivate let reference: AXUIElement

        static func == (first: Element, second: Element) -> Bool { CFEqual(first.reference, second.reference) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(reference)) }
    }

    private let application: AXUIElement
    private let processID: pid_t

    init(of host: HostApplication) {
        processID = host.processID
        application = AXUIElementCreateApplication(host.processID)
        // An app that is busy would otherwise hold every question for 6 s. Set
        // on this element, it holds for all: elements do not hand it down.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    var areReadable: Bool { Self.isAllowed }

    /// macOS lists only the windows of the current space. The focused one and
    /// the main one are told wherever they are.
    func windows() -> [Element] {
        let listed = value(kAXWindowsAttribute, of: application) as? [AXUIElement] ?? []
        return [focusedWindow(), element(kAXMainWindowAttribute, of: application)].compactMap { $0 }
            + listed.map(Element.init)
    }

    func focusedWindow() -> Element? { element(kAXFocusedWindowAttribute, of: application) }

    func item(_ element: Element) -> WindowItem<Element>? {
        guard let role = value(kAXRoleAttribute, of: element.reference) as? String else { return nil }
        let kind = kind(of: element.reference, role: role)
        guard kind != .other else { return WindowItem(kind: kind, texts: [], children: []) }
        let values = values([kAXChildrenAttribute] + (kind == .container ? [] : [
            kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        ]), of: element.reference)
        var children = (values.first as? [AXUIElement] ?? []).map(Element.init)
        var texts = values.dropFirst().compactMap { $0 as? String }.filter { !$0.isEmpty }
        if kind == .window, let title = self.element(kAXTitleUIElementAttribute, of: element.reference) {
            // What the title bar says is the window's, which adds a subtitle
            // to it, and not one more thing in the window.
            children.removeAll { $0 == title }
            texts += [value(kAXValueAttribute, of: title.reference) as? String].compactMap { $0 }.filter { !$0.isEmpty }
        }
        return WindowItem(kind: kind, texts: texts, children: children)
    }

    private func kind(of element: AXUIElement, role: String) -> WindowItem<Element>.Kind {
        switch role {
        case kAXWindowRole: .window
        case kAXRadioButtonRole where isTab(element): .tab
        case kAXStaticTextRole: .label
        case kAXButtonRole, kAXRadioButtonRole: .button
        // The opaque one is what SwiftUI calls its lazy stacks.
        case kAXGroupRole, kAXTabGroupRole, kAXSplitGroupRole, kAXScrollAreaRole, kAXToolbarRole, kAXListRole,
             kAXTableRole, kAXOutlineRole, kAXGridRole, kAXRowRole, kAXCellRole, kAXLayoutAreaRole, kAXLayoutItemRole,
             kAXRadioGroupRole, "AXOpaqueProviderGroup":
            .container
        default: .other
        }
    }

    /// A radio button anywhere else may be an option of a form.
    private func isTab(_ element: AXUIElement) -> Bool {
        if value(kAXSubroleAttribute, of: element) as? String == "AXTabButton" { return true }
        guard let parent = self.element(kAXParentAttribute, of: element) else { return false }
        return value(kAXRoleAttribute, of: parent.reference) as? String == kAXTabGroupRole
    }

    func open(_ element: Element) -> Bool {
        let reference = element.reference
        if value(kAXRoleAttribute, of: reference) as? String == kAXWindowRole {
            AXUIElementSetAttributeValue(reference, kAXMainAttribute as CFString, kCFBooleanTrue)
            return AXUIElementPerformAction(reference, kAXRaiseAction as CFString) == .success
        }
        guard isPressable(reference) else { return click(reference) }
        // An app that did not answer in time may still have done it.
        return [.success, .cannotComplete].contains(AXUIElementPerformAction(reference, kAXPressAction as CFString))
    }

    private func isPressable(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return false }
        return (names as? [String])?.contains(kAXPressAction) == true
    }

    /// For what is drawn and answers only to the pointer, which goes back to
    /// where it was.
    private func click(_ element: AXUIElement) -> Bool {
        guard let center = center(of: element) else { return false }
        let panels = hidePanels(over: center)
        defer { show(panels) }
        guard isSeen(element, at: center),
              CGEventSource.buttonState(.combinedSessionState, button: .left) == false,
              let pointer = CGEvent(source: nil)?.location else { return false }
        let source = CGEventSource(stateID: .privateState)
        let events = [CGEventType.leftMouseDown, .leftMouseUp].compactMap {
            CGEvent(mouseEventSource: source, mouseType: $0, mouseCursorPosition: center, mouseButton: .left)
        }
        guard events.count == 2 else { return false }
        for event in events {
            // A modifier held for something else would change what it does.
            event.flags = []
            // Past the hardware's own tap, so it is not taken for the user's.
            event.post(tap: .cgSessionEventTap)
        }
        // The click takes the pointer with it, a moment later.
        usleep(30_000)
        CGWarpMouseCursorPosition(pointer)
        return true
    }

    /// The menu the user clicked in is still open, over whatever is at the top
    /// of the screen, and it says how the search ended.
    private func hidePanels(over point: CGPoint) -> [NSWindow] {
        let panels = DispatchQueue.main.sync {
            // AppKit counts from the bottom of the first screen.
            let point = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
            let panels = NSApp.windows.filter { $0 is NotchPanel && $0.isVisible && $0.frame.contains(point) }
            panels.forEach { $0.orderOut(nil) }
            return panels
        }
        // macOS goes on saying for some milliseconds that they are on top.
        for _ in 0..<40 {
            guard !panels.isEmpty, isMoonglade(at: point) else { break }
            usleep(5_000)
        }
        return panels
    }

    private func show(_ panels: [NSWindow]) {
        guard !panels.isEmpty else { return }
        // Not before the click has gone to what was under them.
        usleep(50_000)
        DispatchQueue.main.sync { panels.forEach { $0.orderFrontRegardless() } }
    }

    private func isMoonglade(at point: CGPoint) -> Bool {
        var owner: pid_t = 0
        guard let top = top(at: point), AXUIElementGetPid(top, &owner) == .success else { return false }
        return owner == getpid()
    }

    /// What macOS says is on top there, across every app. Moonglade answers for
    /// its own windows on the thread that asks, which has to be the main one.
    private func top(at point: CGPoint) -> AXUIElement? {
        DispatchQueue.main.sync {
            var top: AXUIElement?
            AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &top)
            return top
        }
    }

    /// Whether a click there reaches the element. On top is this element, or
    /// something it is part of when its app tells no more. Anything else covers
    /// it. A list also has elements that are scrolled out of it.
    private func isSeen(_ element: AXUIElement, at point: CGPoint) -> Bool {
        guard let top = top(at: point) else { return false }
        var isOnTop = false
        var current: AXUIElement? = element
        for _ in 0..<100 {
            guard let element = current else { return false }
            isOnTop = isOnTop || CFEqual(element, top)
            let role = value(kAXRoleAttribute, of: element) as? String
            if role == kAXScrollAreaRole || role == kAXWindowRole, frame(of: element)?.contains(point) != true {
                return false
            }
            if role == kAXWindowRole { return isOnTop }
            current = self.element(kAXParentAttribute, of: element)?.reference
        }
        return false
    }

    private func center(of element: AXUIElement) -> CGPoint? {
        frame(of: element).map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let position = value(kAXPositionAttribute, of: element),
              let size = value(kAXSizeAttribute, of: element),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &frame.size), !frame.isEmpty else { return nil }
        return frame
    }

    /// Counts what the hardware sends, so not the click above.
    func userActed(since date: Date) -> Bool {
        let elapsed = Date().timeIntervalSince(date)
        return [CGEventType.keyDown, .leftMouseDown, .rightMouseDown].contains {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed
        }
    }

    private func element(_ attribute: String, of element: AXUIElement) -> Element? {
        guard let value = value(attribute, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Element(reference: value as! AXUIElement)
    }

    /// All in one question. One that has no answer gets something else instead.
    private func values(_ attributes: [String], of element: AXUIElement) -> [Any] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values) == .success else { return [] }
        return values as? [Any] ?? []
    }

    private func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
