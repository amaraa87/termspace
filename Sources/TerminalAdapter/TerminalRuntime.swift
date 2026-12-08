// The one place the app talks to libghostty's app-level API.
// Callback plumbing adapted from Ghostty's macOS app (macos/Sources/Ghostty/Ghostty.App.swift),
// MIT License, Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors.
import AppKit
import GhosttyKit

/// Something a terminal session reports to the host. Only signals libghostty parses itself;
/// nothing here is inferred from terminal text.
public enum TerminalEvent {
    case title(String)
    case pwd(String)
    case bell
    case notification(title: String, body: String)
    /// A program reports how far along it is (OSC 9;4), as agents and build tools do while they
    /// work. `percent` is nil when it only says "busy". `.none` = it stopped reporting.
    case progress(TerminalProgress, percent: Int?)
    /// A command the shell ran has ended and the shell is back. Shell integration marks the start
    /// and the end of every command in zsh, fish and bash 4 or later; the Mac's own /bin/bash
    /// (3.2) gets no integration from Ghostty, so it never sends this.
    case commandFinished
    case childExited(exitCode: UInt32)
    /// The surface asked to close (e.g. `exit`). `processAlive` = a process is still running.
    case closeRequested(processAlive: Bool)
}

public enum TerminalProgress: Equatable, Sendable { case none, running, busy, error, paused }

public enum TerminalError: Error { case initFailed, configFailed, appFailed, surfaceFailed }

@MainActor
public final class TerminalRuntime {
    let app: ghostty_app_t
    private var config: ghostty_config_t
    public private(set) var diagnostics: [String] = []

    /// Global libghostty init. Call once, before creating a runtime.
    /// Only argv[0] is passed so our own arguments never reach Ghostty's `+action` parser.
    public static func bootstrap(resourcesDir: URL) throws {
        // Release builds of libghostty prefer this env var over bundle lookup, so a value
        // inherited from Ghostty.app would otherwise win (src/os/resourcesdir.zig).
        setenv("GHOSTTY_RESOURCES_DIR", resourcesDir.path, 1)
        // Without this, a launch from Xcode or a shell counts as "not from the desktop" and
        // libghostty inherits that cwd and $SHELL instead of home + login shell (src/os/desktop.zig).
        setenv("GHOSTTY_MAC_LAUNCH_SOURCE", "app", 1)
        // Rule: no setenv/unsetenv after this point. ghostty_init keeps a slice of `environ`,
        // and every new terminal copies its environment from it.
        // libghostty keeps this argv for the life of the process (src/main_c.zig, global.init),
        // so it must not be a temporary. Intentionally never freed.
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 2)
        argv[0] = strdup(CommandLine.arguments.first ?? "termspace")
        argv[1] = nil
        guard ghostty_init(1, argv) == GHOSTTY_SUCCESS else { throw TerminalError.initFailed }
    }

    /// `configFile` is our generated Ghostty config. The user's own Ghostty config files are
    /// deliberately never loaded (no ghostty_config_load_default_files).
    /// `dark` sets the colour scheme before any surface exists (libghostty's default is light).
    public init(configFile: URL, dark: Bool) throws {
        guard let (cfg, messages) = Self.loadConfig(configFile) else { throw TerminalError.configFailed }
        config = cfg
        diagnostics = messages
        var runtime = ghostty_runtime_config_s(
            userdata: nil,
            supports_selection_clipboard: false,
            wakeup_cb: { _ in DispatchQueue.main.async { TerminalRuntime.current?.tick() } },
            action_cb: { app, target, action in
                MainActor.assumeIsolated { TerminalRuntime.handleAction(target: target, action: action) }
            },
            read_clipboard_cb: { ud, loc, state, mimes, count, list in
                MainActor.assumeIsolated {
                    TerminalSurfaceView.from(ud)?.readClipboard(loc, state: state, mimes: mimes, count: count, list: list)
                        ?? GHOSTTY_CLIPBOARD_READ_UNSUPPORTED
                }
            },
            confirm_read_clipboard_cb: { ud, confirm, state, request in
                MainActor.assumeIsolated {
                    TerminalSurfaceView.from(ud)?.confirmReadClipboard(confirm, state: state, request: request)
                }
            },
            write_clipboard_cb: { ud, loc, content, len, confirm in
                MainActor.assumeIsolated {
                    TerminalSurfaceView.from(ud)?.writeClipboard(loc, content: content, len: len, confirm: confirm)
                }
            },
            close_surface_cb: { ud, processAlive in
                // Can fire re-entrantly from inside ghostty_surface_key / app_tick, so only enqueue.
                let view = TerminalSurfaceView.from(ud)
                DispatchQueue.main.async { view?.emit(.closeRequested(processAlive: processAlive)) }
            })
        guard let app = ghostty_app_new(&runtime, cfg) else { throw TerminalError.appFailed }
        self.app = app
        Self.current = self
        ghostty_app_set_focus(app, NSApp.isActive)
        colorScheme = dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
        ghostty_app_set_color_scheme(app, colorScheme)
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { ghostty_app_set_focus(self.app, true); SecureInput.update() } }
        }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { ghostty_app_set_focus(self.app, false); SecureInput.update() } }
        }
        nc.addObserver(forName: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { ghostty_app_keyboard_changed(self.app) } }
        }
    }

    // ponytail: one runtime per process (libghostty's model); the static is how C callbacks find it.
    nonisolated(unsafe) static weak var current: TerminalRuntime?

    /// True when a live terminal runs something other than an idle shell. Counts only open tabs:
    /// libghostty's own app-level check also counts tabs closed but not yet freed.
    public var needsConfirmQuit: Bool { TerminalSurfaceView.live.allObjects.contains { $0.needsConfirmClose } }

    /// Re-read our generated config and apply it live. Running shells are not restarted.
    public func reloadConfig(_ configFile: URL) {
        guard let (cfg, messages) = Self.loadConfig(configFile) else { return }
        diagnostics = messages
        ghostty_app_update_config(app, cfg)
        ghostty_config_free(config)
        config = cfg
    }

    private(set) var colorScheme = GHOSTTY_COLOR_SCHEME_DARK

    public func setColorScheme(dark: Bool) {
        let scheme = dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT
        colorScheme = scheme
        ghostty_app_set_color_scheme(app, scheme)
        // The app call alone leaves existing surfaces unchanged (src/App.zig).
        for view in TerminalSurfaceView.live.allObjects { view.setColorScheme(scheme) }
    }

    /// Throws when libghostty can't start the terminal (PTY, fork, Metal or font failure).
    /// `command` nil = the user's login shell. `environment` adds variables for this terminal only.
    public func makeSurface(workingDirectory: String? = nil, command: String? = nil,
                            environment: [String: String] = [:]) throws -> TerminalSurfaceView {
        let view = TerminalSurfaceView(app: app, workingDirectory: workingDirectory, command: command, environment: environment)
        guard view.surface != nil else { throw TerminalError.surfaceFailed }
        view.setColorScheme(colorScheme)
        return view
    }

    func tick() { ghostty_app_tick(app) }

    private static func loadConfig(_ url: URL) -> (ghostty_config_t, [String])? {
        guard let cfg = ghostty_config_new() else { return nil }
        url.path.withCString { ghostty_config_load_file(cfg, $0) }
        ghostty_config_finalize(cfg)
        let count = ghostty_config_diagnostics_count(cfg)
        let messages = (0..<count).map { String(cString: ghostty_config_get_diagnostic(cfg, $0).message) }
        if !messages.isEmpty { NSLog("[Termspace] ghostty config diagnostics: %@", messages.joined(separator: "; ")) }
        return (cfg, messages)
    }

    /// Returns true when handled. Unknown or unsupported actions return false so libghostty
    /// falls back to its default (usually nothing).
    private static func handleAction(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        if action.tag == GHOSTTY_ACTION_RELOAD_CONFIG, let runtime = current {
            // A colour-scheme change makes each surface ask for its own soft reload. Answer per
            // surface: app-wide update here would redo every surface once per surface.
            if target.tag == GHOSTTY_TARGET_SURFACE, let s = target.target.surface {
                ghostty_surface_update_config(s, runtime.config)
            } else {
                ghostty_app_update_config(runtime.app, runtime.config)
            }
            return true
        }
        guard target.tag == GHOSTTY_TARGET_SURFACE,
              let surface = target.target.surface,
              let view = TerminalSurfaceView.from(ghostty_surface_userdata(surface)) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            guard let p = action.action.set_title.title else { return false }
            view.emit(.title(String(cString: p)))
        case GHOSTTY_ACTION_PWD:
            guard let p = action.action.pwd.pwd else { return false }
            view.emit(.pwd(String(cString: p)))
        case GHOSTTY_ACTION_RING_BELL:
            view.emit(.bell)
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let n = action.action.desktop_notification
            view.emit(.notification(title: n.title.map { String(cString: $0) } ?? "",
                                    body: n.body.map { String(cString: $0) } ?? ""))
        case GHOSTTY_ACTION_PROGRESS_REPORT:
            let p = action.action.progress_report
            let state: TerminalProgress = switch p.state {
            case GHOSTTY_PROGRESS_STATE_SET: .running
            case GHOSTTY_PROGRESS_STATE_ERROR: .error
            case GHOSTTY_PROGRESS_STATE_INDETERMINATE: .busy
            case GHOSTTY_PROGRESS_STATE_PAUSE: .paused
            default: .none
            }
            view.emit(.progress(state, percent: p.progress >= 0 ? Int(p.progress) : nil))
        case GHOSTTY_ACTION_COMMAND_FINISHED:
            view.emit(.commandFinished)
        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            view.emit(.childExited(exitCode: action.action.child_exited.exit_code))
            return false // let libghostty print its "process exited" message
        case GHOSTTY_ACTION_CELL_SIZE:
            let c = action.action.cell_size
            view.cellSize = view.convertFromBacking(NSSize(width: Double(c.width), height: Double(c.height)))
        case GHOSTTY_ACTION_MOUSE_SHAPE:
            view.setMouseShape(action.action.mouse_shape)
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            NSCursor.setHiddenUntilMouseMoves(action.action.mouse_visibility == GHOSTTY_MOUSE_HIDDEN)
        case GHOSTTY_ACTION_OPEN_URL:
            // Always return true: false makes libghostty open the URL itself, bypassing this policy.
            // Link targets come from program output (or a remote host), so only web links open.
            // ponytail: file:// and other schemes are refused; add a confirm dialog when someone needs them.
            let u = action.action.open_url
            guard let p = u.url else { return true }
            let s = String(decoding: UnsafeRawBufferPointer(start: p, count: Int(u.len)), as: UTF8.self)
            if let url = URL(string: s), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            } else {
                NSLog("[Termspace] refused to open link: %@", s)
            }
        case GHOSTTY_ACTION_SECURE_INPUT:
            switch action.action.secure_input {
            case GHOSTTY_SECURE_INPUT_ON: view.passwordInput = true
            case GHOSTTY_SECURE_INPUT_OFF: view.passwordInput = false
            default: view.passwordInput.toggle()
            }
        default:
            return false
        }
        return true
    }
}
