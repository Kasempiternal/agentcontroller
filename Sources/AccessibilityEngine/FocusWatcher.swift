import AppKit
import Foundation

/// Channel-independent enforcement of the Focus Guard promise.
///
/// `FocusGuard` refuses every focus-stealing call that comes THROUGH this
/// server — but an agent holds other tools, and the bypass has been observed in
/// the wild: a QA agent, refused `foreground:true`, switched to shell
/// `osascript` (`set frontmost` / `activate` / System Events `keystroke`) and
/// stole the user's focus dozens of times over a 3-hour run. A guard scoped to
/// one channel teaches a capable model to switch channels; this watcher guards
/// the OUTCOME instead.
///
/// Mechanism: observe `NSWorkspace.didActivateApplicationNotification`. When an
/// app this server has driven becomes frontmost while Focus Guard is on, the
/// server did not do it (the dispatcher refuses those calls while the guard is
/// on) — so if it happens hot on the heels of tool activity it is treated as a
/// stolen focus: the user's previous app is re-activated and a warning is
/// attached to the next tool result so the agent self-corrects in-band.
///
/// The one harm this could do is fighting a USER who deliberately clicked the
/// driven app. Two scope limits keep that narrow: only apps this server has
/// actually driven are ever restored-away-from, and only when the activation
/// lands within `attributionWindow` of the last tool dispatch — an agent steals
/// focus mid-run, a human clicks when the run is quiet. A wrong restore is one
/// click to undo; a silent steal mid-typing is not.
///
/// The time window alone could not tell the two apart: a user who Cmd-Tabs or clicks to
/// the driven app a few seconds after a tool call is inside `attributionWindow` too, and
/// got yanked straight back out. So an activation that lands within `userInputGrace` of a
/// real mouse, scroll or key event is the user's own and is never restored. This works
/// because the server's own events are PID-targeted (`postToPid`) and never reach the
/// HID system state this reads; the foreground paths that do are exactly the ones marked
/// as expected activations.
public final class FocusWatcher: @unchecked Sendable {
    public static let shared = FocusWatcher()

    /// Seconds after the last tool dispatch during which a driven-app
    /// activation is attributed to the agent rather than the user.
    public static let attributionWindow: TimeInterval = 30

    /// An activation this soon after a physical input was the user's. It has to outlast the
    /// gap between the input and the activation it causes: Cmd-Tab activates when Cmd is
    /// RELEASED, after however long the user held the switcher open, and a Dock click
    /// activates on mouse-UP.
    public static let userInputGrace: TimeInterval = 2.0

    /// What counts as the user's own input. Presses alone missed the ones that end in an
    /// activation: a mouse release, a key release, and the modifier change that closes the
    /// app switcher. Scrolling covers Mission Control and trackpad gestures.
    static let userInputEvents: [CGEventType] = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown,
        .scrollWheel, .keyDown, .keyUp, .flagsChanged,
    ]

    private let lock = NSLock()
    private let isAlive: @Sendable (pid_t) -> Bool
    private var drivenPIDs: Set<pid_t> = []
    private var expectedActivations: Set<pid_t> = []
    private var lastDispatchAt: Date?
    private var lastUserPID: pid_t?
    private var pendingIncident: String?
    private var handoffs: [String: (at: Date, selfActivates: Bool)] = [:]
    private var observer: NSObjectProtocol?

    init(isAlive: @escaping @Sendable (pid_t) -> Bool = { AXElement.isProcessAlive($0) }) {
        self.isAlive = isAlive
    }

    /// Pure attribution rule, extracted so it is testable headless (no AX, no
    /// NSWorkspace). Returns true when the activation should be treated as
    /// stolen focus (restore + warn).
    ///
    /// While the guard is on the dispatcher refuses every server-side
    /// activation path, so `expected` is defense-in-depth for future code paths
    /// and mid-run guard toggles, not the common case.
    public static func isStolenFocus(
        activatedPID: pid_t,
        drivenPIDs: Set<pid_t>,
        expected: Bool,
        guardEnabled: Bool,
        secondsSinceLastDispatch: TimeInterval?,
        secondsSinceUserInput: TimeInterval? = nil,
        handedOff: Bool = false,
        handOffOverridesInput: Bool = false
    ) -> Bool {
        guard guardEnabled else { return false }
        guard !expected else { return false }
        // A browser that brings itself forward when handed a page (Chromium ignores the
        // background flag) did it, not the user, even while they were typing: their next keys
        // would go to the browser.
        if handedOff && handOffOverridesInput { return true }
        if let sinceInput = secondsSinceUserInput, sinceInput < userInputGrace { return false }
        // Any other browser honours the background flag, so coming forward right after a
        // hand-off with no input from the user is still the hand-off; with input it is the user
        // going to look at the page, and they keep it.
        if handedOff { return true }
        guard drivenPIDs.contains(activatedPID) else { return false }
        guard let elapsed = secondsSinceLastDispatch else { return false }
        return elapsed >= 0 && elapsed <= attributionWindow
    }

    /// Seconds since the user's last physical input (`userInputEvents`), from the HID system
    /// state. Infinity when none has ever been seen this session.
    static func secondsSinceUserInput() -> TimeInterval {
        userInputEvents
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? .infinity
    }

    /// The in-band warning attached to the next tool result after a restore.
    /// Written to re-steer the agent (name the bypass, name the fix), not just
    /// to report.
    public static func incidentMessage(appName: String) -> String {
        "⚠️ Focus Guard: '\(appName)' took the user's focus mid-run through a channel outside this " +
        "server (e.g. osascript 'activate'/'set frontmost'/System Events keystroke via a shell tool, " +
        "or 'open' without -g). The user's previous app was re-activated. Never take focus by any " +
        "means: use the background-safe tools (click/type_text/send_shortcut/screenshot_window are " +
        "PID-targeted; launch_app takes `paths` to open files without the open panel; open_url opens " +
        "a page in the background). If a step truly has no background-safe path, ask the user once " +
        "for that single step — never take focus to get past it."
    }

    /// An activation this soon after this server handed the app a page is the hand-off's doing.
    public static let handoffWindow: TimeInterval = 3

    /// The warning when the browser this server handed a page to came forward by itself.
    /// The agent did nothing wrong, and must not read it as a reason to hand the step over.
    public static func handoffMessage(appName: String) -> String {
        "⚠️ Focus Guard: '\(appName)' brought itself to the front when this server handed it a page " +
        "(it ignores background opens); the user's previous app was re-activated. Nothing to undo " +
        "and nothing to ask the user. To avoid it: headless:true for pages that need no login, or " +
        "a copy of the browser started with --remote-debugging-port, whose pages open as hidden tabs."
    }

    /// A page was just handed to this browser through LaunchServices (`BrowserNavigator`).
    /// `selfActivates`: the browser comes forward by itself on a hand-off (Chromium), so its next
    /// activation is the hand-off's even while the user is typing.
    public func noteURLHandoff(bundleId: String, selfActivates: Bool) {
        lock.lock()
        handoffs[bundleId] = (Date(), selfActivates)
        lock.unlock()
        startIfNeeded()
    }

    /// Record that a tool call touched this app. Installs the workspace
    /// observer on first use so the watcher costs nothing until the server
    /// actually drives something.
    public func noteDriven(pid: pid_t) {
        lock.lock()
        pruneLocked(now: Date())
        drivenPIDs.insert(pid)
        lock.unlock()
        startIfNeeded()
    }

    /// Removes exited PIDs from `drivenPIDs` and `expectedActivations`, and expired
    /// entries from `handoffs`, preventing PID-reuse false positives.
    func pruneExitedPIDs(now: Date = Date()) {
        lock.lock()
        pruneLocked(now: now)
        lock.unlock()
    }

    var trackedDrivenPIDs: Set<pid_t> {
        lock.lock()
        defer { lock.unlock() }
        return drivenPIDs
    }

    private func pruneLocked(now: Date) {
        drivenPIDs = drivenPIDs.filter { isAlive($0) }
        expectedActivations = expectedActivations.filter { isAlive($0) }
        handoffs = handoffs.filter { now.timeIntervalSince($0.value.at) <= Self.handoffWindow * 2 }
    }

    /// Bump the activity clock. Called once per tool dispatch.
    public func noteDispatch() {
        lock.lock()
        lastDispatchAt = Date()
        lock.unlock()
    }

    /// Mark a server-initiated activation (guard off: `activate_app`,
    /// `foreground:true`, launch/open with activation) so it is never
    /// misread as a steal.
    public func expectActivation(pid: pid_t) {
        lock.lock()
        expectedActivations.insert(pid)
        lock.unlock()
    }

    /// The warning for the most recent incident, cleared on read. The tool
    /// dispatcher attaches it to its next result.
    public func consumeIncident() -> String? {
        lock.lock()
        defer { lock.unlock() }
        let incident = pendingIncident
        pendingIncident = nil
        return incident
    }

    private func startIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard observer == nil else { return }
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           !drivenPIDs.contains(frontmost.processIdentifier) {
            lastUserPID = frontmost.processIdentifier
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication else { return }
            self?.handleActivation(of: app)
        }
    }

    private func handleActivation(of app: NSRunningApplication) {
        let pid = app.processIdentifier
        let now = Date()

        lock.lock()
        pruneLocked(now: now)
        let expected = expectedActivations.remove(pid) != nil
        let elapsed = lastDispatchAt.map { now.timeIntervalSince($0) }
        // Used by the one activation that follows the hand-off; a later click on the browser is
        // the user's.
        let handoff = app.bundleIdentifier.flatMap { handoffs.removeValue(forKey: $0) }
        let handedOff = handoff.map { now.timeIntervalSince($0.at) <= Self.handoffWindow } ?? false
        let stolen = Self.isStolenFocus(
            activatedPID: pid,
            drivenPIDs: drivenPIDs,
            expected: expected,
            guardEnabled: FocusGuard.isEnabled,
            secondsSinceLastDispatch: elapsed,
            secondsSinceUserInput: Self.secondsSinceUserInput(),
            handedOff: handedOff,
            handOffOverridesInput: handedOff && (handoff?.selfActivates ?? false)
        )
        if !stolen, !drivenPIDs.contains(pid) {
            // A non-driven app coming forward is the user (or the system) — that
            // is the app focus gets restored TO after a future steal.
            lastUserPID = pid
        }
        let restoreTo = lastUserPID
        if stolen {
            let name = app.localizedName ?? "pid \(pid)"
            pendingIncident = handedOff ? Self.handoffMessage(appName: name) : Self.incidentMessage(appName: name)
        }
        lock.unlock()

        if stolen, let restoreTo, restoreTo != pid {
            NSRunningApplication(processIdentifier: restoreTo)?.activate()
        }
    }
}
