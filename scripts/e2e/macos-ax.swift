import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum DriverError: Error, CustomStringConvertible {
    case failure(String)
    var description: String { switch self { case .failure(let message): return message } }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func stringAttribute(_ element: AXUIElement, _ name: String) -> String { attribute(element, name) as? String ?? "" }
func children(_ element: AXUIElement) -> [AXUIElement] { attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func walk(_ element: AXUIElement) -> [AXUIElement] { [element] + children(element).flatMap(walk) }
func waitFor<T>(_ description: String, timeout: TimeInterval = 60, probe: () -> T?) throws -> T {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline { if let value = probe() { return value }; Thread.sleep(forTimeInterval: 0.05) }
    throw DriverError.failure("timed out waiting for \(description)")
}
func findByIdentifier(_ root: AXUIElement, _ identifier: String) -> AXUIElement? {
    walk(root).first { stringAttribute($0, kAXIdentifierAttribute) == identifier }
}
func contains(_ root: AXUIElement, fragment: String) -> Bool {
    walk(root).contains { element in
        [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]
            .contains { stringAttribute(element, $0).contains(fragment) }
    }
}
func replaceText(_ element: AXUIElement, with value: String, pid: pid_t) throws {
    guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        throw DriverError.failure("could not focus FulcrumQuery")
    }
    // Use the Accessibility text-editing attributes rather than assigning
    // AXValue directly. SwiftUI's TextField exposes a writable value, but a
    // raw AXValue assignment updates the accessibility cache without sending
    // the editing notification that drives the Binding/onChange path. Replacing
    // the selected text is treated as a real native edit and therefore crosses
    // the same UI -> model -> RVT1 path as typing, without requiring the
    // GitHub runner's unavailable Input Monitoring permission.
    let existing = stringAttribute(element, kAXValueAttribute)
    var range = CFRange(location: 0, length: existing.utf16.count)
    if let rangeValue = AXValueCreate(.cfRange, &range),
       AXUIElementSetAttributeValue(element,
                                    kAXSelectedTextRangeAttribute as CFString,
                                    rangeValue) == .success,
       AXUIElementSetAttributeValue(element,
                                    kAXSelectedTextAttribute as CFString,
                                    value as CFString) == .success {
        _ = try waitFor("FulcrumQuery value \(value)", timeout: 5) {
            stringAttribute(element, kAXValueAttribute) == value ? true : nil
        }
        return
    }
    guard let source = CGEventSource(stateID: .hidSystemState),
          let selectDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
          let selectUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false),
          let textDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
          let textUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
        throw DriverError.failure("could not create keyboard events")
    }
    selectDown.flags = .maskCommand
    selectUp.flags = .maskCommand
    selectDown.postToPid(pid)
    selectUp.postToPid(pid)
    let utf16 = Array(value.utf16)
    textDown.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
    textDown.postToPid(pid)
    textUp.postToPid(pid)
}
func pressReturn(pid: pid_t) throws {
    guard let source = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
        throw DriverError.failure("could not create Return key event")
    }
    down.postToPid(pid)
    up.postToPid(pid)
}
func pressCommandComma(pid: pid_t) throws {
    guard let source = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: source, virtualKey: 43, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: 43, keyDown: false) else {
        throw DriverError.failure("could not create Command-comma key event")
    }
    down.flags = .maskCommand
    up.flags = .maskCommand
    down.postToPid(pid)
    up.postToPid(pid)
}
func snapshot(_ element: AXUIElement, depth: Int = 0) -> [String: Any] {
    var result: [String: Any] = ["role": stringAttribute(element, kAXRoleAttribute), "identifier": stringAttribute(element, kAXIdentifierAttribute), "title": stringAttribute(element, kAXTitleAttribute), "label": stringAttribute(element, kAXDescriptionAttribute), "value": stringAttribute(element, kAXValueAttribute)]
    if depth < 8 { result["children"] = children(element).map { snapshot($0, depth: depth + 1) } }
    return result
}
func writeJSON(_ value: Any, to url: URL) throws { try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]).write(to: url) }

var diagnosticApplication: AXUIElement?
var diagnosticOutput: URL?
do {
    let arguments = CommandLine.arguments
    guard let pidIndex = arguments.firstIndex(of: "--pid"), pidIndex + 1 < arguments.count,
          let pid = Int32(arguments[pidIndex + 1]),
          let outputIndex = arguments.firstIndex(of: "--output"), outputIndex + 1 < arguments.count else {
        throw DriverError.failure("usage: macos-ax --pid PID --output DIRECTORY")
    }
    let output = URL(fileURLWithPath: arguments[outputIndex + 1], isDirectory: true)
    diagnosticOutput = output
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    guard AXIsProcessTrusted() else { throw DriverError.failure("accessibility access is unavailable") }
    NSPasteboard.general.clearContents()
    let application = AXUIElementCreateApplication(pid)
    diagnosticApplication = application
    let window: AXUIElement = try waitFor("Fulcrum window") { (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.first }
    _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    let query: AXUIElement = try waitFor("FulcrumQuery") { findByIdentifier(window, "FulcrumQuery") }
    let acceptanceQuery: AXUIElement = try waitFor("FulcrumAcceptanceQuery") {
        findByIdentifier(window, "FulcrumAcceptanceQuery")
    }
    guard AXUIElementPerformAction(acceptanceQuery, kAXPressAction as CFString) == .success else {
        throw DriverError.failure("could not press FulcrumAcceptanceQuery")
    }
    _ = try waitFor("calculator result 144 from embedded backend") { contains(window, fragment: "144") ? true : nil }

    if arguments.contains("--baseline") {
        guard let running = NSRunningApplication(processIdentifier: pid), running.terminate() else {
            throw DriverError.failure("baseline rejected termination")
        }
        exit(0)
    }

    func favoriteKey(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
        for pressed in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: pressed)
                else { throw DriverError.failure("favorite keyboard event") }
            event.flags = flags
            event.postToPid(pid)
        }
    }
    func favoriteAction(_ label: String, second: Bool = false) throws {
        try favoriteKey(40, flags: .maskCommand)
        _ = try waitFor(label) { contains(window, fragment: label) ? true : nil }
        if second { try favoriteKey(125) }
        try pressReturn(pid: pid)
        _ = try waitFor("close favorites") { !contains(window, fragment: label) ? true : nil }
    }
    func checkHome(_ first: String, _ second: String) throws {
        _ = try waitFor("home order " + first) { () -> Bool? in
            let labels = walk(window).map { node in
                [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute]
                    .map { stringAttribute(node, $0) }.joined(separator: " ")
            }
            guard let a = labels.firstIndex(where: { $0.contains(first) }),
                  let b = labels.firstIndex(where: { $0.contains(second) }) else { return nil }
            return a < b ? true : nil
        }
    }
    let favorites = ["Left Half", "Right Half"]
    for title in favorites {
        try replaceText(query, with: title.lowercased(), pid: pid)
        _ = try waitFor(title) { contains(window, fragment: title) ? true : nil }
        try favoriteAction("Pin to home")
    }
    try replaceText(query, with: "", pid: pid)
    try checkHome("Left Half", "Right Half")
    try favoriteAction("Move later", second: true)
    try checkHome("Right Half", "Left Half")
    // Moving retains selection on Left Half. Removing it falls back to
    // the first remaining favorite. Verify both edits without retyping.
    for title in favorites {
        try favoriteAction("Unpin from home")
        _ = try waitFor("removed " + title + " from home") {
            !contains(window, fragment: title) &&
                (title == "Left Half" ? contains(window, fragment: "Right Half")
                                      : contains(window, fragment: "Settings")) ? true : nil
        }
    }
    // Require a substring row, then change the directory without another edit.
    guard let downloadsIndex = arguments.firstIndex(of: "--downloads"),
          downloadsIndex + 1 < arguments.count else {
        throw DriverError.failure("missing isolated Downloads fixture")
    }
    let downloads = URL(fileURLWithPath: arguments[downloadsIndex + 1], isDirectory: true)
    let sentinel = "fulcrumcatalogprobe 雷达.txt"
    let created = downloads.appendingPathComponent("fulcrumcatalogprobe-new.txt")
    let renamed = downloads.appendingPathComponent("fulcrumcatalogprobe-renamed.txt")
    try replaceText(query, with: "find catalogprobe", pid: pid)
    _ = try waitFor("indexed substring") { contains(window, fragment: sentinel) ? true : nil }
    try Data("fixture".utf8).write(to: created)
    _ = try waitFor("live create", timeout: 15) {
        contains(window, fragment: created.lastPathComponent) ? true : nil
    }
    try FileManager.default.moveItem(at: created, to: renamed)
    _ = try waitFor("live rename", timeout: 15) {
        contains(window, fragment: renamed.lastPathComponent) &&
        !contains(window, fragment: created.lastPathComponent) ? true : nil
    }
    try FileManager.default.removeItem(at: renamed)
    _ = try waitFor("live delete", timeout: 15) {
        contains(window, fragment: sentinel) &&
        !contains(window, fragment: renamed.lastPathComponent) &&
        stringAttribute(query, kAXValueAttribute) == "find catalogprobe" ? true : nil
    }
    try replaceText(query, with: "find fcnavprobe", pid: pid)
    func checkPosition(_ index: Int) throws {
        _ = try waitFor("file position \(index) / 321", timeout: 20) {
            guard stringAttribute(query, kAXValueAttribute) == "find fcnavprobe" else { return nil as Bool? }
            return walk(window).contains { item in
                [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains { attribute in
                    stringAttribute(item, attribute).hasPrefix("\(index) / 321")
                }
            } ? true : nil
        }
    }
    try checkPosition(1)
    for (code, count, expected) in [(121,1,9), (121,7,65), (121,24,257),
                                    (119,1,321), (116,1,313), (115,1,1)] {
        for _ in 0..<count { try favoriteKey(CGKeyCode(code)) }
        try checkPosition(expected)
    }
    for _ in 0..<10 {
        try favoriteKey(119)
        try checkPosition(321)
        try favoriteKey(115)
        try checkPosition(1)
    }
    print("e2e: SwiftUI continuous 321 matches with unchanged query")
    let env = ProcessInfo.processInfo.environment
    if env["FULCRUM_NAV_BUDGET"] == "1" {
        guard let data = env["FULCRUM_NAV_DATA"], let script = env["FULCRUM_NAV_SCRIPT"] else {
            throw DriverError.failure("missing navigation paths")
        }
        func runTrace(_ verb: String) throws {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            task.arguments = ["python3", script, verb, data]
            try task.run()
            task.waitUntilExit()
            if task.terminationStatus != 0 { throw DriverError.failure("navigation " + verb) }
        }
        try runTrace("seed")
        let codes: [String:CGKeyCode] = ["PageDown":121, "PageUp":116, "End":119,
                                        "Home":115, "Down":125, "Up":126]
        var previous = ""
        for step in try String(contentsOfFile: data + "/steps.tsv", encoding: .utf8).split(separator: "\n") {
            let items = step.split(separator: "\t").map(String.init)
            let size = items[0]
            let term = "find fcload\(size)z"
            func check(_ index: String) throws {
                _ = try waitFor("\(term) \(index)") {
                    guard stringAttribute(query, kAXValueAttribute) == term else { return nil as Bool? }
                    return walk(window).contains { item in
                        [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].contains {
                            stringAttribute(item, $0) == "\(index) / \(size)"
                        }
                    } ? true : nil
                }
            }
            if size != previous {
                try replaceText(query, with: term, pid: pid)
                try check("1")
                previous = size
            }
            for _ in 0..<Int(items[2])! { try favoriteKey(codes[items[1]]!) }
            try check(items[3])
        }
        try runTrace("verify")
    }
    try replaceText(query, with: "12*12", pid: pid)
    _ = try waitFor("calculator after favorites") { contains(window, fragment: "144") ? true : nil }

    // Exercise the real AppKit update NSWindow and SwiftUI Close button.
    // An acceptance-only control simulates a completed signed-feed check:
    // no live GitHub request or private signing key is involved. We explicitly
    // close and reopen twice to catch a stale window / idle-spinner loop.
    let completedUpdate: AXUIElement = try waitFor("completed-update fixture") {
        findByIdentifier(window, "FulcrumAcceptanceCompletedUpdate")
    }
    func visibleCompletedUpdatePanel() -> AXUIElement? {
        (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.first {
            contains($0, fragment: "Fulcrum is up to date") ||
            contains($0, fragment: "已是最新版本")
        }
    }
    for attempt in 1...2 {
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard AXUIElementPerformAction(completedUpdate, kAXPressAction as CFString) == .success else {
            throw DriverError.failure("could not show completed update panel (attempt \(attempt))")
        }
        let updatePanel: AXUIElement = try waitFor("completed update window (attempt \(attempt))") {
            visibleCompletedUpdatePanel()
        }
        // First dismiss the in-panel SwiftUI button. On the second pass,
        // dismiss the AppKit titlebar's red Close control (⌘W equivalent).
        let close: AXUIElement?
        if attempt == 1 {
            // Native SwiftUI buttons expose an AXIdentifier reliably,
            // while the localized visible label may be the AXDescription
            // rather than AXTitle on different macOS/Xcode versions.
            close = findByIdentifier(updatePanel, "fulcrum-update-close")
        } else {
            if let value = attribute(updatePanel, kAXCloseButtonAttribute as String),
               CFGetTypeID(value) == AXUIElementGetTypeID() {
                // A generic CFTypeRef needs a checked CoreFoundation cast;
                // Swift 6 rejects 'as? AXUIElement' as always succeeding.
                close = unsafeBitCast(value, to: AXUIElement.self)
            } else {
                close = nil
            }
        }
        guard let close, AXUIElementPerformAction(close, kAXPressAction as CFString) == .success else {
            try? writeJSON(snapshot(updatePanel), to: output.appendingPathComponent("update-close-failure-\(attempt).json"))
            throw DriverError.failure("update window did not expose its expected Close control (attempt \(attempt)); update panel AX snapshot captured")
        }
        _ = try waitFor("update panel disappears after Close (attempt \(attempt))", timeout: 10) {
            visibleCompletedUpdatePanel() == nil ? true : nil
        }
    }

    // Exercise the complete macOS capture path, not just backend store tests:
    // NSPasteboard change -> one-second host watcher -> clipboard-record RPC ->
    // the documented clip launcher query.
    let clipboardFixture = "微信 日本語 한글 7F3A9C"
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(clipboardFixture, forType: .string)
    Thread.sleep(forTimeInterval: 1.2)
    try replaceText(query, with: "clip", pid: pid)
    _ = try waitFor("clipboard history row from macOS pasteboard watcher") {
        contains(window, fragment: clipboardFixture) ? true : nil
    }
    try replaceText(query, with: "", pid: pid)
    guard let source = CGEventSource(stateID: .hidSystemState),
          let pasteDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
          let pasteUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
        throw DriverError.failure("could not create Command-V")
    }
    pasteDown.flags = .maskCommand
    pasteUp.flags = .maskCommand
    pasteDown.postToPid(pid)
    pasteUp.postToPid(pid)
    _ = try waitFor("CJK paste into query") {
        stringAttribute(query, kAXValueAttribute) == clipboardFixture ? true : nil
    }
    try replaceText(query, with: "12*12", pid: pid)
    _ = try waitFor("calculator result after clipboard journey") {
        contains(window, fragment: "144") ? true : nil
    }
    try writeJSON(snapshot(application), to: output.appendingPathComponent("accessibility.json"))
    // Hosted macOS runners can briefly lose keyboard focus between the
    // accessibility query edit and a synthesized Return. Retry the *same
    // native keyboard action* after re-raising and refocusing the window;
    // never replace the action assertion with a backend-only shortcut.
    var copiedFromReturn = false
    for attempt in 1...3 {
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        guard AXUIElementSetAttributeValue(query, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw DriverError.failure("could not refocus FulcrumQuery before Return")
        }
        try pressReturn(pid: pid)
        let copied: Bool? = try? waitFor("calculator action clipboard event", timeout: 12) {
            NSPasteboard.general.string(forType: .string) == "144" ? true : nil
        }
        if copied == true {
            copiedFromReturn = true
            break
        }
        FileHandle.standardError.write(Data("Fulcrum macOS acceptance: Return attempt \(attempt) produced no clipboard event; refocusing\n".utf8))
    }
    guard copiedFromReturn else {
        throw DriverError.failure("timed out waiting for calculator action clipboard event after 3 focused Return attempts")
    }

    // Settings is a separate AppKit window. Exercise the real macOS Settings
    // command after the launcher has hidden, then prove every destination is
    // directly discoverable without opening a toolbar overflow menu.
    try pressCommandComma(pid: pid)
    let settingsWindow: AXUIElement = try waitFor("Fulcrum Settings window") {
        (attribute(application, kAXWindowsAttribute) as? [AXUIElement])?.first {
            stringAttribute($0, kAXTitleAttribute) == "Fulcrum Settings"
        }
    }
    // The sidebar comes from the backend's settings-ui page rows.
    for identifier in ["settings-search", "settings-sidebar-general", "settings-sidebar-files",
                       "settings-sidebar-apps", "settings-sidebar-commands",
                       "settings-sidebar-clipboard", "settings-sidebar-snippets",
                       "settings-sidebar-quicklinks", "settings-sidebar-extensions",
                       "settings-sidebar-workflows", "settings-sidebar-windows",
                       "settings-sidebar-calculator", "settings-sidebar-symbols",
                       "settings-sidebar-system", "settings-sidebar-ai",
                       "settings-sidebar-privacy", "settings-sidebar-sync"] {
        // SettingsView builds the sidebar only after the async settings-ui
        // response. The AppKit window and search box can exist before that
        // response arrives; wait for the real controls, not just the window.
        _ = try waitFor("settings sidebar control \(identifier)", timeout: 20) {
            findByIdentifier(settingsWindow, identifier)
        }
    }
    _ = try waitFor("settings hotkey recorder", timeout: 20) {
        findByIdentifier(settingsWindow, "settings-record-hotkey")
    }
    // Inspect the real native login-item toggle, but do not mutate login
    // items on hosted CI. The OS can require an explicit user grant.
    _ = try waitFor("macOS per-device Start at login switch", timeout: 20) {
        findByIdentifier(settingsWindow, "settings-start-at-login")
    }
    guard !contains(settingsWindow, fragment: "Feed base URL"),
          !contains(settingsWindow, fragment: "update-base-url"),
          !contains(settingsWindow, fragment: "releases/latest/download") else {
        throw DriverError.failure("settings exposes the internal update feed")
    }
    // Real workflow edits through AX controls, followed by readback of
    // the editor value for each persisted position.
    func workflowControl(_ id: String) throws -> AXUIElement {
        try waitFor("workflow control \(id)", timeout: 20) {
            findByIdentifier(settingsWindow, id)
        }
    }
    func pressWorkflowControl(_ id: String) throws {
        let control = try workflowControl(id)
        guard AXUIElementPerformAction(control, kAXPressAction as CFString) == .success else {
            throw DriverError.failure("could not press \(id)")
        }
    }
    func enterWorkflowText(_ id: String, _ value: String) throws {
        try replaceText(workflowControl(id), with: value, pid: pid)
    }
    func assertWorkflowStep(_ index: Int, _ expected: String) throws {
        try pressWorkflowControl("workflow-edit-step-\(index)")
        _ = try waitFor("persisted workflow step \(index): \(expected)", timeout: 20) {
            guard let field = findByIdentifier(settingsWindow, "workflow-step-expression"),
                  stringAttribute(field, kAXValueAttribute) == expected else { return nil as Bool? }
            return true
        }
        try pressWorkflowControl("workflow-cancel-edit")
    }
    try pressWorkflowControl("settings-sidebar-workflows")
    let workflowName = "citest\(pid)"
    try enterWorkflowText("workflow-create-name", workflowName)
    try pressWorkflowControl("workflow-create")
    _ = try workflowControl("workflow-select-\(workflowName)")
    try pressWorkflowControl("workflow-select-\(workflowName)")
    try enterWorkflowText("workflow-step-expression", "trim")
    try pressWorkflowControl("workflow-add-step")
    try assertWorkflowStep(1, "trim")
    try pressWorkflowControl("workflow-edit-step-1")
    try enterWorkflowText("workflow-step-expression", "upper")
    try pressWorkflowControl("workflow-add-step")
    _ = try waitFor("edited workflow step refresh", timeout: 20) {
        findByIdentifier(settingsWindow, "workflow-cancel-edit") == nil ? true : nil
    }
    try assertWorkflowStep(1, "upper")
    try enterWorkflowText("workflow-step-expression", "trim")
    try pressWorkflowControl("workflow-add-step")
    try assertWorkflowStep(2, "trim")
    try pressWorkflowControl("workflow-move-up-2")
    _ = try waitFor("reordered workflow rows", timeout: 20) {
        // Both expressions are read back below, so this is only a refresh
        // barrier: the first row must change from upper to trim.
        guard let row = findByIdentifier(settingsWindow, "workflow-step-row-1") else {
            return nil as Bool?
        }
        return contains(row, fragment: "trim") ? true : nil
    }
    try assertWorkflowStep(1, "trim")
    try assertWorkflowStep(2, "upper")
    guard let syncRow = findByIdentifier(settingsWindow, "settings-sidebar-sync"),
          AXUIElementPerformAction(syncRow, kAXPressAction as CFString) == .success else {
        throw DriverError.failure("could not select Sync & Updates directly")
    }
    _ = try waitFor("Sync & Updates page") {
        contains(settingsWindow, fragment: "Fulcrum checks signed releases automatically") ? true : nil
    }
    try writeJSON(snapshot(application), to: output.appendingPathComponent("settings-accessibility.json"))
    try writeJSON(["platform": "macos", "actions": ["find:catalogprobe", "live:create-rename-delete", "navigate:1-9-65-257-321-313-1", "copy:clipboard-fixture", "set:FulcrumQuery=clip", "set:FulcrumQuery=12*12", "press:Return", "press:CommandComma", "assert:settings-start-at-login", "press:workflow-edit-and-reorder", "press:settings-sidebar-sync", "press:completed-update", "press:update-close", "reopen:update-close"], "assertions": ["localized substring and live file changes without retyping", "packaged SwiftUI window activated", "FulcrumQuery exposed through Accessibility", "macOS clipboard preserved CJK in history and Command-V", "clip query listed clipboard history", "query crossed RVT1 into the embedded backend", "native result list contains 144", "run-action emitted 144 to the native clipboard", "all sixteen settings destinations and the search box are directly accessible", "global hotkey uses a recorder control", "OS-owned Start at login toggle available", "internal update feed is absent", "workflow edit and reorder persisted through native controls", "Sync & Updates opens without a toolbar overflow menu", "native update panel Close hides the actual AppKit window", "completed update panel can be reopened and closed again without a spinner"]], to: output.appendingPathComponent("interaction-trace.json"))
    guard let running = NSRunningApplication(processIdentifier: pid), running.terminate() else { throw DriverError.failure("native application rejected termination") }
} catch {
    if let application = diagnosticApplication, let output = diagnosticOutput { try? writeJSON(snapshot(application), to: output.appendingPathComponent("accessibility-failure.json")) }
    FileHandle.standardError.write(Data("Fulcrum macOS acceptance failed: \(error)\n".utf8))
    exit(1)
}
