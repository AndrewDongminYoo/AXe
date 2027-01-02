import FBSimulatorControl
import Foundation

/// The pauses of an agent paste, in seconds. Tests leave them out.
struct PasteTiming {
    var menuAge = PasteText.menuAge
    var pollInterval = PasteText.pollInterval
    var keyboardPause = 0.3
}

/// `type --paste --agent`. The same steps as `PasteText.paste`, each sent as an agent action: a tap on
/// the field if `--focus` asks for one, the Menu key on the field while it has the keyboard's focus,
/// and a tap on the edit menu's Paste. One reservation spans them, and the reply carries one receipt
/// and the screen after them. Success means that the chosen field changed, not another one.
///
/// Input that was sent is never repeated, but for the Menu key, pressed again when no menu opened.
/// After a refusal that sent nothing, the screen is read and judged afresh before the step is tried
/// again, so what the paste is compared with is always the screen its input met.
extension AgentModeController {
    private static let onClipboard = "The text is on the simulator's clipboard."
    private static let changedScreen: Set<String> = ["nativeIdentityIncomplete", "screenChanged", "targetChanged"]
    private static let unconfirmedPaste = AgentModeFailure(CLIError.Code.actionOutcomeUnknown.rawValue,
        "AXe tapped Paste, but could not see the chosen field change. The field can have refused the text, already held it, or left the screen. Read the screen before trying again.")

    private static let menuClosed = AgentModeFailure(CLIError.Code.elementNotFound.rawValue,
        "The edit menu closed or its Paste was replaced before AXe tapped it, so nothing was pasted. The text is on the simulator's clipboard.")
    private static let focusLost = AgentModeFailure("targetChanged",
        "The field lost the keyboard's focus while its edit menu was open, so AXe did not tap Paste and nothing was pasted. Act again from a current capture.")
    private static let screenUnread = AgentModeFailure("observationFailed",
        "AXe could no longer read the app's screen, so it stopped before tapping Paste and nothing was pasted.")
    private static let appLeft = AgentModeFailure("contextChanged",
        "Another app came to the front, or the display turned or changed, so AXe stopped before tapping Paste and nothing was pasted.")

    private enum PasteStage { case focus, menu, tap }

    func performPaste(_ request: SelectedHIDRequest) async -> SelectedHIDResponse {
        var stage = PasteStage.focus
        var events = 0
        var retried = false
        var tapped = false
        var last: SelectedHIDResponse?
        // The screen as the latest read found it, or nil when that read failed.
        var shown: Record?
        var chosenPID: Int32?
        do {
            try request.validate()
            guard let mode = request.agent, var ref = mode.ref else {
                throw AgentModeFailure("missingRequest", "The agent request is missing.")
            }
            guard !AutomationTarget.isPhysicalInputUDID(simulatorUDID) else {
                throw AgentModeFailure("unsupportedOnDevice", "--paste is available on simulators only.")
            }
            let labels = try pasteLabels()
            var table = try requireRecordIdentity(mode)
            let context = table.context, pid = table.expectedPID
            chosenPID = pid

            func send(_ kind: AgentModeRequest.Kind, on table: Record, ref: String, keys: [SelectedKeyboardPrimitive]? = nil, style: SelectedTapStyle? = nil,
                      focus: AgentTapFocus? = nil) async throws {
                try Task.checkCancellation()
                var action = request
                action.payload = .agent(AgentModeRequest(kind: kind, expectedPID: mode.expectedPID,
                    snapshotID: table.id, ref: ref, keyEvents: keys, tapStyle: style))
                // The limit as the depth: a refused step comes back instead of being repeated inside.
                let response = await performReserved(action, retryDepth: Self.maximumRetries,
                                                     tapFocus: focus)
                let receipt = response.agent?.data.action
                events += max(response.enqueuedEventCount, receipt?.enqueuedEventCount ?? 0)
                last = response
                shown = response.agent?.data.capture == nil ? nil : record
                guard response.agent?.didError == false else { throw PasteStepRefused(response: response) }
            }

            /// The chosen app's screen, or nil when it cannot be read, another app has it or the display changed.
            func read() async throws -> Record? {
                try Task.checkCancellation()
                shown = await refreshTable(context: context, pid: pid)
                // The permission sheet is SpringBoard's: a read held to the app fails while it is up.
                if shown == nil { shown = await refreshTable(context: context, pid: nil) }
                guard let shown else { record = nil; return nil }
                try PasteScreen(snapshot: shown.snapshot).requireNoPermissionSheet(labels, tapped: tapped)
                return shown.expectedPID == pid && shown.context == context ? shown : nil
            }

            /// Why the latest read gave nothing to judge, or nil when it did.
            func lostSight() -> AgentModeFailure? {
                guard let shown else { return Self.screenUnread }
                if shown.expectedPID == pid, shown.context == context { return nil }
                // In split view the other half answers for a chosen half that could not be read.
                return shown.context == context && splitView?.contains { $0.pid == pid } == true ? Self.screenUnread : Self.appLeft
            }

            func pause(_ seconds: Double? = nil) async throws {
                try await Task.sleep(for: .seconds(seconds ?? pasteTiming.pollInterval))
            }

            /// Finds the field again on a later screen of the same app and display, where it can have moved,
            /// and goes on from that screen. Otherwise nothing changes but the screen a reply returns.
            func rebind(to screen: Record) async throws -> Bool {
                var next = screen
                func same() -> Bool { next.expectedPID == pid && next.context == context }
                if same(), let current = await reboundReference(ref, original: table.snapshot, stored: &next), same() {
                    (table, ref, shown) = (next, current, next)
                    return true
                }
                // It can have ended on a read that failed, so the reply's screen is read anew.
                _ = try await read()
                return false
            }

            /// The field of a focus tap once it has focus, or the one field the app put in its place. It is
            /// settled by the first screen that shows either, which can be the tap's own: a field that gets
            /// focus after the tapped one had it belongs to whatever came next.
            func focusedField(_ plan: AgentFocusAndTypePlan, before: AgentModeSnapshot) async throws -> (Record, String) {
                let deadline = now + PasteText.focusTimeout
                let tapped = AgentFocusedField(target: plan.fieldTarget,
                    object: try before.match(target: plan.fieldTarget).nativeIdentity)
                var tappedHadFocus = false
                var next = lostSight() == nil ? shown : nil
                while true {
                    if let next {
                        if tapped.find(in: next.snapshot)?.focused == true { tappedHadFocus = true }
                        let baseline = (try? plan.focusedBaseline(snapshot: next.snapshot, context: next.context, pid: pid))
                            ?? (tappedHadFocus ? nil : plan.replacementBaseline(before: before, after: next.snapshot, context: next.context, pid: pid))
                        if let ref = try? baseline?.focusedReference(snapshot: next.snapshot, context: next.context, pid: pid) {
                            return (next, ref)
                        }
                    }
                    guard now < deadline else { throw lostSight() ?? AgentModeFailure.fieldNotFocused }
                    try await pause()
                    next = try await read()
                }
            }

            /// Sends one input to the field. It is refused, and the field found again, while the keyboard
            /// or the app still moves the screen, so `table` is the still screen the input met. `done` is
            /// asked before every repeat after the screen changed, because the change can be the menu.
            func act(_ kind: AgentModeRequest.Kind, keys: [SelectedKeyboardPrimitive]? = nil,
                     style: SelectedTapStyle? = nil, focus: AgentTapFocus? = nil,
                     check: () throws -> Void = {}, unless done: (Record) -> Bool = { _ in false }) async throws {
                var attempt = 0
                while true {
                    try check()
                    do { return try await send(kind, on: table, ref: ref, keys: keys, style: style, focus: focus) }
                    catch let refused as PasteStepRefused {
                        // After a focus tap the keyboard can take a second or two to report the field.
                        let notReady = kind == .keyPress && mode.kind == .focusAndType
                            && Self.keyboardFocusNotReady(refused.response)
                        guard attempt < Self.maximumRetries, refused.sentNothing,
                              notReady || Self.changedScreen.contains(refused.code) else { throw refused }
                        attempt += 1
                        if notReady {
                            try await pause(pasteTiming.keyboardPause)
                            _ = try await read()
                        }
                        guard let next = shown else { throw refused }
                        if done(next) { return }
                        guard try await rebind(to: next) else { throw refused }
                        retried = true
                    }
                }
            }

            if mode.kind == .focusAndType {
                // Checked before every tap, so a field that cannot be typed into is refused untouched.
                func plan() throws -> AgentFocusAndTypePlan {
                    try AgentFocusAndTypePlan(snapshot: table.snapshot, ref: ref, context: context, pid: pid)
                }
                _ = try plan()
                // The caller's snapshot can be old, and a tap is not refused when focus alone has changed.
                guard let current = try await read() else { throw lostSight() ?? Self.screenUnread }
                guard try await rebind(to: current) else { throw AgentModeFailure.screenChanged }
                try await act(.tap, style: .physical, focus: .unchanged, check: { _ = try plan() })
                // From the screen the tap met: a field that had focus there was not focused by the tap.
                (table, ref) = try await focusedField(plan(), before: table.snapshot)
            }

            stage = .menu
            try await act(.keyPress, keys: PasteText.menuPress)
            // The screen the first Menu key was admitted on, so neither the focus tap nor the menu is
            // taken for the paste, and a button that was there is not taken for the menu's.
            let before = PasteScreen(snapshot: table.snapshot)
            let target = try table.snapshot.target(ref: ref), node = try table.snapshot.match(target: target)
            let field = AgentFocusedField(target: target, object: node.nativeIdentity)
            let hadValue = AgentModeSnapshot.text(node.value) != nil

            func menuPaste(on table: Record) throws -> PasteScreen.Target? {
                try PasteScreen(snapshot: table.snapshot).menuPaste(labels, notIn: before)
            }
            func menu() async throws -> PasteScreen.Target? {
                let deadline = now + PasteText.menuTimeout
                var previous: PasteScreen.Target?
                repeat {
                    if let next = try await read() {
                        let target = try menuPaste(on: next)
                        // The menu grows into place: its item is where it will stay once two reads agree.
                        if let target, let previous, target.place == previous.place, target.object == previous.object { return target }
                        previous = target
                    }
                    try await pause()
                    // A menu first seen as the time runs out is given time to settle.
                } while now < deadline || (previous != nil && now < deadline + PasteText.menuTimeout)
                return nil
            }

            /// The menu's Paste once it has been in one place for `menuAge`, on a screen where the chosen
            /// field has focus, with the field's value there. A read that fails or misses one of them
            /// while the keyboard settles is followed by another until the time runs out.
            func agedPaste(_ first: PasteScreen.Target) async throws -> (table: Record, ref: String, value: String?) {
                var opened = first
                var problem = Self.menuClosed
                let deadline = now + pasteTiming.menuAge + PasteText.menuTimeout
                try await pause(pasteTiming.menuAge)
                repeat {
                    if let current = try await read() {
                        if let paste = try menuPaste(on: current) {
                            guard paste.object == opened.object else { throw Self.menuClosed }
                            if paste.place != opened.place {
                                opened = paste
                                problem = Self.menuClosed
                                try await pause(pasteTiming.menuAge)
                                continue
                            }
                            // iOS pastes into whichever field has focus by now.
                            if let node = field.find(in: current.snapshot), node.focused == true {
                                let value = AgentModeSnapshot.text(node.value)
                                if value != nil || !hadValue {
                                    return (current, current.snapshot.elements[paste.index].ref, value)
                                }
                                // A value that went missing is not one to compare the paste with.
                                problem = Self.screenUnread
                            } else { problem = Self.focusLost }
                        } else { problem = Self.menuClosed }
                    } else { problem = lostSight() ?? Self.screenUnread }
                    try await pause()
                } while now < deadline
                throw problem
            }

            var opened = try await menu()
            if opened == nil, let screen = shown, try await rebind(to: screen) {
                try await act(.keyPress, keys: PasteText.menuPress, unless: { (try? menuPaste(on: $0)) != nil })
                opened = try await menu()
            }
            guard let opened else {
                if let lost = lostSight() { throw lost }
                guard before.hasPasteButton(labels) else { throw PasteText.noMenu }
                throw AgentModeFailure(CLIError.Code.elementNotFound.rawValue, "A Paste button was on screen before AXe opened the field's edit menu, and no other one appeared, so AXe could not tell whose it is and nothing was pasted. If it belongs to an edit menu that was open already, tap its row in the capture of this reply: the text is on the clipboard.")
            }

            stage = .tap
            var value: String?
            var attempt = 0
            while true {
                let paste = try await agedPaste(opened)
                value = paste.value
                do {
                    try await send(.tap, on: paste.table, ref: paste.ref, focus: .on(field))
                    break
                } catch let refused as PasteStepRefused {
                    tapped = !refused.sentNothing
                    guard attempt < Self.maximumRetries, refused.sentNothing,
                          Self.changedScreen.contains(refused.code) else { throw refused }
                    attempt += 1
                    retried = true
                }
            }
            tapped = true

            /// The reply once the chosen field holds something else. A field read without a value shows
            /// nothing about the paste, and an empty one that had no value before is still empty.
            func arrived(_ after: Record?) -> SelectedHIDResponse? {
                guard let after, let node = field.find(in: after.snapshot),
                      let text = AgentModeSnapshot.text(node.value), text != value ?? "" else { return nil }
                let native = pasteResponse(request, last: last, outcome: "enqueuedAndDrained", events: events)
                return success(request, native: native, capture: pasteCapture(after),
                    action: receipt(mode.kind, native, retried: retried),
                    cache: AgentModeCacheState(status: "refreshed", reason: "inputCompleted", requiresRefresh: false))
            }

            // The tap's own screen first: a field that submits itself can be gone by the next read.
            if let shown {
                try PasteScreen(snapshot: shown.snapshot).requireNoPermissionSheet(labels, tapped: true)
                if lostSight() == nil, let reply = arrived(shown) { return reply }
            }
            let deadline = now + PasteText.arrivalTimeout
            repeat {
                if let reply = arrived(try await read()) { return reply }
                try await pause()
            } while now < deadline
            // In split view the chosen app can still be read while the permission sheet is up.
            if let front = await refreshTable(context: context, pid: nil) {
                shown = front
                try PasteScreen(snapshot: front.snapshot).requireNoPermissionSheet(labels, tapped: true)
                if let reply = arrived(try await read()) { return reply }
            } else { (shown, record) = (nil, nil) }
            throw Self.unconfirmedPaste
        } catch {
            let refused = error as? PasteStepRefused
            if events == 0, refused?.sentNothing != false { return await pasteNotStarted(request, error, refused: refused, shown: publishable(shown, for: request, pid: chosenPID, error: error), pid: chosenPID, retried: retried) }
            var reason = Self.pasteFailure(error, tapped: tapped)
            if let refused {
                // The step's own words can say that nothing was sent, which is true of the step alone, or
                // not known when the reply to its input was lost.
                let step: String
                switch stage {
                case .focus: step = "tap the field"
                case .menu: step = "open the field's edit menu"
                case .tap: step = "tap the edit menu's Paste"
                }
                reason = AgentModeFailure(refused.code, "AXe could not \(step), so nothing was pasted. Input sent before that is in the action receipt and was not undone.")
                if !refused.sentNothing {
                    reason = AgentModeFailure(refused.code, tapped
                        ? "AXe's tap on Paste did not finish cleanly, so its result is not known. Read the field before trying again."
                        : "AXe tried to \(step), and that input did not finish cleanly. Nothing was pasted. Read the screen before trying again.")
                }
            }
            let native = pasteResponse(request, last: last,
                outcome: refused == nil ? "enqueuedAndDrained" : "failedNoReplay", events: events)
            let capture = publishable(shown, for: request, pid: chosenPID, error: error).flatMap { $0.id == record?.id ? pasteCapture($0) : nil }
            let response = failure(request, reason, native: native,
                action: request.agent.map { receipt($0.kind, native, retried: retried) },
                cache: capture == nil ? nil
                    : AgentModeCacheState(status: "refreshed", reason: reason.code, requiresRefresh: false),
                // A quarantine keeps its own recovery steps.
                nextSteps: native.quarantine != nil ? nil
                    : [pasteNextStep(reason.code, tapped: tapped, hasCapture: capture != nil)],
                capture: capture)
            // `failure` words some codes for an action of one step, which would say that nothing was sent.
            return native.quarantine == nil && native.cleanup != "uncertain" ? restated(response, error: reason) : response
        }
    }

    /// The screen a stopped paste may return. Another app's goes to the caller as it would after any
    /// agent action: not when the caller named the app it expects, nor in split view. The permission
    /// sheet always does.
    private func publishable(_ shown: Record?, for request: SelectedHIDRequest, pid: Int32?, error: any Error) -> Record? {
        guard let shown, let pid, shown.expectedPID != pid,
              (error as? CLIOutputFailure)?.code != "pastePermissionRequired" else { return shown }
        return AgentAppHandOver.follows(assertedPID: request.agent?.expectedPID, splitView: splitView?.isEmpty == false)
            ? shown : nil
    }

    private func restated(_ response: SelectedHIDResponse, error: AgentModeFailure) -> SelectedHIDResponse {
        guard let result = response.agent else { return response }
        let data = result.data
        var response = response
        response.error = error.message
        response.agent = AgentModeResult(error: error, capture: data.capture, action: data.action, cache: data.cache,
            context: data.context, quarantine: data.quarantine, observation: data.observation, nextSteps: result.nextSteps)
        return response
    }

    /// A paste refused before any input: the refusal as the step gave it, with the current screen where it
    /// can be read, and what became of the text. A request that did not pass its own checks (`pid` is nil
    /// until then) or names an older snapshot gives no screen, because reading one would replace the
    /// current table.
    private func pasteNotStarted(_ request: SelectedHIDRequest, _ error: any Error, refused: PasteStepRefused?,
                                 shown: Record?, pid: Int32?, retried: Bool) async -> SelectedHIDResponse {
        let response = refused?.response ?? failure(request, Self.pasteFailure(error, tapped: false))
        guard let result = response.agent, response.quarantine == nil else { return response }
        var current = shown?.id == record?.id ? shown : nil
        if current == nil, pid != nil, let record, record.id == request.agent?.snapshotID {
            current = await refreshTable(context: record.context, pid: record.expectedPID)
        }
        let data = result.data, code = result.error?.code
        var action = data.action
        // The depth that keeps a step from being repeated inside reads as a retry.
        action?.retried = retried ? true : nil
        let screen = current == nil ? "Run describe-ui --agent to see the current screen."
            : "The capture is the current screen; choose the next action from its snapshot ID."
        var reply = response
        reply.agent = AgentModeResult(error: result.error, capture: current.map(pasteCapture),
            action: action, cache: AgentModeCacheState(status: current == nil ? "invalidated" : "refreshed", reason: code,
                requiresRefresh: current == nil),
            context: current?.context ?? data.context, observation: data.observation,
            nextSteps: ["Input was not sent. \(screen)", "Nothing was pasted. \(Self.onClipboard)"])
        return reply
    }

    private static func pasteFailure(_ error: any Error, tapped: Bool) -> AgentModeFailure {
        switch error {
        case let known as PasteStepRefused:
            return known.response.agent?.error ?? AgentModeFailure(known.code, "A step of the paste was refused.")
        case let known as AgentModeFailure: return known
        case let known as CLIError: return AgentModeFailure(known.code.rawValue, known.errorDescription)
        case let known as CLIOutputFailure: return AgentModeFailure(known.code, known.message)
        default:
            return AgentModeFailure("pasteStopped", tapped
                ? "The paste stopped after Paste was tapped, so its result is not known. Read the field before trying again."
                : "The paste stopped before Paste was tapped, so nothing was pasted.")
        }
    }

    private func pasteNextStep(_ code: String, tapped: Bool, hasCapture: Bool) -> String {
        let screen = hasCapture ? "The capture is the current screen." : "Run describe-ui --agent to see the current screen."
        let sheet = code == "pastePermissionRequired" ? " The answer to iOS's sheet is the user's." : ""
        guard tapped else { return "\(screen)\(sheet) Nothing was pasted. \(Self.onClipboard)" }
        return "\(screen)\(sheet) Paste was tapped and can have taken effect: check the field before pasting again."
    }

    /// The reply to the whole paste on the evidence of its last input, counting the events of all.
    private func pasteResponse(_ request: SelectedHIDRequest, last: SelectedHIDResponse?, outcome: String,
                               events: Int) -> SelectedHIDResponse {
        SelectedHIDResponse(version: SelectedHIDRequest.version, requestID: request.requestID, brokerID: owner.brokerID,
            outcome: outcome, token: nil, enqueuedEventCount: events, cleanup: last?.cleanup ?? "notNeeded", error: nil,
            context: last?.context, quarantine: last?.agent?.data.quarantine ?? last?.quarantine)
    }

    /// The first page of a table, whatever a refused request asked for.
    private func pasteCapture(_ table: Record) -> AgentModeCapture {
        let capture = table.snapshot.capture(id: table.id, sequence: table.sequence, udid: simulatorUDID,
            request: AgentModeRequest(kind: .describe), applicationPID: table.expectedPID, context: table.context,
            unchanged: false, expiresIn: Self.timeToLive)
        return placed(capture, after: nil) ?? capture
    }
}

/// A step of a paste that the ordinary agent checks refused, or whose input did not finish.
private struct PasteStepRefused: Error {
    let response: SelectedHIDResponse
    var code: String { response.agent?.error?.code ?? "nativeActionFailed" }
    /// Nothing can have reached the simulator. A release that was needed means that something may have,
    /// even when no event was counted: a key or touch whose reply was lost is not counted.
    var sentNothing: Bool {
        response.enqueuedEventCount == 0 && (response.agent?.data.action?.enqueuedEventCount ?? 0) == 0
            && response.cleanup == "notNeeded" && response.quarantine == nil
    }
}
