//
//  OpenMissionControlCore.swift
//  OpenMissionControl
//
//  Created by Travis XU on 13/3/2026.
//

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import os

@_silgen_name("CoreDockSendNotification") func CoreDockSendNotification(
    _ notification: CFString, _ unknown: Int32
) -> CGError

protocol DisplayNameable { var displayName: String { get } }

enum WindowAction: Int, CaseIterable, DisplayNameable {
    case none = 0
    case minimize = 1
    case zoom = 2
    case close = 3
    case quit = 4

    var displayName: String {
        switch self { case .none: return "None" case .minimize: return "Minimize" case .zoom:
            return "Maximize"
            case .close: return "Close"
            case .quit: return "Quit"
        }
    }
}

enum Instigator: Int, CaseIterable, DisplayNameable {
    case overlay
    case keyboard
    case mouse

    var displayName: String {
        switch self { case .overlay: return "Overlay Click" case .keyboard:
            return "Keyboard Shortcut"
            case .mouse: return "Mouse Shortcut"
        }
    }
}

final class OpenMissionControlCore: ObservableObject {
    static let shared = OpenMissionControlCore()
    private let logger = Logger(
        subsystem: "dev.travisxu.OpenMissionControl", category: "OpenMissionControlCore")

    // MARK: - Window State

    private var windows: [[String: Any]] = []
    private var isMissionControlSurfaceVisible = false
    private var windowFetchTimer: Timer?
    @AppStorage(SettingsDefaults.Key.updateDuration) private var updateDuration: Double =
        SettingsDefaults.updateDuration
    @AppStorage(SettingsDefaults.Key.overlayButtonScale) private var overlayButtonScale: Double =
        SettingsDefaults.overlayButtonScale
    @AppStorage(SettingsDefaults.Key.shortcutQuit) private var shortcutQuit: Bool = SettingsDefaults
        .shortcutQuit
    @AppStorage(SettingsDefaults.Key.shortcutClose) private var shortcutClose: Bool =
        SettingsDefaults.shortcutClose
    @AppStorage(SettingsDefaults.Key.shortcutMinimize) private var shortcutMinimize: Bool =
        SettingsDefaults.shortcutMinimize
    @AppStorage(SettingsDefaults.Key.shortcutMaximize) private var shortcutMaximize: Bool =
        SettingsDefaults.shortcutMaximize
    @AppStorage(SettingsDefaults.Key.shortcutActivateWindow) private var shortcutActivateWindow:
        Bool = SettingsDefaults.shortcutActivateWindow
    @AppStorage(SettingsDefaults.Key.rightClickAction) private var rightClickAction: WindowAction =
        SettingsDefaults.rightClickAction
    @AppStorage(SettingsDefaults.Key.middleClickAction) private var middleClickAction:
        WindowAction = SettingsDefaults.middleClickAction
    @AppStorage(SettingsDefaults.Key.acceptRemoteInput) private var acceptRemoteInput: Bool =
        SettingsDefaults.acceptRemoteInput

    private var cursorPollTimer: Timer?
    private var lastActionTimestamp: TimeInterval = 0
    private var lastActionKey: String = ""
    private var activeMouseButtons: Set<CGMouseButton> = []
    private var isMouseEventActive: Bool { !activeMouseButtons.isEmpty }

    // MARK: - Lifecycle

    @Published private(set) var isRunning: Bool = false
    private var axTrustedTimer: Timer?
    private var wasAXTrusted: Bool = AXIsProcessTrusted()

    func start() {
        guard !isRunning else { return }

        isRunning = true
        activeMouseButtons.removeAll()

        wasAXTrusted = AXIsProcessTrusted()
        axTrustedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            let isTrusted = AXIsProcessTrusted()
            if let self = self {
                if !self.wasAXTrusted, isTrusted { self.restartApp() }
                self.wasAXTrusted = isTrusted
            }
        }

        // macOS 27 will not admit a new window into Mission Control after it has started.
        // Keep a transparent, stationary surface alive so its contents can be shown later.
        prepareOverlayWindow()

        // Configure Mission Control monitor
        MissionControlMonitor.shared.setHandler { [weak self] state in
            DispatchQueue.main.async { self?.handleMissionControlStateChange(state) }
        }
        MissionControlMonitor.shared.start()

        // Configure input event monitor
        InputEventMonitor.shared.setClickHandler { [weak self] location, button, wasConsumed in
            guard let self else { return }

            self.logger.debug(
                "Mouse released at: \(location.x), \(location.y) (button: \(button.rawValue))")
            self.handleMouseClick(at: location, with: button, wasConsumed: wasConsumed)
        }
        InputEventMonitor.shared.setMouseDownHandler { [weak self] location, button in
            guard let self else { return false }

            self.logger.debug(
                "Mouse pressed at: \(location.x), \(location.y) (button: \(button.rawValue))")
            return self.handleMouseDown(at: location, with: button)
        }
        InputEventMonitor.shared.setMoveHandler { [weak self] location in
            self?.logger.debug("Mouse moved to: \(location.x), \(location.y)")
            self?.handleMouseMove(to: location)
        }
        InputEventMonitor.shared.setKeyHandler { [weak self] flags, keyCode in
            guard let self = self else { return true }

            return self.handleKeyPress(flags: flags, keyCode: keyCode)
        }

        // Listen for active space changes to refresh window list and overlay
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        logger.info("OpenMissionControlCore started.")
    }

    func stop() {
        axTrustedTimer?.invalidate()
        axTrustedTimer = nil
        MissionControlMonitor.shared.stop()
        InputEventMonitor.shared.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        hideOverlay()
        destroyOverlayWindow()
        isRunning = false

        logger.info("OpenMissionControlCore stopped.")
    }

    deinit { stop() }

    // MARK: - Mission Control State

    private func handleMissionControlStateChange(_ state: MissionControlState) {
        logger.info("Mission Control state changed: \(state.rawValue)")

        if state.isActive { showOverlay() } else { hideOverlay() }
    }

    func remoteInputSettingDidChange() {
        InputEventMonitor.shared.updateEventTap()
        updateCursorPolling()
    }

    private func updateCursorPolling() {
        guard acceptRemoteInput, windowFetchTimer != nil else {
            stopCursorPolling()
            return
        }
        guard cursorPollTimer == nil else { return }

        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self, self.isOverlayShown, !self.isMouseEventActive,
                let mouseLocation = CGEvent(source: nil)?.location
            else { return }

            self.updateOverlay(at: mouseLocation)
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorPollTimer = timer
    }

    private func stopCursorPolling() {
        cursorPollTimer?.invalidate()
        cursorPollTimer = nil
    }

    // MARK: - Active Space Change Handling

    @objc private func activeSpaceDidChange() {
        guard isOverlayShown else { return }

        logger.info("Active space changed, recreating windows and overlay.")

        recreateOverlay()
    }

    // MARK: - Mouse Event Handling

    private func handleMouseClick(
        at location: CGPoint, with button: CGMouseButton, wasConsumed: Bool
    ) {
        let wasButtonDown = activeMouseButtons.remove(button) != nil
        guard wasButtonDown, canHandleWindowInput else { return }

        if let rect = overlayRect, rect.contains(location) {
            if button == .left, wasConsumed { handleOverlayClick(at: location) }
            return
        }

        if wasConsumed {
            guard let window = hoveredWindow ?? remoteWindowUnderMouse(at: location) else {
                return
            }
            switch button { case .right:
                performWindowAction(window: window, action: rightClickAction, instigator: .mouse)
                case .center:
                    performWindowAction(
                        window: window, action: middleClickAction, instigator: .mouse)
                default: break
            }
        } else if button == .left || hoveredWindow == nil {
            hideOverlay(keepInputMonitoring: true)
        }
    }

    private func handleMouseMove(to location: CGPoint) {
        guard !isMouseEventActive else { return }

        updateOverlay(at: location)
    }

    private func handleMouseDown(at location: CGPoint, with button: CGMouseButton) -> Bool {
        activeMouseButtons.insert(button)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMouseEventActive else { return }
            guard isOverlayShown else { return }
            guard overlayRect?.contains(location) != true else { return }

            // Keep the hit-test state until mouse-up, but hide the visual overlay while the button is held so a drag cannot cause it to reappear.
            overlayContentView?.isHidden = true
            isOverlayHovered = false
        }

        guard canHandleWindowInput else { return false }
        if overlayRect?.contains(location) == true { return button == .left }

        let action: WindowAction
        switch button {
        case .right: action = rightClickAction
        case .center: action = middleClickAction
        default: return false
        }
        guard action != .none else { return false }

        return hoveredWindow != nil || remoteWindowUnderMouse(at: location) != nil
    }

    // MARK: - Key Event Handling

    private func handleKeyPress(flags: CGEventFlags, keyCode: CGKeyCode) -> Bool {
        guard canHandleWindowInput else { return true }

        let mouseLocation = CGEvent(source: nil)?.location
        let targetWindow = hoveredWindow ?? mouseLocation.flatMap(remoteWindowUnderMouse(at:))

        let isReturnKey =
            keyCode == KeyboardKey.return.rawValue || keyCode == KeyboardKey.keypadEnter.rawValue
        let hasActionModifier =
            flags.contains(.maskCommand) || flags.contains(.maskControl)
            || flags.contains(.maskAlternate) || flags.contains(.maskShift)

        if shortcutActivateWindow, isReturnKey, !hasActionModifier {
            if let window = targetWindow { activateHoveredWindow(window) }
            return false
        }

        guard let window = targetWindow else { return true }

        // Check for Command key
        guard flags.contains(.maskCommand) else { return true }

        switch KeyboardKey(rawValue: keyCode) {
        case .q:
            if shortcutQuit {
                performWindowAction(window: window, action: .quit, instigator: .keyboard)
                return false
            }
        case .w:
            if shortcutClose {
                performWindowAction(window: window, action: .close, instigator: .keyboard)
                return false
            }
        case .m:
            if shortcutMinimize {
                performWindowAction(window: window, action: .minimize, instigator: .keyboard)
                return false
            }
        case .f:
            if shortcutMaximize {
                performWindowAction(window: window, action: .zoom, instigator: .keyboard)
                return false
            }
        default: break
        }

        return true
    }

    private var canHandleWindowInput: Bool {
        isOverlayShown
            || (acceptRemoteInput && isMissionControlSurfaceVisible
                && MissionControlMonitor.shared.currentState.isActive)
    }

    private func remoteWindowUnderMouse(at location: CGPoint) -> [String: Any]? {
        guard acceptRemoteInput else { return nil }

        for windowInfo in windows {
            guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat],
                let x = boundsDict["X"], let y = boundsDict["Y"],
                let width = boundsDict["Width"], let height = boundsDict["Height"]
            else { continue }

            let windowFrame = CGRect(x: x, y: y, width: width, height: height)
            if windowFrame.contains(location) {
                return windowInfo
            }
        }
        return nil
    }

    private func activateHoveredWindow(_ window: [String: Any]) {
        guard let location = CGEvent(source: nil)?.location else { return }

        let windowName = window[kCGWindowName as String] as? String ?? ""
        logger.info("Return shortcut activated window: \(windowName)")

        hideOverlay(keepInputMonitoring: true)

        let tapLocation: CGEventTapLocation = acceptRemoteInput ? .cgSessionEventTap : .cghidEventTap
        let stateID: CGEventSourceStateID = acceptRemoteInput ? .combinedSessionState : .hidSystemState
        let source = CGEventSource(stateID: stateID)
        let mouseDown = CGEvent(
            mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: location,
            mouseButton: .left)
        let mouseUp = CGEvent(
            mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: location,
            mouseButton: .left)
        mouseDown?.post(tap: tapLocation)
        mouseUp?.post(tap: tapLocation)
    }

    // MARK: - Window Fetching

    func fetchWindows() {
        let windowList =
            CGWindowListCopyWindowInfo(CGWindowListOption.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]] ?? []

        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            isMissionControlSurfaceVisible = windowList.contains { window in
                window[kCGWindowOwnerName as String] as? String == "WindowManager"
                    && window[kCGWindowLayer as String] as? Int == 19
            }
        } else {
            isMissionControlSurfaceVisible = MissionControlMonitor.shared.currentState.isActive
        }

        let filteredWindows = windowList.filter { window in
            window[kCGWindowLayer as String] as? Int == 0
        }

        let regularWindows = filteredWindows.filter { window in
            let owner = window[kCGWindowOwnerName as String] as? String
            return owner != "Dock" && owner != "WindowManager"
        }

        let areEqual = NSArray(array: windows).isEqual(to: regularWindows)
        if !areEqual {
            // Debug output
            logger.debug("=== Windows (\(filteredWindows.count)) ===")
            for (index, window) in filteredWindows.enumerated() {
                let name = window[kCGWindowName as String] as? String ?? "Unknown"
                let owner = window[kCGWindowOwnerName as String] as? String ?? "Unknown"
                let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
                logger.debug(
                    "[\(index)] \(owner) - \(name) | bounds: \(String(describing: bounds))")
            }

            windows = regularWindows
        }
    }

    // MARK: - Overlay Management

    private var overlayWindow: NSWindow?
    private var overlayContentView: NSHostingView<OverlayView>?
    private var previousWindowFrames: [CGWindowID: CGRect]?
    private(set) var overlayRect: CGRect?
    private(set) var hoveredWindow: [String: Any]?

    @Published private(set) var isOverlayShown: Bool = false
    @Published private(set) var isOverlayHovered: Bool = false

    func updateOverlay(at mouseLocation: CGPoint) {
        guard isOverlayShown, !isMouseEventActive else { return }

        DispatchQueue.main.async { [self] in
            // A move or timer refresh may already be queued when a click hides the
            // overlay. Do not let that stale update make the content visible again.
            guard isOverlayShown, !isMouseEventActive else { return }

            if let rect = overlayRect {
                let isHovering = hoveredWindow != nil && rect.contains(mouseLocation)
                if isOverlayHovered != isHovering { isOverlayHovered = isHovering }
                if isHovering { return }
            }

            // Find window under mouse
            for windowInfo in windows {
                guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat],
                    let x = boundsDict["X"], let y = boundsDict["Y"],
                    let width = boundsDict["Width"], let height = boundsDict["Height"]
                else { continue }

                let windowFrame = CGRect(x: x, y: y, width: width, height: height)

                // Check if mouse is within this window's bounds
                if windowFrame.contains(mouseLocation) {
                    // Convert CG top-left coordinates to NSWindow bottom-left coordinates
                    let screenHeight =
                        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
                    let sizing = OverlaySizing(scale: overlayButtonScale)

                    let showQuit =
                        UserDefaults.standard.object(forKey: SettingsDefaults.Key.showQuitButton)
                        as? Bool ?? SettingsDefaults.showQuitButton
                    let showClose =
                        UserDefaults.standard.object(forKey: SettingsDefaults.Key.showCloseButton)
                        as? Bool ?? SettingsDefaults.showCloseButton
                    let showMinimize =
                        UserDefaults.standard.object(
                            forKey: SettingsDefaults.Key.showMinimizeButton) as? Bool
                        ?? SettingsDefaults.showMinimizeButton
                    let showZoom =
                        UserDefaults.standard.object(forKey: SettingsDefaults.Key.showZoomButton)
                        as? Bool ?? SettingsDefaults.showZoomButton
                    let buttonCount = [showQuit, showClose, showMinimize, showZoom].filter { $0 }
                        .count
                    let overlayWidth = sizing.width(buttonCount: buttonCount)
                    let windowWidth = overlayWidth + 2 * sizing.margin
                    let windowHeight = sizing.height + 2 * sizing.margin
                    let convertedY = screenHeight - y - windowHeight

                    let newFrame = NSRect(
                        x: x, y: convertedY, width: windowWidth, height: windowHeight)
                    if let overlayWindow, let overlayContentView {
                        overlayContentView.frame = OverlayWindowPositioner.setFrame(
                            newFrame, for: overlayWindow, cgOrigin: CGPoint(x: x, y: y))
                        overlayContentView.isHidden = false
                        overlayContentView.needsDisplay = true
                    }

                    let cgOverlayRect = CGRect(
                        x: x + sizing.margin, y: y + sizing.margin, width: overlayWidth,
                        height: sizing.height)
                    overlayRect = cgOverlayRect
                    hoveredWindow = windowInfo
                    return
                }
            }

            hoveredWindow = nil
            overlayRect = nil
            overlayContentView?.isHidden = true
        }
    }

    func handleOverlayClick(at location: CGPoint) {
        guard let rect = overlayRect, let window = hoveredWindow else { return }

        let localX = location.x - rect.minX
        let sizing = OverlaySizing(scale: overlayButtonScale)
        var currentX = sizing.horizontalPadding

        let showQuit =
            UserDefaults.standard.object(forKey: SettingsDefaults.Key.showQuitButton) as? Bool
            ?? SettingsDefaults.showQuitButton
        let showClose =
            UserDefaults.standard.object(forKey: SettingsDefaults.Key.showCloseButton) as? Bool
            ?? SettingsDefaults.showCloseButton
        let showMinimize =
            UserDefaults.standard.object(forKey: SettingsDefaults.Key.showMinimizeButton) as? Bool
            ?? SettingsDefaults.showMinimizeButton
        let showZoom =
            UserDefaults.standard.object(forKey: SettingsDefaults.Key.showZoomButton) as? Bool
            ?? SettingsDefaults.showZoomButton

        if showQuit {
            if localX >= currentX, localX <= currentX + sizing.buttonSize {
                performWindowAction(window: window, action: .quit, instigator: .overlay)
            }
            currentX += sizing.buttonStride
        }

        if showClose {
            if localX >= currentX, localX <= currentX + sizing.buttonSize {
                performWindowAction(window: window, action: .close, instigator: .overlay)
            }
            currentX += sizing.buttonStride
        }

        if showMinimize {
            if localX >= currentX, localX <= currentX + sizing.buttonSize {
                performWindowAction(window: window, action: .minimize, instigator: .overlay)
            }
            currentX += sizing.buttonStride
        }

        if showZoom {
            if localX >= currentX, localX <= currentX + sizing.buttonSize {
                performWindowAction(window: window, action: .zoom, instigator: .overlay)
            }
            currentX += sizing.buttonStride
        }
    }

    private func performWindowAction(
        window: [String: Any], action: WindowAction, instigator: Instigator
    ) {
        if acceptRemoteInput, let windowID = window[kCGWindowNumber as String] as? CGWindowID {
            let currentUptime = ProcessInfo.processInfo.systemUptime
            let key = "\(windowID)_\(action.rawValue)"
            if key == lastActionKey && currentUptime - lastActionTimestamp < 0.25 {
                logger.debug("Debouncing duplicate window action for \(key)")
                return
            }
            lastActionKey = key
            lastActionTimestamp = currentUptime
        }

        let windowName = window[kCGWindowName as String] as? String ?? ""

        switch action {
        case .quit:
            logger.info("\(instigator.displayName) Quit triggered on window: \(windowName)")
            quitApplication(window: window)
        case .minimize:
            logger.info("\(instigator.displayName) Minimize triggered on window: \(windowName)")
            performOSWindowAction(window: window, action: kAXMinimizeButtonAttribute)
        case .zoom:
            logger.info("\(instigator.displayName) Maximize triggered on window: \(windowName)")
            _ = CoreDockSendNotification("com.apple.expose.awake" as CFString, 0)
            hideOverlay(keepInputMonitoring: true)
            performOSWindowAction(window: window, action: kAXZoomButtonAttribute)
            return
        case .close:
            logger.info("\(instigator.displayName) Close triggered on window: \(windowName)")
            performOSWindowAction(window: window, action: kAXCloseButtonAttribute)
        case .none: return
        }

        if acceptRemoteInput {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.windowFetchTimer != nil else { return }
                self.refreshOverlayAfterWindowFetch()
            }
        }
    }

    private func findActionElement(in window: AXUIElement, for action: String) -> AXUIElement? {
        if let direct = try? window.attribute(action, AXUIElement.self) {
            return direct
        }

        guard acceptRemoteInput else { return nil }

        let subroleName: String
        switch action {
        case kAXCloseButtonAttribute: subroleName = "AXCloseButton"
        case kAXMinimizeButtonAttribute: subroleName = "AXMinimizeButton"
        case kAXZoomButtonAttribute: subroleName = "AXFullScreenButton"
        default: return nil
        }

        let children = try? window.attribute(kAXChildrenAttribute as String, [AXUIElement].self)
        return children?.first { child in
            (try? child.attribute(kAXSubroleAttribute as String, String.self)) == subroleName
        }
    }

    private func performOSWindowAction(window: [String: Any], action: String) {
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
            let windowID = window[kCGWindowNumber as String] as? CGWindowID
        else {
            logger.error("Failed to get PID or WindowID for window: \(window)")
            return
        }

        let app = AXUIElementCreateApplication(pid)
        let windows = (try? app.windows()) ?? []
        logger.debug("AXUIElement windows for PID \(pid): \(windows.count)")

        for axWindow in windows {
            if let axWindowId = try? axWindow.cgWindowId(), axWindowId == windowID {
                do {
                    if let button = findActionElement(in: axWindow, for: action) {
                        try button.performAction(kAXPressAction)
                        logger.info(
                            "Performed \(action) on window with PID \(pid) and WindowID \(windowID)"
                        )
                    } else {
                        logger.error(
                            "Failed to get \(action) for window with PID \(pid) and WindowID \(windowID)"
                        )
                    }
                } catch {
                    logger.error(
                        "Failed to perform action \(action) on window: \(error.localizedDescription)"
                    )
                }

                return
            }
        }

        logger.warning(
            "No matching AXUIElement found for window with PID \(pid) and WindowID \(windowID)")
    }

    private func quitApplication(window: [String: Any]) {
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t else {
            logger.error("Failed to get PID for window: \(window)")
            return
        }

        if let app = NSRunningApplication(processIdentifier: pid) {
            app.terminate()
            logger.info("Terminated application with PID \(pid)")
        } else {
            logger.error("Failed to get NSRunningApplication for PID \(pid)")
        }
    }

    func showOverlay() {
        prepareOverlayWindow()

        if windowFetchTimer == nil {
            previousWindowFrames = nil
            windowFetchTimer = Timer.scheduledTimer(withTimeInterval: updateDuration, repeats: true)
            { [weak self] _ in self?.refreshOverlayAfterWindowFetch() }
        }

        InputEventMonitor.shared.start()
        updateCursorPolling()
        refreshOverlayAfterWindowFetch()
    }

    private func refreshOverlayAfterWindowFetch() {
        fetchWindows()

        let currentWindowFrames = windowFrameSnapshot()
        let framesAreStable =
            !currentWindowFrames.isEmpty && previousWindowFrames == currentWindowFrames
        previousWindowFrames = currentWindowFrames.isEmpty ? nil : currentWindowFrames
        isOverlayShown = framesAreStable

        guard framesAreStable else {
            overlayContentView?.isHidden = true
            overlayRect = nil
            hoveredWindow = nil
            isOverlayHovered = false
            return
        }

        if let mouseLocation = CGEvent(source: nil)?.location { updateOverlay(at: mouseLocation) }
    }

    private func windowFrameSnapshot() -> [CGWindowID: CGRect] {
        guard isMissionControlSurfaceVisible else { return [:] }

        return [CGWindowID: CGRect](
            uniqueKeysWithValues: windows.compactMap { window in
                guard let windowID = window[kCGWindowNumber as String] as? CGWindowID,
                    let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                    let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"],
                    let height = bounds["Height"]
                else { return nil }

                return (windowID, CGRect(x: x, y: y, width: width, height: height))
            })
    }

    func hideOverlay(keepInputMonitoring: Bool = false) {
        previousWindowFrames = nil
        isOverlayShown = false
        overlayContentView?.isHidden = true
        overlayRect = nil
        hoveredWindow = nil
        isOverlayHovered = false

        if keepInputMonitoring { return }

        activeMouseButtons.removeAll()
        windowFetchTimer?.invalidate()
        windowFetchTimer = nil
        stopCursorPolling()
        InputEventMonitor.shared.stop()
    }

    func recreateOverlay() {
        hideOverlay(keepInputMonitoring: true)
        showOverlay()
    }

    private func prepareOverlayWindow() {
        guard overlayWindow == nil else { return }

        let desktopFrame = NSScreen.screens.reduce(CGRect.null) { frame, screen in
            frame.union(screen.frame)
        }
        guard !desktopFrame.isNull, !desktopFrame.isEmpty else {
            logger.error("Could not determine the desktop frame for the overlay window.")
            return
        }

        let initialFrame = CGRect(
            origin: desktopFrame.origin, size: OverlayWindowPositioner.initialWindowSize)
        let window = NSWindow(
            contentRect: initialFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .screenSaver
        window.collectionBehavior = [
            .canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle
        ]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.animationBehavior = .none
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false

        let contentView = NSView(frame: NSRect(origin: .zero, size: initialFrame.size))
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = contentView

        let overlayView = NSHostingView(rootView: OverlayView())
        overlayView.isHidden = true
        contentView.addSubview(overlayView)

        overlayWindow = window
        overlayContentView = overlayView

        // The surface must be ordered before Mission Control starts.
        // Keep it compact so it cannot obscure desktop previews or create desktop-wide tracking areas.
        window.orderFrontRegardless()
    }

    private func destroyOverlayWindow() {
        overlayContentView?.removeFromSuperview()
        overlayContentView = nil
        overlayWindow?.close()
        overlayWindow = nil
    }

    private func restartApp() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundlePath]
        try? process.run()
        NSApplication.shared.terminate(nil)
    }
}
