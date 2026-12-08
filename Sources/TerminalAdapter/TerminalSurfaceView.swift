// One Ghostty terminal surface hosted in an NSView. libghostty installs its own layer on this
// view and renders into it from its renderer thread; the host only forwards input, size,
// scale, focus and visibility.
//
// Input handling (keys, IME, mouse, scroll) adapted from Ghostty's macOS app
// (macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift, NSEvent+Extension.swift,
// Ghostty.Input.swift), MIT License, Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors.
import AppKit
import Carbon
import CoreImage
import GhosttyKit

@MainActor
public final class TerminalSurfaceView: NSView {
    public let id = UUID()
    /// Every event the session reports. Set by the host.
    public var onEvent: ((TerminalEvent) -> Void)?
    /// Called when this view becomes or stops being the first responder.
    public var onFocusChange: ((Bool) -> Void)?
    public private(set) var processExitedFlag = false

    private(set) var surface: ghostty_surface_t?
    var cellSize: NSSize = .zero
    private var focused = false
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    private var lastPerformKeyEvent: TimeInterval?
    private var suppressNextLeftMouseUp = false
    private var leadSurrogate: UTF16Char?
    private var eventMonitor: Any?
    /// What the host last told us: on screen (rendering) or hidden.
    public private(set) var visible = true
    /// Clipboard requests waiting on a confirmation sheet; denied if the tab closes first.
    private var pendingClipboard: [UnsafeMutableRawPointer] = []
    /// libghostty saw a password prompt (SECURE_INPUT). Drives macOS Secure Event Input.
    var passwordInput = false { didSet { SecureInput.update() } }
    
    /// Self-test only: render even when the window is occluded (screen locked / display off),
    /// so the render pipeline can be checked headless. Never set in normal runs.
    public static var ignoreWindowOcclusion = false
    /// Self-test only: treat the app as frontmost for terminal focus, so a run does not depend on
    /// (or steal) the user's focus while they work in another app. Never set in normal runs.
    public static var assumeAppActive = false
    /// How long a hung-up process group gets before SIGKILL while the terminal's child is still
    /// alive. The self-test raises it to prove the other path: the child gone, the shell not.
    public static var hangupGrace: TimeInterval = 0.3

    /// Weak registry of live surfaces (for app-wide calls such as colour scheme changes).
    static let live = NSHashTable<TerminalSurfaceView>.weakObjects()

    static func from(_ userdata: UnsafeMutableRawPointer?) -> TerminalSurfaceView? {
        guard let userdata else { return nil }
        return Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    }

    init(app: ghostty_app_t, workingDirectory: String?, command: String?, environment: [String: String]) {
        // Non-zero initial frame so the renderer has a drawable from the start.
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        var cfg = ghostty_surface_config_new()
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque()))
        cfg.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        cfg.font_size = 0 // inherit from config
        cfg.context = GHOSTTY_SURFACE_CONTEXT_TAB
        // Per-terminal variables go through the surface config only (never setenv; see bootstrap).
        let pairs = environment.map { (strdup($0.key), strdup($0.value)) }
        defer { pairs.forEach { free($0.0); free($0.1) } }
        var env = pairs.map { ghostty_env_var_s(key: UnsafePointer($0.0), value: UnsafePointer($0.1)) }
        surface = withOptionalCString(workingDirectory) { wd in
            withOptionalCString(command) { cmd in
                env.withUnsafeMutableBufferPointer { buf in
                    cfg.working_directory = wd
                    cfg.command = cmd
                    cfg.env_vars = buf.baseAddress
                    cfg.env_var_count = buf.count
                    return ghostty_surface_new(app, &cfg)
                }
            }
        }
        Self.live.add(self)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus), name: NSApplication.didResignActiveNotification, object: nil)
        // Command+key releases never reach keyUp through the responder chain, and a click that
        // only moves focus between panes must not be sent to the terminal.
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.localEvent(event) }
        }
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        // close() is the normal path; this is the fallback so a dropped view never leaks a shell.
        if let surface {
            if Thread.isMainThread { ghostty_surface_free(surface) }
            else { DispatchQueue.main.async { ghostty_surface_free(surface) } }
        }
    }

    /// Ends the session: the shell gets SIGHUP, then the surface is freed on a later run-loop turn.
    /// Returns immediately; the view is inert from now on (every override is a no-op).
    public func close() {
        guard let surface else { return }
        // Resolve pending requests while the surface is alive, then make every override a no-op.
        for state in pendingClipboard { ghostty_surface_deny_clipboard_request(surface, state) }
        pendingClipboard = []
        passwordInput = false
        onEvent = nil
        onFocusChange = nil
        if window?.firstResponder === self { window?.makeFirstResponder(nil) }
        self.surface = nil
        dyingSurface = surface
        Self.live.remove(self)
        SecureInput.update()
        Self.closing.insert(self) // userdata must outlive the free; callbacks may still arrive
        freeWhenExited(surface, started: Date(), signalled: [:], session: 0, warned: false)
    }

    /// Surfaces closed but not yet freed (kept alive for libghostty's callbacks).
    static var closing = Set<TerminalSurfaceView>()
    public static var pendingFrees: Int { closing.count }
    /// The surface of a closed tab until it is freed (the quit sweep still needs to reach it).
    private var dyingSurface: ghostty_surface_t?
    /// What closing this tab has hung up so far, and its terminal's session, for the same reason:
    /// if the app quits right after the close, the quit sweep finishes what the close began.
    private var hungUpGroups = Set<pid_t>()
    private var knownSession: pid_t = 0
    /// The terminal's own shell (the child of `login`). It is never "in front" while a job runs,
    /// so the sweeps name it: a shell that ignores hangups would otherwise outlive its terminal
    /// and go on to its next command.
    private var knownShells = Set<pid_t>()

    /// At quit: ends what still runs in every terminal the way a closed tab does (hangup, then
    /// SIGKILL), but here and now, because the run loop that does it for a closed tab is about
    /// to stop. Without this a job that ignores the hangup, or a shell stuck in its hangup
    /// handler, would run on with no terminal. Blocks for at most `grace` + 0.15 seconds.
    public static func endAllProcesses(grace: TimeInterval = 0.3) {
        let surfaces = live.allObjects.compactMap(\.surface) + closing.compactMap(\.dyingSurface)
        guard !surfaces.isEmpty else { return }
        var sessions = Set(closing.map(\.knownSession).filter { $0 > 0 }), hungUp = Set(closing.flatMap(\.hungUpGroups))
        var shells = Set(closing.flatMap(\.knownShells))
        let start = Date()
        var quietLooks = 0
        // Whatever is in front of a terminal is hung up once: the job, then the shell behind it,
        // then `login`'s group. After the grace it is killed instead, and that goes on a little
        // longer, because a process that ignored the hangup may have been holding back another.
        while Date().timeIntervalSince(start) < grace + 0.15 {
            let killing = Date().timeIntervalSince(start) >= grace
            var inFront = false
            for surface in surfaces {
                let pgid = pid_t(truncatingIfNeeded: ghostty_surface_foreground_pid(surface))
                let pids = pgid > 1 ? members(of: pgid) : []
                guard !pids.isEmpty else { continue }
                inFront = true
                // This group is in front of our terminal right now, so its session is the terminal's.
                if let session = pids.lazy.map({ getsid($0) }).first(where: { $0 > 0 }), sessions.insert(session).inserted {
                    shells.formUnion(children(of: session)) // the session's leader is `login`; its child is the shell
                }
                if killing {
                    for pid in pids where sessions.contains(getsid(pid)) { kill(pid, SIGKILL) }
                } else if hungUp.insert(pgid).inserted {
                    kill(-pgid, SIGHUP)
                }
            }
            let left = hungUp.contains { pgid in members(of: pgid).contains { sessions.contains(getsid($0)) } }
                || shells.contains { sessions.contains(getsid($0)) }
            quietLooks = inFront || left ? 0 : quietLooks + 1
            // Three quiet looks, not one: between a job's end and its shell taking the terminal
            // back there is a moment with nothing in front.
            if quietLooks >= 3 { return }
            usleep(20_000)
        }
        for pgid in hungUp { for pid in members(of: pgid) where sessions.contains(getsid(pid)) { kill(pid, SIGKILL) } }
        for pid in shells where sessions.contains(getsid(pid)) { kill(pid, SIGKILL) }
    }

    /// The processes of the job in front of this terminal right now (its foreground process
    /// group), so the app can tell what runs there (a Claude Code, see ClaudeSession.swift).
    /// Empty when nothing is in front or the terminal has no surface.
    public var foregroundProcesses: [pid_t] {
        guard let surface else { return [] }
        let pgid = pid_t(truncatingIfNeeded: ghostty_surface_foreground_pid(surface))
        // The group's leader first: a program started from the shell leads its own group.
        return pgid > 1 ? [pgid] + Self.members(of: pgid).filter { $0 != pgid } : []
    }

    /// The processes in a group. Together with their session this says whose they are: a group
    /// number alone proves nothing a moment later (the system reuses them), but whatever was
    /// started in a terminal stays in that terminal's session, also after its `login` is gone.
    private static func members(of pgid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 512)
        let count = proc_listpgrppids(pgid, &pids, Int32(MemoryLayout<pid_t>.stride * pids.count))
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(pid, &pids, Int32(MemoryLayout<pid_t>.stride * pids.count))
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }

    /// Why the free waits (reproduced by the self-test on v1.4.0):
    /// ghostty_surface_free joins libghostty's IO threads on the main thread, and its own kill loop
    /// waits until the child exits (src/termio/Exec.zig killPid). A program flooding the terminal
    /// (titles, bells, `yes`) keeps the IO reader pushing into the 64-slot app mailbox, which only
    /// the main thread drains (ghostty_app_tick); a shell that ignores SIGHUP never exits. Either
    /// way, freeing right away hung the main thread for good.
    /// So the run loop keeps going (ticks drain the mailbox) while we end the terminal's foreground
    /// process group (the job, then the shell behind it): SIGHUP first, SIGKILL 300 ms later.
    /// Only when libghostty reports the child exited do we free. There is no timeout-to-free:
    /// freeing a surface whose child is still alive can block the main thread for good.
    // ponytail: a group we may not signal (root, e.g. under sudo) keeps the child alive, so that
    // closed tab's surface stays allocated (hidden, inert) until the job ends or the app quits.
    // A leak beats a frozen app; a bounded teardown needs a cancellable free upstream.
    private func freeWhenExited(_ surface: ghostty_surface_t, started: Date, signalled: [pid_t: Date], session: pid_t, warned: Bool) {
        if !ghostty_surface_process_exited(surface) {
            let waited = Date().timeIntervalSince(started)
            var warned = warned
            if waited > 3, !warned {
                warned = true
                NSLog("[Termspace] a closed terminal's process is still alive; keeping its surface until it exits")
            }
            var signalled = signalled, session = session
            // tcgetpgrp of the PTY: a process group id, not a pid (src/pty.zig).
            let pgid = pid_t(truncatingIfNeeded: ghostty_surface_foreground_pid(surface))
            // The group in front of our terminal right now is in the terminal's session; the
            // sweep at the end uses that to know its own.
            if session <= 0, pgid > 1 {
                session = Self.members(of: pgid).lazy.map { getsid($0) }.first { $0 > 0 } ?? 0
                if session > 0 { knownShells.formUnion(Self.children(of: session)) } // the session's leader is `login`
            }
            knownSession = session
            if pgid > 1, kill(-pgid, 0) == 0 || errno == EPERM {
                if let at = signalled[pgid] {
                    if Date().timeIntervalSince(at) > Self.hangupGrace { kill(-pgid, SIGKILL) }
                } else {
                    kill(-pgid, SIGHUP)
                    signalled[pgid] = Date()
                    hungUpGroups.insert(pgid)
                }
            }
            // Poll fast while the hangup is fresh, slowly once it clearly isn't going away.
            DispatchQueue.main.asyncAfter(deadline: .now() + (waited < 3 ? 0.02 : 1)) { [self] in
                freeWhenExited(surface, started: started, signalled: signalled, session: session, warned: warned)
            }
            return
        }
        // The PTY's child is `login`, and the shell behind it is in the same process group. So a
        // hangup can end `login` (child exited) while the shell lives on: zsh can deadlock inside
        // its own hangup handler when the signal lands during a print (seen in the self-test's
        // title flood), and a shell may ignore hangups. Nothing else would ever end it, so what
        // is left of the groups we signalled gets the same SIGKILL, after the same 300 ms.
        // After that, as always, one more short beat of ticks before the free, so the reader can
        // flush what it already parsed (never free while something may still be writing).
        let free = { [self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
                dyingSurface = nil
                ghostty_surface_free(surface)
                Self.closing.remove(self)
            }
        }
        if signalled.isEmpty { free(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // Only processes of this terminal's session: a group number recorded earlier may by
            // now belong to someone else (a closed tab can wait hours for a job we may not signal).
            for pgid in signalled.keys { for pid in Self.members(of: pgid) where session > 0 && getsid(pid) == session { kill(pid, SIGKILL) } }
            for pid in self.knownShells where session > 0 && getsid(pid) == session { kill(pid, SIGKILL) }
            free()
        }
    }

    public var needsConfirmClose: Bool {
        guard let surface else { return false }
        return ghostty_surface_needs_confirm_quit(surface)
    }

    public var processExited: Bool {
        guard let surface else { return true }
        return ghostty_surface_process_exited(surface)
    }

    /// Whether this surface is on screen. Hidden tabs stop rendering (their shells keep running).
    public func setVisible(_ visible: Bool) {
        self.visible = visible
        let windowVisible = Self.ignoreWindowOcclusion || (window?.occlusionState.contains(.visible) ?? false)
        if let surface { ghostty_surface_set_occlusion(surface, visible && windowVisible) }
    }

    /// Run a Ghostty binding action, e.g. "copy_to_clipboard", "paste_from_clipboard", "select_all",
    /// "increase_font_size:1", "clear_screen". See Ghostty's keybind action list.
    @discardableResult
    public func perform(_ action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    /// Type text into the terminal as if pasted (bracketed paste aware).
    public func paste(text: String) {
        guard let surface else { return }
        text.withCString { ghostty_surface_paste_text(surface, $0, UInt(text.utf8.count)) }
    }

    /// Types `text` as keys (not a paste, so no paste confirmation and no bracketed paste), and
    /// presses Return after it when `run` is set.
    public func type(_ text: String, run: Bool) {
        guard let surface else { return }
        if !text.isEmpty { _ = committedText(GHOSTTY_ACTION_PRESS, text) }
        guard run else { return }
        for action in [GHOSTTY_ACTION_PRESS, GHOSTTY_ACTION_RELEASE] {
            var ev = ghostty_input_key_s()
            ev.action = action
            ev.mods = GHOSTTY_MODS_NONE
            ev.consumed_mods = GHOSTTY_MODS_NONE
            ev.keycode = 36 // Return (kVK_Return)
            _ = ghostty_surface_key(surface, ev)
        }
    }

    func emit(_ event: TerminalEvent) {
        if case .childExited = event { processExitedFlag = true }
        onEvent?(event)
    }

    var isFocusedForSecureInput: Bool { focused && surface != nil }

    func setColorScheme(_ scheme: ghostty_color_scheme_e) {
        if let surface { ghostty_surface_set_color_scheme(surface, scheme) }
    }

    // MARK: Edit menu (key equivalents arrive via the main menu → first responder)

    /// With nothing selected there is nothing to copy, and the key goes on to the program, which
    /// may have a selection of its own. Ghostty's own ⌘C does the same.
    @objc public func copy(_ sender: Any?) { if !perform("copy_to_clipboard") { passKeyToProgram() } }
    @objc public func paste(_ sender: Any?) { perform("paste_from_clipboard") }
    @objc public override func selectAll(_ sender: Any?) { perform("select_all") }
    /// Undo, Redo and Cut mean nothing to a terminal. They are answered here so that their menu
    /// items don't swallow ⌘Z, ⇧⌘Z and ⌘X: a menu item nobody answers still takes its key.
    // ponytail: these three items are therefore never greyed out over a terminal, and choosing
    // one with the mouse does nothing. Validate them by how they were invoked if that confuses.
    @objc func undo(_ sender: Any?) { passKeyToProgram() }
    @objc func redo(_ sender: Any?) { passKeyToProgram() }
    @objc func cut(_ sender: Any?) { passKeyToProgram() }

    /// Sends the ⌘ key press being handled right now on to the program, as if no menu item had
    /// claimed it. Does nothing when the action came from a click in the menu.
    private func passKeyToProgram() {
        guard let event = NSApp.currentEvent, event.type == .keyDown, event.modifierFlags.contains(.command) else { return }
        keyDown(with: event)
    }

    // MARK: Geometry, scale, window

    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { false }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSurfaceSize()
    }

    private func updateSurfaceSize() {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        let px = convertToBacking(bounds.size)
        ghostty_surface_set_size(surface, UInt32(px.width), UInt32(px.height))
    }

    /// How often this view has left its window (diagnostics: re-hosting should never do this).
    public private(set) var windowDetachCount = 0

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { windowDetachCount += 1 }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { updateFocus(); return }
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus), name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowOcclusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowScreenChanged),
                                               name: NSWindow.didChangeScreenNotification, object: window)
        // Re-send everything after a (re)parent: a surface moved between panes or windows keeps
        // rendering, but libghostty only learns the display, scale and size from us.
        windowScreenChanged()
        setVisible(visible)
    }

    @objc private func windowOcclusionChanged() { setVisible(visible) }

    @objc private func windowScreenChanged() {
        if let surface, let screen = window?.screen,
           let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 {
            ghostty_surface_set_display_id(surface, id)
        }
        viewDidChangeBackingProperties()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window {
            // We scale ourselves; stop Core Animation from scaling the layer contents too.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        guard let surface, bounds.width > 0 else { return }
        let fb = convertToBacking(bounds)
        ghostty_surface_set_content_scale(surface, fb.width / bounds.width, fb.height / bounds.height)
        updateSurfaceSize()
    }

    public override func updateTrackingAreas() {
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                                       owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }

    // MARK: Focus

    private var isFirstResponder = false

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { isFirstResponder = true; updateFocus() }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { isFirstResponder = false; returnSentAsLineFeed = false; updateFocus() }
        return ok
    }

    /// libghostty's focus (cursor style, focus reports to programs, key release on blur) follows
    /// what the user sees: first responder of the key window of the active app.
    @objc private func updateFocus() {
        focusDidChange(isFirstResponder && (Self.assumeAppActive || ((window?.isKeyWindow ?? false) && NSApp.isActive)))
    }

    private func focusDidChange(_ focused: Bool) {
        guard self.focused != focused else { return }
        self.focused = focused
        if !focused { suppressNextLeftMouseUp = false }
        if let surface { ghostty_surface_set_focus(surface, focused) }
        SecureInput.update()
        onFocusChange?(focused)
    }

    /// A click that only moved the keyboard to this terminal, which `localEvent` keeps from it.
    public static var onFocusClick: ((TerminalSurfaceView) -> Void)?

    private func localEvent(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyUp:
            guard event.modifierFlags.contains(.command), focused else { return event }
            keyUp(with: event)
            return nil
        case .leftMouseDown:
            guard let window, event.window === window,
                  let content = window.contentView,
                  content.hitTest(content.convert(event.locationInWindow, from: nil)) === self else { return event }
            suppressNextLeftMouseUp = false
            guard window.firstResponder !== self else { return event }
            window.makeFirstResponder(self)
            if NSApp.isActive && window.isKeyWindow {
                // The click only moved focus between panes: don't send it to the terminal. The app
                // is told, since an event monitor of its own that runs after this one never sees it.
                suppressNextLeftMouseUp = true
                Self.onFocusClick?(self)
                return nil
            }
            return event
        default:
            return event
        }
    }

    // MARK: Mouse

    private func mousePos(_ event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, p.x, bounds.height - p.y, Self.mods(event.modifierFlags))
    }

    private func mouseButton(_ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e, _ event: NSEvent) -> Bool {
        guard let surface else { return false }
        return ghostty_surface_mouse_button(surface, state, button, Self.mods(event.modifierFlags))
    }

    public override func mouseDown(with event: NSEvent) { _ = mouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, event) }
    public override func mouseUp(with event: NSEvent) {
        if suppressNextLeftMouseUp { suppressNextLeftMouseUp = false; return }
        _ = mouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, event)
        if let surface { ghostty_surface_mouse_pressure(surface, 0, 0) }
    }
    public override func rightMouseDown(with event: NSEvent) {
        if !mouseButton(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseDown(with: event) }
    }
    public override func rightMouseUp(with event: NSEvent) {
        if !mouseButton(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseUp(with: event) }
    }
    public override func otherMouseDown(with event: NSEvent) { _ = mouseButton(GHOSTTY_MOUSE_PRESS, Self.button(event.buttonNumber), event) }
    public override func otherMouseUp(with event: NSEvent) { _ = mouseButton(GHOSTTY_MOUSE_RELEASE, Self.button(event.buttonNumber), event) }
    /// Where another view lies over this one (the app's inspector over the terminals), the pointer
    /// is not the terminal's: it is reported as gone, so no link lights up, no program gets motion,
    /// and the pointer's shape is the other view's.
    private func covered(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView, let frame = content.superview,
              let hit = content.hitTest(frame.convert(event.locationInWindow, from: nil)) else { return false }
        return hit !== self && !hit.isDescendant(of: self)
    }
    public override func mouseMoved(with event: NSEvent) { if covered(event) { mouseExited(with: event) } else { mousePos(event) } }
    public override func mouseDragged(with event: NSEvent) { mousePos(event) }
    public override func rightMouseDragged(with event: NSEvent) { mousePos(event) }
    public override func otherMouseDragged(with event: NSEvent) { mousePos(event) }
    public override func mouseEntered(with event: NSEvent) { if covered(event) { mouseExited(with: event) } else { mousePos(event) } }
    public override func mouseExited(with event: NSEvent) {
        // Negative position = cursor left the viewport. Skip while dragging (drags keep reporting).
        guard let surface, NSEvent.pressedMouseButtons == 0 else { return }
        ghostty_surface_mouse_pos(surface, -1, -1, Self.mods(event.modifierFlags))
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX, y = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        if precise { x *= 2; y *= 2 } // Ghostty's tuning
        let momentum: Int32 = switch event.momentumPhase {
        case .began: 1
        case .stationary: 2
        case .changed: 3
        case .ended: 4
        case .cancelled: 5
        case .mayBegin: 6
        default: 0
        }
        ghostty_surface_mouse_scroll(surface, x, y, (precise ? 1 : 0) | (momentum << 1))
    }

    public override func pressureChange(with event: NSEvent) {
        if let surface { ghostty_surface_mouse_pressure(surface, UInt32(event.stage), Double(event.pressure)) }
    }

    func setMouseShape(_ shape: ghostty_action_mouse_shape_e) {
        let cursor: NSCursor = switch shape {
        case GHOSTTY_MOUSE_SHAPE_TEXT: .iBeam
        case GHOSTTY_MOUSE_SHAPE_POINTER: .pointingHand
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB: .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: .closedHand
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP: .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE: .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE: .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT: .iBeamCursorForVerticalLayout
        default: .arrow
        }
        cursor.set()
    }

    // MARK: Keyboard

    /// Programs that carry keys to another machine. In front of one, Shift+Return goes as Ctrl+J,
    /// a line feed. Ghostty sends Shift+Return as CSI 27;2;13~ (or CSI 13;2u with the kitty
    /// protocol), which a program on a server often can't read: it doesn't know the terminal,
    /// as TERM_PROGRAM doesn't cross ssh. Ctrl+J is a new line in Claude Code and Codex, and Return
    /// in a shell or an editor. Local programs get Shift+Return as before. A test may add a name.
    // ponytail: by the name in front, ssh only. A remote program that reads Shift+Return through
    // the kitty protocol (a Neovim <S-CR> mapping) gets Ctrl+J; add a per-host switch if that bites.
    public static var keyCarriers: Set<String> = ["ssh"]
    /// The Return key down was sent as Ctrl+J: its key up goes the same way.
    private var returnSentAsLineFeed = false

    /// The job in front of this terminal is led by one of `keyCarriers`.
    private var carriesKeysAway: Bool {
        guard let leader = foregroundProcesses.first else { return false }
        var name = [CChar](repeating: 0, count: 64)
        return proc_name(leader, &name, UInt32(name.count)) > 0 && Self.keyCarriers.contains(String(cString: name))
    }

    /// Ctrl+J straight to the terminal: Ghostty encodes it from the codepoint "j", whatever the
    /// keyboard layout (a made-up NSEvent would be read through the layout: on Dvorak the J key's
    /// code types "h", which would make Ctrl+H, a backspace).
    private func sendLineFeed(_ action: ghostty_input_action_e) {
        guard let surface else { return }
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.mods = GHOSTTY_MODS_CTRL
        ev.consumed_mods = GHOSTTY_MODS_NONE
        ev.keycode = 38 // kVK_ANSI_J
        ev.unshifted_codepoint = 0x6A // "j"
        _ = ghostty_surface_key(surface, ev)
    }

    public override func keyDown(with event: NSEvent) {
        guard let surface else { interpretKeyEvents([event]); return }
        if event.keyCode == 36 {
            // Shift+Return in front of ssh, unless an input method is composing (there it is the
            // input method's key): Ctrl+J (`keyCarriers`). Any other Return clears the flag.
            returnSentAsLineFeed = event.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift
                && markedText.length == 0 && carriesKeysAway
            if returnSentAsLineFeed {
                sendLineFeed(event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS)
                return
            }
        }

        // Translation mods handle option-as-alt; keep AppKit's hidden bits for dead keys.
        let translated = Self.flags(ghostty_surface_key_translation_mods(surface, Self.mods(event.modifierFlags)))
        var translationMods = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if translated.contains(flag) { translationMods.insert(flag) } else { translationMods.remove(flag) }
        }
        // Reuse the original event when nothing changed: Korean IMEs depend on event identity.
        let translationEvent: NSEvent = translationMods == event.modifierFlags ? event :
            NSEvent.keyEvent(with: event.type, location: event.locationInWindow, modifierFlags: translationMods,
                             timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                             characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                             charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                             isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        let markedTextBefore = markedText.length > 0
        let layoutBefore = markedTextBefore ? nil : Self.keyboardLayoutID
        lastPerformKeyEvent = nil

        interpretKeyEvents([translationEvent])

        // The key switched input sources (an IME took it): send nothing.
        if !markedTextBefore && layoutBefore != Self.keyboardLayoutID { return }

        syncPreedit(clearIfNeeded: markedTextBefore)
        let composing = markedText.length > 0 || markedTextBefore

        if markedTextBefore, let list = keyTextAccumulator, !list.isEmpty {
            // The IME committed preedit text while handling this key: send the text, and replay
            // only keys that should still act on the terminal (arrows).
            for text in list where !Self.isComposingControl(text, composing: composing) {
                _ = committedText(action, text)
            }
            if Self.shouldReplayAfterCommit(translationEvent) {
                _ = keyAction(action, event: event, translationEvent: translationEvent)
            }
            return
        }
        if let list = keyTextAccumulator, !list.isEmpty {
            for text in list where !Self.isComposingControl(text, composing: composing) {
                _ = keyAction(action, event: event, translationEvent: translationEvent, text: text)
            }
        } else {
            if Self.isComposingControl(event.characters, composing: composing) { return }
            _ = keyAction(action, event: event, translationEvent: translationEvent,
                          text: Self.ghosttyCharacters(translationEvent), composing: composing)
        }
    }

    public override func keyUp(with event: NSEvent) {
        if event.keyCode == 36, returnSentAsLineFeed {
            returnSentAsLineFeed = false
            sendLineFeed(GHOSTTY_ACTION_RELEASE)
            return
        }
        _ = keyAction(GHOSTTY_ACTION_RELEASE, event: event)
    }

    /// Command/control keys: let the main menu (our app shortcuts, Edit > Copy/Paste) try first.
    /// If nothing claims the key, AppKit calls doCommand, which re-sends it so it is encoded.
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, focused else { return false }
        let equivalent: String
        switch event.charactersIgnoringModifiers {
        case "\r":
            guard event.modifierFlags.contains(.control) else { return false }
            equivalent = "\r"
        case "/":
            // ctrl+/ → ctrl+_ (avoids the system beep)
            guard event.modifierFlags.contains(.control),
                  event.modifierFlags.isDisjoint(with: [.shift, .command, .option]) else { return false }
            equivalent = "_"
        default:
            if event.timestamp == 0 { return false }
            if !event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control) {
                lastPerformKeyEvent = nil
                return false
            }
            if let last = lastPerformKeyEvent, last == event.timestamp {
                lastPerformKeyEvent = nil
                equivalent = event.characters ?? ""
            } else {
                lastPerformKeyEvent = event.timestamp
                return false
            }
        }
        guard let final = NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                                           timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                                           characters: equivalent, charactersIgnoringModifiers: equivalent,
                                           isARepeat: event.isARepeat, keyCode: event.keyCode) else { return false }
        keyDown(with: final)
        return true
    }

    public override func doCommand(by selector: Selector) {
        // An unclaimed command key from performKeyEquivalent: send it back through so keyDown encodes it.
        if let last = lastPerformKeyEvent, let current = NSApp.currentEvent, last == current.timestamp {
            NSApp.sendEvent(current)
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        let mod: UInt32
        switch event.keyCode {
        case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        if hasMarkedText() { return }
        var action = GHOSTTY_ACTION_RELEASE
        if Self.mods(event.modifierFlags).rawValue & mod != 0 {
            let raw = event.modifierFlags.rawValue
            let sidePressed = switch event.keyCode {
            case 0x3C: raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0
            case 0x3E: raw & UInt(NX_DEVICERCTLKEYMASK) != 0
            case 0x3D: raw & UInt(NX_DEVICERALTKEYMASK) != 0
            case 0x36: raw & UInt(NX_DEVICERCMDKEYMASK) != 0
            default: true
            }
            if sidePressed { action = GHOSTTY_ACTION_PRESS }
        }
        _ = keyAction(action, event: event)
    }

    private func keyAction(_ action: ghostty_input_action_e, event: NSEvent, translationEvent: NSEvent? = nil,
                           text: String? = nil, composing: Bool = false) -> Bool {
        guard let surface else { return false }
        var ev = Self.keyEvent(event, action, translationMods: translationEvent?.modifierFlags)
        ev.composing = composing
        if let text, !text.isEmpty, let first = text.unicodeScalars.first, first.value >= 0x20, first.value != 0x7F {
            return text.withCString { ev.text = $0; return ghostty_surface_key(surface, ev) }
        }
        return ghostty_surface_key(surface, ev)
    }

    /// IME/dictation output is sent as typed keys, never as a paste.
    private func committedText(_ action: ghostty_input_action_e, _ text: String) -> Bool {
        guard let surface else { return false }
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.mods = GHOSTTY_MODS_NONE
        ev.consumed_mods = GHOSTTY_MODS_NONE
        return text.withCString { ev.text = $0; return ghostty_surface_key(surface, ev) }
    }

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let s = markedText.string
            s.withCString { ghostty_surface_preedit(surface, $0, UInt(s.utf8.count)) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    // MARK: Clipboard (called from libghostty during app tick / surface calls, main thread)

    func readClipboard(_ loc: ghostty_clipboard_e, state: UnsafeMutableRawPointer?,
                       mimes: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, list: Bool) -> ghostty_clipboard_read_result_e {
        guard let surface, loc == GHOSTTY_CLIPBOARD_STANDARD else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
        // ponytail: text and file paths only. A copied picture is not pasted; programs that take
        // pictures read the clipboard themselves on Ctrl+V, which reaches them.
        var wantsText = false
        for i in 0..<count { if let p = mimes?[i], String(cString: p) == "text/plain" { wantsText = true } }
        let text = wantsText ? Self.clipboardText : nil
        if text == nil && !list { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
        // A listing (paste events, kitty list reads) reports what is there without reading it.
        let hasText = NSPasteboard.general.availableType(from: [.fileURL, .string]) != nil
        Self.complete(surface, state: state, text: text, available: (list || text != nil) && hasText ? ["text/plain"] : [])
        return GHOSTTY_CLIPBOARD_READ_STARTED
    }

    /// What a paste types: for files copied in Finder their full paths, written so that a shell
    /// reads each as one word (`shellPath`), separated by spaces (as text such a copy is only
    /// the bare file names). Otherwise the text.
    private static var clipboardText: String? {
        let pasteboard = NSPasteboard.general
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !files.isEmpty else { return pasteboard.string(forType: .string) }
        return files.map { shellPath($0.path) }.joined(separator: " ")
    }

    /// A path as one word for a shell. Letters, digits, "/._-+,:@%" and everything beyond ASCII
    /// go in as they are; every other character gets a backslash in front (a list of what is
    /// harmless, not of what is dangerous: shells and their options differ in the second; "="
    /// is not on it because zsh can look up what follows one as a command's path). It
    /// goes by code point, so a quote followed by a combining accent is still a quote.
    /// A name can also hold control characters, and those must never be typed as they are: a
    /// line break would end the command and run the rest of the name as the next one, an escape
    /// character is a key press to the shell's editor. Such a path is written as `$'...'` with
    /// every character that is not on the list as its bytes (`\xNN`), so no quote, backslash,
    /// "!" or "$" of its own is left in it. zsh and bash (the Mac's own 3.2 included) read that
    /// back as the same name. (fish does not know the form and reports an error; nothing runs.)
    public static func shellPath(_ path: String) -> String {
        func plain(_ scalar: Unicode.Scalar) -> Bool {
            let v = scalar.value
            // 0xA0 and up: beyond ASCII and beyond the second block of control characters.
            return v >= 0xA0 || (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
                || "/._-+,:@%".unicodeScalars.contains(scalar)
        }
        var out = ""
        if path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            out = "$'"
            for scalar in path.unicodeScalars {
                if plain(scalar) { out.unicodeScalars.append(scalar) } else { for byte in String(scalar).utf8 { out += String(format: "\\x%02x", byte) } }
            }
            return out + "'"
        }
        for scalar in path.unicodeScalars {
            if !plain(scalar) { out += "\\" }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    func confirmReadClipboard(_ confirm: UnsafePointer<ghostty_clipboard_confirm_s>?, state: UnsafeMutableRawPointer?,
                              request: ghostty_clipboard_request_e) {
        guard let surface else { return }
        guard let c = confirm?.pointee else { ghostty_surface_deny_clipboard_request(surface, state); return }
        // Copy what the callback lends us: the sheet answers later, with exactly this data.
        var text: String?
        if let contents = c.contents {
            for i in 0..<c.contents_len where String(cString: contents[i].mime) == "text/plain" {
                text = String(decoding: UnsafeRawBufferPointer(start: contents[i].data, count: contents[i].len), as: UTF8.self)
            }
        }
        var available: [String] = []
        if let list = c.available {
            for i in 0..<c.available_len { if let p = list[i] { available.append(String(cString: p)) } }
        }
        // The wording must match what "OK" does: send the clipboard to a program, change it, or paste.
        let alert = NSAlert()
        switch request {
        case GHOSTTY_CLIPBOARD_REQUEST_PASTE:
            alert.messageText = "Paste this text?"
            alert.informativeText = "The text may run commands (it has newlines or control characters):\n\n" + String((text ?? "").prefix(600))
            alert.addButton(withTitle: "Paste")
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ, GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ:
            alert.messageText = "Allow this terminal to read your clipboard?"
            alert.informativeText = "A program in the terminal (possibly on a remote host) asked for your clipboard contents."
            alert.addButton(withTitle: "Allow")
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE, GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE:
            alert.messageText = "Allow this terminal to change your clipboard?"
            alert.informativeText = "A program in the terminal wants to put this on your clipboard:\n\n" + String((text ?? "").prefix(600))
            alert.addButton(withTitle: "Allow")
        default:
            ghostty_surface_deny_clipboard_request(surface, state)
            return
        }
        alert.addButton(withTitle: "Cancel")
        if let state { pendingClipboard.append(state) }
        let finish: (Bool) -> Void = { [weak self] ok in
            // Resolve exactly once; close() already denied it if the tab went away.
            guard let self, let surface = self.surface, let state, self.pendingClipboard.contains(state) else { return }
            self.pendingClipboard.removeAll { $0 == state }
            if ok { Self.complete(surface, state: state, text: text, available: available, confirmed: true) }
            else { ghostty_surface_deny_clipboard_request(surface, state) }
        }
        if let window { alert.beginSheetModal(for: window) { finish($0 == .alertFirstButtonReturn) } }
        else { finish(alert.runModal() == .alertFirstButtonReturn) }
    }

    func writeClipboard(_ loc: ghostty_clipboard_e, content: UnsafePointer<ghostty_clipboard_content_s>?, len: Int, confirm: Bool) {
        guard loc == GHOSTTY_CLIPBOARD_STANDARD, let content else { return }
        var text: String?
        for i in 0..<len where content[i].mime != nil && String(cString: content[i].mime) == "text/plain" {
            text = String(decoding: UnsafeRawBufferPointer(start: content[i].data, count: content[i].len), as: UTF8.self)
        }
        guard let text else { return }
        let write = { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        guard confirm else { write(); return }
        let alert = NSAlert()
        alert.messageText = "Allow this terminal to set your clipboard?"
        alert.informativeText = String(text.prefix(600))
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        if let window { alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { write() } } }
        else if alert.runModal() == .alertFirstButtonReturn { write() }
    }

    private static func complete(_ surface: ghostty_surface_t, state: UnsafeMutableRawPointer?, text: String?,
                                 available: [String], confirmed: Bool = false) {
        let mime = strdup("text/plain")!
        let data = strdup(text ?? "")!
        let avail = available.map { strdup($0) }
        defer { free(mime); free(data); avail.forEach { free($0) } }
        var contents = text == nil ? [] : [ghostty_clipboard_content_s(mime: mime, data: data, len: strlen(data))]
        var availPtrs: [UnsafePointer<CChar>?] = avail.map { UnsafePointer($0) }
        contents.withUnsafeMutableBufferPointer { c in
            availPtrs.withUnsafeMutableBufferPointer { a in
                var done = ghostty_clipboard_complete_s(contents: c.baseAddress, contents_len: c.count,
                                                        available: a.baseAddress, available_len: a.count,
                                                        confirmed: confirmed, remember: false)
                ghostty_surface_complete_clipboard_request(surface, &done, state)
            }
        }
    }

    // MARK: Inspection (self-test, later accessibility)

    /// The text in the visible viewport.
    public func visibleText() -> String {
        guard let surface else { return "" }
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }

    private static let ciContext = CIContext()

    /// The last frame libghostty presented. Reads the IOSurface libghostty sets as this view's
    /// layer contents, so it needs no screen-recording permission.
    public func snapshot() -> CGImage? {
        guard let contents = layer?.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { return nil }
        let image = CIImage(ioSurface: unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self))
        return Self.ciContext.createCGImage(image, from: image.extent)
    }

    // MARK: Helpers

    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var m = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { m |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { m |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { m |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { m |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(m)
    }

    static func flags(_ mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var f = NSEvent.ModifierFlags()
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { f.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { f.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { f.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { f.insert(.command) }
        return f
    }

    static func keyEvent(_ event: NSEvent, _ action: ghostty_input_action_e, translationMods: NSEvent.ModifierFlags?) -> ghostty_input_key_s {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = UInt32(event.keyCode)
        ev.text = nil
        ev.composing = false
        ev.mods = mods(event.modifierFlags)
        // Heuristic from Ghostty: control and command never contribute to text translation.
        ev.consumed_mods = mods((translationMods ?? event.modifierFlags).subtracting([.control, .command]))
        ev.unshifted_codepoint = 0
        if event.type == .keyDown || event.type == .keyUp,
           let cp = event.characters(byApplyingModifiers: [])?.unicodeScalars.first {
            ev.unshifted_codepoint = cp.value
        }
        return ev
    }

    /// Text for a key event; control characters and function-key PUA codepoints are left to Ghostty's encoder.
    static func ghosttyCharacters(_ event: NSEvent) -> String? {
        guard let chars = event.characters else { return nil }
        if chars.count == 1, let s = chars.unicodeScalars.first {
            if s.value < 0x20 { return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control)) }
            if s.value >= 0xF700 && s.value <= 0xF8FF { return nil }
        }
        return chars
    }

    static func isComposingControl(_ text: String?, composing: Bool) -> Bool {
        guard composing, let text, text.unicodeScalars.count == 1, let s = text.unicodeScalars.first else { return false }
        return s.value < 0x20
    }

    static func shouldReplayAfterCommit(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 0x7D, 0x7C, 0x7E: return true // down, right, up
        case 0x7B: return !event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]) // left
        default: return false
        }
    }

    static func button(_ n: Int) -> ghostty_input_mouse_button_e {
        switch n {
        case 0: GHOSTTY_MOUSE_LEFT
        case 1: GHOSTTY_MOUSE_RIGHT
        case 2: GHOSTTY_MOUSE_MIDDLE
        case 3: GHOSTTY_MOUSE_EIGHT
        case 4: GHOSTTY_MOUSE_NINE
        default: GHOSTTY_MOUSE_UNKNOWN
        }
    }

    static var keyboardLayoutID: String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}

// MARK: NSTextInputClient (IME)

extension TerminalSurfaceView: @preconcurrency NSTextInputClient {
    public func hasMarkedText() -> Bool { markedText.length > 0 }
    public func markedRange() -> NSRange { markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange() }

    public func selectedRange() -> NSRange {
        guard let surface else { return NSRange() }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return NSRange() }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString: markedText = NSMutableAttributedString(attributedString: v)
        case let v as String: markedText = NSMutableAttributedString(string: v)
        default: return
        }
        // Outside keyDown (e.g. switching layouts mid-composition) update preedit right away.
        if keyTextAccumulator == nil { syncPreedit() }
    }

    public func unmarkText() {
        if markedText.length > 0 { markedText.mutableString.setString(""); syncPreedit() }
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let surface, range.length > 0 else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSAttributedString(string: String(cString: text.text))
    }

    public func characterIndex(for point: NSPoint) -> Int { 0 }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return NSRect(origin: frame.origin, size: .zero) }
        var x = 0.0, y = 0.0, w = Double(cellSize.width), h = Double(cellSize.height)
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        if range.length == 0, w > 0 { w = 0; x += Double(cellSize.width) * Double(range.location) }
        // Ghostty's origin is top-left; AppKit's is bottom-left.
        let viewRect = NSRect(x: x, y: Double(bounds.height) - y, width: w, height: max(h, Double(cellSize.height)))
        let winRect = convert(viewRect, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        guard NSApp.currentEvent != nil else { return }
        var chars: String
        switch string {
        case let v as NSAttributedString: chars = v.string
        case let v as String:
            let u = Array(v.utf16)
            if u.count == 1, UTF16.isLeadSurrogate(u[0]) { leadSurrogate = u[0]; return }
            if u.count == 1, UTF16.isTrailSurrogate(u[0]) {
                guard let lead = leadSurrogate else { return }
                chars = String(decoding: [lead, u[0]], as: UTF16.self)
            } else {
                chars = v
            }
            leadSurrogate = nil
        default: return
        }
        unmarkText()
        if keyTextAccumulator != nil { keyTextAccumulator?.append(chars); return }
        if !chars.isEmpty { _ = committedText(GHOSTTY_ACTION_PRESS, chars) }
    }
}

private func withOptionalCString<T>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
    guard let s else { return body(nil) }
    return s.withCString { body($0) }
}

/// macOS Secure Event Input while a focused terminal is at a password prompt (libghostty detects
/// it and sends SECURE_INPUT). Keeps other processes with Input Monitoring from reading the
/// password. Balanced: enabled at most once, always disabled when no longer wanted.
@MainActor
enum SecureInput {
    private static var enabled = false

    static func update() {
        let want = NSApp.isActive && TerminalSurfaceView.live.allObjects.contains { $0.passwordInput && $0.isFocusedForSecureInput }
        guard want != enabled else { return }
        enabled = want
        if want { EnableSecureEventInput() } else { DisableSecureEventInput() }
    }
}
