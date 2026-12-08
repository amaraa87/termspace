import AppKit
import SwiftUI
import UserNotifications

/// What a tab wants from the user. Set only from signals the terminal engine parsed itself (a
/// bell, a desktop notification), never guessed from terminal text.
enum Attention: Int, Comparable {
    case none, bell, notification

    /// A stronger signal wins: a bell never hides a notification (callers keep `max(old, new)`).
    static func < (a: Attention, b: Attention) -> Bool { a.rawValue < b.rawValue }

    /// The colour of the dot on a tab and on its pane's header. nil = no dot.
    @MainActor var color: NSColor? {
        switch self {
        case .none: nil
        case .bell: Palette.muted
        // The theme's warning (amber), as everywhere a session waits for the user: it must stand
        // out from the accent, and it follows the theme (Termspace-Colors.json).
        case .notification: Palette.warning
        }
    }

    /// What a screen reader says after the tab's or workspace's name. nil = nothing.
    var label: String? {
        switch self {
        case .none: nil
        case .bell: "bell"
        case .notification: "notification"
        }
    }
}

/// One notification shown inside the window. Its text comes from a program in a terminal (maybe
/// on a remote host), so it is only ever shown as plain text.
struct Toast: Identifiable, Equatable {
    let id: UUID
    var tabID: UUID
    var title: String
    var body: String
    /// Lines the body may take: 1 for a terminal's, 3 for the app's own notices. A toast stays
    /// one lifetime per line, and is taller by `ToastView.lineHeight` for each line past the first.
    var lines = 1
}

/// The stack of toasts at the bottom right. A plain function of what it is given, like the
/// sidebar: `ToastPresenter` sets a new value whenever the toasts change.
struct ToastView: View {
    /// Top to bottom; the newest is last, nearest the corner.
    var toasts: [Toast] = []
    /// A toast was clicked: go to this tab.
    var onActivate: (UUID) -> Void = { _ in }
    /// The "x" of this toast was clicked.
    var onDismiss: (UUID) -> Void = { _ in }
    /// The app's colours when this value was made. Part of the value, not read from `Palette`
    /// while drawing: SwiftUI draws a view again only when its value has changed.
    var chrome = Palette.current

    static let width: CGFloat = 280
    static let height: CGFloat = 52
    static let lineHeight: CGFloat = 14
    /// What the title and the body get across: the card less its padding, the icon, the one gap
    /// after it and the "x". A window too narrow for the card narrows the text too.
    static let textWidth: CGFloat = width - 14 - iconWidth - 12 - closeInset - closeSize
    static let iconWidth: CGFloat = 24
    static let spacing: CGFloat = 8
    static let margin: CGFloat = 10
    static let closeSize: CGFloat = 24
    static let closeInset: CGFloat = 4
    /// Not in Palette: the soft shadow that lifts a toast off the terminal behind it.
    static let shadow = Color.black.opacity(0.35)

    static func height(of toast: Toast) -> CGFloat { height + CGFloat(max(toast.lines, 1) - 1) * lineHeight }

    /// Where `toasts` sit in a view of `size`, top to bottom, y running down. The sizes are fixed
    /// so that this can be worked out without asking SwiftUI: the host uses it to let clicks
    /// beside the toasts through, and the self-test uses it to aim.
    static func frames(_ toasts: [Toast], in size: CGSize) -> [CGRect] {
        let w = max(0, min(width, size.width - 2 * margin))
        var y = size.height - margin - toasts.reduce(0) { $0 + height(of: $1) } - CGFloat(max(toasts.count - 1, 0)) * spacing
        return toasts.map { toast in
            defer { y += height(of: toast) + spacing }
            return CGRect(x: size.width - margin - w, y: y, width: w, height: height(of: toast))
        }
    }

    /// Whether `title` fits on one line and `body` on `lines`, as drawn (for the self-test; a few
    /// points to spare, since SwiftUI may break a line a little earlier than this measure).
    static func fits(title: String, body: String, lines: Int) -> Bool {
        func taken(_ text: String, _ font: NSFont) -> CGFloat {
            let line = ceil(font.ascender - font.descender + font.leading)
            let used = (text as NSString).boundingRect(with: NSSize(width: textWidth - 6, height: 1000),
                                                      options: .usesLineFragmentOrigin, attributes: [.font: font]).height
            return (used / line).rounded()
        }
        return taken(title, .systemFont(ofSize: 13, weight: .semibold)) <= 1 && taken(body, .systemFont(ofSize: 11)) <= CGFloat(lines)
    }

    /// The middle of the "x" of a toast with this frame (for the self-test).
    static func closeCenter(in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.maxX - closeInset - closeSize / 2, y: frame.minY + closeInset + closeSize / 2)
    }

    var body: some View {
        VStack(spacing: Self.spacing) {
            ForEach(toasts) { card($0) }
        }
        .padding(Self.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    private func card(_ toast: Toast) -> some View {
        // The "x" lies on top of the card's button, not inside it: a button inside a button's
        // label would not get its own clicks.
        ZStack(alignment: .topTrailing) {
            Button { onActivate(toast.tabID) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "bubble.left").font(.system(size: 17)).foregroundStyle(Color(nsColor: chrome.accent))
                        .frame(width: Self.iconWidth)
                    VStack(alignment: .leading, spacing: 3) {
                        if !toast.title.isEmpty {
                            Text(toast.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(nsColor: chrome.text)).lineLimit(1)
                        }
                        if !toast.body.isEmpty {
                            Text(toast.body).font(.system(size: 11)).foregroundStyle(Color(nsColor: chrome.secondary)).lineLimit(max(toast.lines, 1))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading) // no Spacer: it would take a second 12 pt gap out of `textWidth`
                }
                .padding(.leading, 14).padding(.trailing, Self.closeInset + Self.closeSize)
                .frame(maxWidth: Self.width)
                .frame(height: Self.height(of: toast))
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: chrome.activeTab)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: chrome.accent).opacity(0.35)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .shadow(color: Self.shadow, radius: 8, y: 2)
            .accessibilityLabel([toast.title, toast.body].filter { !$0.isEmpty }.joined(separator: ", "))
            // The app's own notices (more than one line) come from no terminal: a click only closes them.
            .accessibilityHint(toast.lines > 1 ? "Closes this notice" : "Shows the terminal that sent this")

            Button { onDismiss(toast.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                    .frame(width: Self.closeSize, height: Self.closeSize).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(nsColor: chrome.muted))
            .padding(Self.closeInset)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notification")
        }
    }
}

/// Hosts the toasts. It lies over the whole pane area, so it must be invisible to the mouse
/// everywhere except on a toast, and it never takes the keyboard from the terminal.
final class ToastHost: NSHostingView<ToastView> {
    required init(rootView: ToastView) {
        super.init(rootView: rootView)
        sizingOptions = [] // the window's size is ours to decide, not the toasts'
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A toast works on the first click even when the window is not key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    /// Where the toasts are, in this view's coordinates, top to bottom. A hosting view is
    /// flipped, so its y runs down like SwiftUI's and the frames need no conversion.
    var toastFrames: [NSRect] { ToastView.frames(rootView.toasts, in: bounds.size) }

    /// Only a toast catches the mouse. Anywhere else the answer is "nothing here", so the click,
    /// scroll or drag goes to the terminal behind.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview) // `point` is in the superview's coordinates
        return toastFrames.contains { $0.contains(p) } ? super.hitTest(point) : nil
    }
}

/// Holds the toasts on screen and keeps the host view showing them.
@MainActor
final class ToastPresenter {
    /// Lay this over the pane area, above it.
    let host = ToastHost(rootView: ToastView())
    /// A toast was clicked: go to this tab.
    var onActivate: (UUID) -> Void = { _ in }
    /// How long a toast stays when nobody closes it.
    var lifetime: Duration = .seconds(6)
    static let limit = 3

    private(set) var toasts: [Toast] = [] {
        didSet {
            // Every cleared mark asks for its tab's toast to go, and most have none.
            guard toasts != oldValue else { return }
            // A toast that left, however it left, no longer needs its timer.
            for old in oldValue where !toasts.contains(where: { $0.id == old.id }) { timers.removeValue(forKey: old.id)?.cancel() }
            sync()
        }
    }
    /// One sleeping task per toast on screen; it removes the toast when its time is up.
    private var timers: [UUID: Task<Void, Never>] = [:]

    init() { sync() }

    /// The stack after `toast` joins it: one toast per tab (a new one takes the old one's place),
    /// the newest last, and only the newest `limit` are kept.
    static func stacked(_ toasts: [Toast], adding toast: Toast) -> [Toast] {
        Array((toasts.filter { $0.tabID != toast.tabID && $0.id != toast.id } + [toast]).suffix(limit))
    }

    /// Shows a toast. One with neither title nor body is ignored.
    func show(_ toast: Toast) {
        guard !(toast.title.isEmpty && toast.body.isEmpty) else { return }
        timers.removeValue(forKey: toast.id)?.cancel() // the same toast shown again starts its time over
        toasts = Self.stacked(toasts, adding: toast)
        timers[toast.id] = Task { [weak self, stay = lifetime * max(toast.lines, 1)] in
            try? await Task.sleep(for: stay)
            // A cancelled sleep returns at once, so ask before removing anything.
            if !Task.isCancelled { self?.dismiss(id: toast.id) }
        }
    }

    func dismiss(id: UUID) { toasts.removeAll { $0.id == id } }

    /// The user went to this tab, or it closed: its toast has nothing left to say.
    func dismiss(tabID: UUID) { toasts.removeAll { $0.tabID == tabID } }

    // ponytail: toasts appear and go without a fade. The host is hidden while there are none, so
    // nothing lies over the terminals then, and a hidden view cannot play a leaving animation.
    // Add a delayed hide if the pop feels abrupt.
    /// Also called when the app's colours change: the new value carries them.
    func sync() {
        var view = ToastView()
        view.toasts = toasts
        // Through a weak self: the host keeps these closures, and this object keeps the host.
        view.onActivate = { [weak self] tabID in
            self?.dismiss(tabID: tabID)
            self?.onActivate(tabID)
        }
        view.onDismiss = { [weak self] id in self?.dismiss(id: id) }
        host.rootView = view
        host.isHidden = toasts.isEmpty
    }
}

/// The key of the tab id in a system notification's userInfo.
private let tabKey = "tab"

/// Posts macOS notifications for terminals while nobody can see the window. Everything here
/// fails quietly: if the system refuses, the mark on the tab and the toast are still there.
@MainActor
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// Test and measurement runs keep this off, so they never ask for permission or post anything.
    var isEnabled = true
    /// A notification was clicked: bring the app forward and go to this tab.
    var onActivate: (UUID) -> Void = { _ in }

    /// Posts a notification for a tab. The first call asks the user for permission; nothing
    /// touches the notification system before that.
    func post(title: String, body: String, tabID: UUID) {
        // Without a bundle identifier (not started as an app) the notification centre raises an exception.
        guard isEnabled, Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
        Task { await Self.deliver(title: title, body: body, tabID: tabID) }
    }

    /// Off the main thread, and with nothing but plain values coming in.
    private nonisolated static func deliver(title: String, body: String, tabID: UUID) async {
        let center = UNUserNotificationCenter.current()
        // Asks once; later calls only report the answer. "No", or a build the system does not
        // allow to notify, ends here.
        // ponytail: until the user answers that first question, every post waits here, and they
        // all go out together on "Allow" (the newest per tab wins). Keep one waiting post if a
        // long unanswered question ever makes that burst a problem.
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [tabKey: tabID.uuidString]
        // The tab id is also the request's identifier: a tab's new notification replaces its old one.
        // ponytail: a delivered notification stays in Notification Centre after its tab is looked
        // at or closed (a click on one for a closed tab only brings the app forward). Remove it
        // by this identifier when the mark clears if the leftovers get in the way.
        try? await center.add(UNNotificationRequest(identifier: tabID.uuidString, content: content, trigger: nil))
    }

    /// Whether nobody can see the window of the tab with this id right now. Set by the app; asked
    /// again at the moment a notification is about to be shown.
    var isUnseen: (UUID?) -> Bool = { _ in true }

    /// macOS keeps a notification quiet when its app is the one in front, unless the app says
    /// otherwise here. Ours are posted when nobody can see the window, but they can arrive later
    /// (all waiting ones go out when the user first answers the permission question), so the
    /// question is asked again now: seen meanwhile means quiet.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        nonisolated(unsafe) let done = completionHandler
        let tab = notification.request.content.userInfo[tabKey] as? String
        Task { @MainActor in done(self.isUnseen(tab.flatMap(UUID.init(uuidString:))) ? [.banner, .list, .sound] : []) }
    }

    /// The user clicked a notification. The system calls this on a thread of its choice, so only
    /// the tab id (a string) crosses over to the main thread.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let tab = response.notification.request.content.userInfo[tabKey] as? String
        completionHandler()
        Task { @MainActor in
            if let id = tab.flatMap(UUID.init(uuidString:)) { self.onActivate(id) }
        }
    }
}
