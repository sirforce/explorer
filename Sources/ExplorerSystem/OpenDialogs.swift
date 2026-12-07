import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

// Handing a file to another app's Open dialog.
//
// The dialog an app puts up to ask for a file is macOS's own, drawn by the system in a process of its own;
// nothing lets another app take its place (Apple's documentation of NSOpenPanel; no setting on macOS 27.0).
// What can be done is what a person does by hand in that dialog: type a slash, which opens its Go to Folder
// field, type the file's path, press Return, and press the dialog's button. Explorer does exactly that for
// the file selected in it, through Accessibility, when asked to.
//
// What is known first-hand (an experiment, 2026-11-25): the
// dialog is a window, or a sheet, with the Accessibility identifier "open-panel"; its buttons are
// "OKButton" and "CancelButton"; while its app is not the active one, keys sent to it reach nothing (three
// ways were tried), so the app is brought to the front first. Each step below checks through Accessibility
// that the dialog is where the step expects it before a key is sent, and stops when it is not: a key never
// goes to a window that is not the dialog.

/// An Open dialog that another app has up and is waiting in.
public struct WaitingOpenDialog: Sendable, Equatable {
    public var processIdentifier: pid_t
    /// The app's name as the Dock shows it.
    public var applicationName: String
    /// The title of the dialog's button ("Open", "Upload", "Choose"; "Save", "Export").
    public var buttonTitle: String
    /// True for a Save dialog (Save As, an export). It is sent to a folder and its button is left alone:
    /// the name and the pressing are the user's.
    public var isSaveDialog: Bool

    public init(processIdentifier: pid_t, applicationName: String, buttonTitle: String, isSaveDialog: Bool = false) {
        self.processIdentifier = processIdentifier
        self.applicationName = applicationName
        self.buttonTitle = buttonTitle
        self.isSaveDialog = isSaveDialog
    }
}

/// Why a file was not handed over.
public enum OpenDialogHandOffError: Error, Equatable, Sendable {
    /// Explorer has not been allowed to work other apps (Privacy & Security > Accessibility).
    case notAllowed
    /// No app has an Open dialog up (any more).
    case noDialog
    /// The app with the dialog did not come to the front.
    case appNotReached
    /// The dialog's Go to Folder field did not come up. Nothing was chosen.
    case goToFolderDidNotOpen
    /// The path did not arrive in the field, or the dialog did not go to it.
    case pathNotTaken
    /// The dialog went to the item but its button stayed off, or the dialog stayed up after it was pressed:
    /// it does not take this item.
    case notAccepted
}

/// Finds Open dialogs waiting in other apps and hands a file to one. The real one is `SystemOpenDialogs`;
/// tests of the app use a stand-in, so no test can reach another app.
public protocol OpenDialogHandingOff: Sendable {
    /// Whether Explorer may work other apps' dialogs.
    func isAllowed() -> Bool
    /// Has macOS ask for that permission (its own request, with a button that opens System Settings).
    func askToBeAllowed()
    /// The Open dialog that is waiting: in the app that was in front before Explorer when it has one, else
    /// in any other app. Nil when there is none, or Explorer is not allowed to look.
    func waitingDialog() async -> WaitingOpenDialog?
    /// Brings the dialog's app to the front, sends the dialog to `url` and, for an Open dialog, presses its
    /// button. Nil when the dialog took the item (an Open dialog) or went to the folder (a Save dialog).
    func give(_ url: URL, to dialog: WaitingOpenDialog) async -> OpenDialogHandOffError?
}

/// One element of an app's interface as Accessibility describes it. A protocol so that the rules for
/// finding the dialog can be tested on trees written out by hand.
protocol InterfaceElement {
    var role: String { get }
    var subrole: String { get }
    var identifier: String { get }
    var parts: [Self] { get }
}

/// What an Open dialog looks like through Accessibility (see the top of this file).
enum OpenDialogShape {
    static let dialogIdentifier = "open-panel"
    /// A Save dialog: a window or a sheet "save-panel" with the same two buttons.
    static let saveDialogIdentifier = "save-panel"
    static let confirmIdentifier = "OKButton"

    static func isSaveDialog<Element: InterfaceElement>(_ element: Element) -> Bool {
        element.identifier == saveDialogIdentifier
    }
    /// What holds the listed files and folders: hundreds of rows, never looked into.
    static let listRoles: Set<String> = ["AXBrowser", "AXOutline", "AXList", "AXTable", "AXScrollArea", "AXRow", "AXCell"]
    /// No more elements than this are looked at in one dialog.
    static let searchLimit = 600

    /// The Open or Save dialog among an app's windows (a window itself, or a sheet on one, however deep)
    /// and its button. A dialog without the button is not one.
    static func dialog<Element: InterfaceElement>(among windows: [Element]) -> (dialog: Element, confirm: Element)? {
        for window in windows {
            var budget = searchLimit
            if let found = dialog(in: window, budget: &budget) { return found }
        }
        return nil
    }

    /// The same, for an app that does not show its dialog under its windows. Firefox draws its windows
    /// itself: a window of its lists its page and its three buttons as its parts and no sheet, and has no
    /// sheets to name either, so an Open dialog on it was not found and Explorer said "No app is waiting for
    /// a file" with the dialog in plain view. The app names the dialog all the same: it is its focused
    /// window, and it is above the element that has the keyboard. `others` is what the app says of those (see
    /// `SystemOpenDialogs.dialog(in:)`); the windows are looked through first.
    static func dialog<Element: InterfaceElement>(among windows: [Element], orAmong others: () -> [Element]) -> (dialog: Element, confirm: Element)? {
        dialog(among: windows) ?? dialog(among: others())
    }

    private static func dialog<Element: InterfaceElement>(in element: Element, budget: inout Int) -> (dialog: Element, confirm: Element)? {
        guard budget > 0 else { return nil }
        budget -= 1
        if [dialogIdentifier, saveDialogIdentifier].contains(element.identifier), ["AXWindow", "AXSheet"].contains(element.role) {
            var inner = searchLimit
            if let confirm = first(in: element, budget: &inner, where: { $0.identifier == confirmIdentifier && $0.role == "AXButton" }) {
                return (element, confirm)
            }
            return nil
        }
        // A sheet is a part of its window; a sheet's sheet a part of the sheet.
        for part in element.parts where part.role == "AXSheet" || part.role == "AXWindow" {
            if let found = dialog(in: part, budget: &budget) { return found }
        }
        return nil
    }

    /// The first element under `root` that `matches`, lists of files left out.
    static func first<Element: InterfaceElement>(in root: Element, budget: inout Int, where matches: (Element) -> Bool) -> Element? {
        guard budget > 0 else { return nil }
        budget -= 1
        if matches(root) { return root }
        for part in root.parts where !listRoles.contains(part.role) {
            if let found = first(in: part, budget: &budget, where: matches) { return found }
        }
        return nil
    }

    /// Whether an element is a field text is typed into, as the Go to Folder field is; the dialog's search
    /// field is not.
    static func isTextEntry<Element: InterfaceElement>(_ element: Element) -> Bool {
        ["AXTextField", "AXComboBox", "AXTextArea"].contains(element.role) && element.subrole != "AXSearchField"
    }

    /// A text cut into pieces of at most `limit` UTF-16 units, none ending between the two halves of one
    /// character: what one typed key event can carry.
    static func pieces(of text: String, limit: Int = 16) -> [[UInt16]] {
        var units = Array(text.utf16)
        var result: [[UInt16]] = []
        while !units.isEmpty {
            var count = min(limit, units.count)
            if count < units.count, UTF16.isLeadSurrogate(units[count - 1]) { count -= 1 }
            if count == 0 { count = min(2, units.count) }
            result.append(Array(units.prefix(count)))
            units.removeFirst(count)
        }
        return result
    }
}

/// An element of another app's interface. Only ever used on `SystemOpenDialogs`' own queue.
struct AXElement: InterfaceElement {
    let raw: AXUIElement

    private func string(_ name: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, name as CFString, &value) == .success else { return "" }
        return (value as? String) ?? ""
    }

    var role: String { string(kAXRoleAttribute) }
    var subrole: String { string(kAXSubroleAttribute) }
    var identifier: String { string(kAXIdentifierAttribute) }
    var title: String { string(kAXTitleAttribute) }

    /// The element's value when it is text, else nil.
    var text: String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, kAXValueAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    var isEnabled: Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, kAXEnabledAttribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    var parts: [AXElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, kAXChildrenAttribute as CFString, &value) == .success,
              let elements = value as? [AXUIElement] else { return [] }
        return elements.map(AXElement.init(raw:))
    }

    func element(_ name: String) -> AXElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, name as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return AXElement(raw: value as! AXUIElement)
    }

    func isSame(as other: AXElement?) -> Bool {
        guard let other else { return false }
        return CFEqual(raw, other.raw)
    }

    @discardableResult
    func press() -> Bool {
        AXUIElementPerformAction(raw, kAXPressAction as CFString) == .success
    }
}

/// Which key types a letter on the keyboard layout in use. Go to Folder is Shift-Command-G, and which key "G"
/// is depends on the layout; a key is sent by its position.
enum KeyboardLayout {
    /// The key that types `letter` (lower case): with Command held when the layout has letters of its own
    /// for that (layouts that switch to QWERTY under Command), else with nothing held. Nil when no key does.
    /// The input-source calls are for the main thread only.
    @MainActor
    static func keyCode(for letter: String) -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> CGKeyCode? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            // 1: the Command key held (its bit in the modifier state the translation takes); 0: nothing held.
            for modifiers: UInt32 in [1, 0] {
                for code in UInt16(0)..<128 {
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var characters = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                                                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length, &characters)
                    if status == noErr, length > 0, String(utf16CodeUnits: characters, count: length).lowercased() == letter {
                        return CGKeyCode(code)
                    }
                }
            }
            return nil
        }
    }
}

/// The real hand-off. It does nothing unless the process is the installed app, so no test and no other
/// tool built from this code can ever look into another app or send it a key.
public final class SystemOpenDialogs: OpenDialogHandingOff {
    /// True in the app itself (the installed bundle), false in a test process or a command-line tool.
    static var isTheApp: Bool { Bundle.main.bundleIdentifier == "com.ferree.explorer" }

    private let queue = DispatchQueue(label: "com.ferree.explorer.open-dialogs")
    private let log = Logger(subsystem: "com.ferree.explorer", category: "open-dialogs")
    /// The app that was in front before Explorer last came to the front: where a dialog is looked for first.
    private let lastOtherApp = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
    /// Set once, in `init`, and only handed back to the notification centre in `deinit`.
    nonisolated(unsafe) private let observer: (any NSObjectProtocol)?

    public init() {
        guard Self.isTheApp else {
            observer = nil
            return
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let lastOtherApp = self.lastOtherApp
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification,
                                                                     object: nil, queue: nil) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != own else { return }
            let pid = app.processIdentifier
            lastOtherApp.withLock { $0 = pid }
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    public func isAllowed() -> Bool {
        Self.isTheApp && AXIsProcessTrusted()
    }

    public func askToBeAllowed() {
        guard Self.isTheApp else { return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    public func waitingDialog() async -> WaitingOpenDialog? {
        guard isAllowed() else { return nil }
        let preferred = lastOtherApp.withLock { $0 }
        let candidates = await MainActor.run { () -> [(pid: pid_t, name: String)] in
            // The app that was in front before Explorer, whatever kind it is; then the apps in the Dock;
            // then the ones without a Dock icon (a menu-bar app can ask for a file too). Background
            // processes that may not show windows are left out.
            let own = ProcessInfo.processInfo.processIdentifier
            let apps = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy != .prohibited && $0.processIdentifier != own && !$0.isTerminated
            }
            let first = apps.filter { $0.processIdentifier == preferred }
            let rest = apps.filter { $0.processIdentifier != preferred }
            let ordered = first + rest.filter { $0.activationPolicy == .regular } + rest.filter { $0.activationPolicy != .regular }
            return ordered.map { ($0.processIdentifier, $0.localizedName ?? "The other app") }
        }
        return await withCheckedContinuation { continuation in
            queue.async {
                for candidate in candidates {
                    let app = AXUIElementCreateApplication(candidate.pid)
                    // An app that does not answer holds the search up for this long and no longer.
                    AXUIElementSetMessagingTimeout(app, 0.4)
                    if let found = Self.dialog(in: app) {
                        continuation.resume(returning: WaitingOpenDialog(processIdentifier: candidate.pid, applicationName: candidate.name,
                                                                         buttonTitle: found.confirm.title,
                                                                         isSaveDialog: OpenDialogShape.isSaveDialog(found.dialog)))
                        return
                    }
                }
                continuation.resume(returning: nil)
            }
        }
    }

    public func give(_ url: URL, to dialog: WaitingOpenDialog) async -> OpenDialogHandOffError? {
        guard isAllowed() else { return .notAllowed }
        let pid = dialog.processIdentifier
        let (asked, gKey) = await MainActor.run { () -> (Bool, CGKeyCode) in
            let gKey = KeyboardLayout.keyCode(for: "g") ?? Self.gKeyOnQWERTY
            guard let target = NSRunningApplication(processIdentifier: pid), !target.isTerminated else { return (false, gKey) }
            // Explorer is the active app (the command was given in it): it hands its place to the other.
            NSApplication.shared.yieldActivation(to: target)
            return (target.activate(from: .current, options: []), gKey)
        }
        guard asked else {
            log.error("the dialog's app could not be asked to come forward")
            return .appNotReached
        }
        let path = url.path
        let log = self.log
        let presses = !dialog.isSaveDialog
        return await withCheckedContinuation { continuation in
            queue.async {
                let outcome = Self.drive(pid: pid, path: path, gKey: gKey, pressesButton: presses, log: log)
                if let outcome {
                    log.error("hand-off stopped: \(String(describing: outcome), privacy: .public)")
                } else {
                    log.info("hand-off done")
                }
                continuation.resume(returning: outcome)
            }
        }
    }

    // MARK: The steps (on the queue)

    private static func dialog(in app: AXUIElement) -> (dialog: AXElement, confirm: AXElement)? {
        var value: CFTypeRef?
        var windows: [AXElement] = []
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success, let elements = value as? [AXUIElement] {
            windows = elements.map(AXElement.init(raw:))
        }
        return OpenDialogShape.dialog(among: windows) { otherWindows(of: app) }
    }

    /// What an app names as its window in use besides its list of windows: its focused window, its main
    /// window, and every window or sheet above the element that has the keyboard. For apps whose windows
    /// do not list their sheets (Firefox; seen through Accessibility with its Open dialog up, 2026-11-25:
    /// the focused window was the sheet "open-panel", and no window had it as a part).
    private static func otherWindows(of app: AXUIElement) -> [AXElement] {
        let element = AXElement(raw: app)
        var found: [AXElement] = []
        if let focused = element.element(kAXFocusedWindowAttribute) { found.append(focused) }
        if let main = element.element(kAXMainWindowAttribute) { found.append(main) }
        var current = element.element(kAXFocusedUIElementAttribute)
        var steps = 0
        while let above = current, steps < 40 {
            if ["AXSheet", "AXWindow"].contains(above.role) { found.append(above) }
            current = above.element(kAXParentAttribute)
            steps += 1
        }
        return found
    }

    private static func focused(in app: AXUIElement) -> AXElement? {
        AXElement(raw: app).element(kAXFocusedUIElementAttribute)
    }

    /// Whether the app is the one in front, by its own word through Accessibility. (Asking the system as a
    /// whole which app has the keyboard failed outright in an experiment, "cannot complete"; the app's own
    /// "frontmost" answered.)
    private static func isInFront(_ app: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    private static func wait(_ seconds: Double, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            usleep(40_000)
        }
    }

    /// One key, pressed and let go, sent as typing is: to whichever app is in front. The event says by
    /// itself which modifier keys are down (`flags`), whatever the real keyboard's are.
    private static func key(_ code: CGKeyCode, flags: CGEventFlags = [], text: [UInt16]? = nil) {
        let source = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            if let text { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            event.post(tap: .cgSessionEventTap)
            usleep(8_000)
        }
    }

    private static func type(_ text: String) {
        for piece in OpenDialogShape.pieces(of: text) { key(0, text: piece) }
    }

    private static let returnKey: CGKeyCode = 36
    private static let escapeKey: CGKeyCode = 53
    static let gKeyOnQWERTY: CGKeyCode = 5

    /// The steps, as tried on a real Open dialog on macOS 27.0 (an experiment, 2026-11-25): Shift-Command-G
    /// put the keyboard in the Go to Folder field at once, the typed path arrived, Return closed the field
    /// with the item selected, and pressing the button closed the dialog with the item as its answer.
    ///
    /// A Save dialog takes the same first four steps and is then left as it is (`pressesButton` false): it
    /// shows the folder, and the name and its button are the user's.
    private static func drive(pid: pid_t, path: String, gKey: CGKeyCode, pressesButton: Bool, log: Logger) -> OpenDialogHandOffError? {
        // 1. The dialog's app is in front.
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.5)
        guard wait(2.5, until: { isInFront(app) }) else {
            log.error("the dialog's app did not come to the front")
            return .appNotReached
        }
        // The command was given with keys (Command-Return): typing starts once they have been let go.
        let held: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
        _ = wait(1.5, until: { CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty })

        guard let found = dialog(in: app) else {
            log.error("no Open dialog in the app any more")
            return .noDialog
        }
        AXUIElementPerformAction(found.dialog.raw, kAXRaiseAction as CFString)

        // 2. Go to Folder: the dialog's own key for it, Shift-Command-G; failing that a typed slash, which
        //    starts it too (and is the first character of the path). The field is the text field the
        //    keyboard is in afterwards.
        let before = focused(in: app)
        func field() -> AXElement? {
            guard isInFront(app), let now = focused(in: app), OpenDialogShape.isTextEntry(now), !now.isSame(as: before) else { return nil }
            return now
        }
        var entry: AXElement?
        key(gKey, flags: [.maskCommand, .maskShift])
        _ = wait(1.5, until: { entry = field(); return entry != nil })
        var opener = "Shift-Command-G"
        if entry == nil, path.hasPrefix("/") {
            guard isInFront(app), dialog(in: app) != nil else { return .noDialog }
            type("/")
            opener = "slash"
            _ = wait(1.5, until: { entry = field(); return entry != nil })
        }
        guard let entry else {
            log.error("the Go to Folder field did not come up")
            return .goToFolderDidNotOpen
        }
        log.info("Go to Folder is up (\(opener, privacy: .public))")

        // 3. The path, typed; checked in the field when the field can be read.
        let already = entry.text ?? ""
        if already == "/", path.hasPrefix("/") {
            type(String(path.dropFirst()))
        } else if already.isEmpty {
            type(path)
        } else {
            // Something else is in the field: it is replaced as a whole.
            AXUIElementSetAttributeValue(entry.raw, kAXValueAttribute as CFString, path as CFString)
        }
        usleep(150_000)
        if let text = entry.text, text != path {
            AXUIElementSetAttributeValue(entry.raw, kAXValueAttribute as CFString, path as CFString)
            usleep(150_000)
            guard entry.text == path else {
                log.error("the path did not arrive in the field")
                if isInFront(app), focused(in: app)?.isSame(as: entry) == true { key(escapeKey) }
                return .pathNotTaken
            }
        }

        // 4. Return in the field: the dialog goes to the item and the field goes away.
        guard isInFront(app), focused(in: app)?.isSame(as: entry) == true else {
            log.error("the keyboard left the field before Return")
            return .pathNotTaken
        }
        key(returnKey)
        guard wait(6, until: { focused(in: app)?.isSame(as: entry) != true }) else {
            log.error("the field stayed up after Return")
            if isInFront(app) { key(escapeKey) }
            return .pathNotTaken
        }

        guard pressesButton else { return dialog(in: app) == nil ? .noDialog : nil }

        // 5. The dialog's button, once it is on. What counts is that the dialog goes: the press itself
        //    reported a failure in the experiment while the dialog had taken it and closed. If the dialog
        //    is still up after a press that reported failure, Return (the button's key) is tried once.
        var confirm: AXElement?
        guard wait(3, until: { confirm = dialog(in: app)?.confirm; return confirm?.isEnabled == true }), let confirm else {
            log.error("the dialog's button stayed off")
            return dialog(in: app) == nil ? .noDialog : .notAccepted
        }
        let pressed = confirm.press()
        if wait(pressed ? 3 : 1, until: { dialog(in: app) == nil }) { return nil }
        if !pressed, isInFront(app), dialog(in: app)?.confirm.isEnabled == true {
            log.info("the press was not taken; Return instead")
            key(returnKey)
            if wait(3, until: { dialog(in: app) == nil }) { return nil }
        }
        log.error("the dialog stayed up after its button was pressed")
        return .notAccepted
    }
}
