import ArgumentParser
import FBSimulatorControl
import Foundation
import Testing
@testable import AXe

/// `axe type --paste --agent` through the agent controller, on a simulator that is a tree in memory.
// One at a time: the controller runs on the main actor, which tests with time limits share.
@Suite("Agent type --paste", .serialized)
@MainActor
struct AgentPasteTests {
    private nonisolated static let udid = "4A4D3F14-5E8B-4C5B-9D1E-4F2A5B6C7D8E"
    private nonisolated static let table = "3FF70D78-26DA-4314-B37B-4CB57D2A1A85"

    @Test("A paste opens the focused field's menu, taps its Paste and returns one receipt and the new screen")
    func focusedField() async throws {
        let fake = Fake(focused: true)
        let (result, response) = try await fake.paste()
        #expect(!result.didError && fake.value == "old안녕" && fake.inputs == ["menu", "tap Paste"])
        let action = try #require(result.data.action)
        #expect(action.kind == .typeText && action.outcome == "enqueuedAndDrained" && action.enqueuedEventCount == 4)
        #expect(response.enqueuedEventCount == 4 && !result.data.cache.requiresRefresh)
        #expect(result.data.capture?.snapshotID == fake.controller.record?.id)
        #expect(result.data.capture?.targets.contains { $0.contains("old안녕") } == true)
    }

    @Test("--focus taps the field first, and a value that the focus changes is not taken for the paste")
    func focusFirst() async throws {
        let fake = Fake(focused: false)
        fake.valueOnFocus = "https://example.com"
        let (result, _) = try await fake.paste(focus: true)
        #expect(!result.didError && fake.value == "https://example.com안녕")
        #expect(fake.inputs == ["tap Field", "menu", "tap Paste"])
        #expect(result.data.action?.kind == .focusAndType && result.data.action?.enqueuedEventCount == 6)

        let refusing = Fake(focused: false)
        refusing.valueOnFocus = "https://example.com"
        refusing.onPaste = .nothing
        #expect(try await refusing.paste(focus: true).0.error?.code == "actionOutcomeUnknown")
    }

    @Test("A field without focus, or an old snapshot, is refused before any input")
    func refusedBeforeInput() async throws {
        let fake = Fake(focused: false)
        let (result, response) = try await fake.paste()
        #expect(result.error?.code == "unsupportedReference" && fake.inputs.isEmpty && response.enqueuedEventCount == 0)
        #expect(result.nextSteps.last == "Nothing was pasted. The text is on the simulator's clipboard.")
        let stale = Fake(focused: true)
        #expect(try await stale.paste(snapshot: UUID()).0.error?.code == "snapshotMissing" && stale.inputs.isEmpty)
    }

    @Test("The Menu key is pressed again when no menu opened, and no more than twice")
    func menuRetry() async throws {
        let late = Fake(focused: true)
        late.menuOpensOnPress = 2
        #expect(try await !late.paste().0.didError && late.inputs == ["menu", "menu", "tap Paste"])
        let never = Fake(focused: true)
        never.menuOpensOnPress = .max
        let result = try await never.paste().0
        #expect(result.error?.code == "elementNotFound" && never.inputs == ["menu", "menu"])
        #expect(result.data.capture != nil && result.data.action?.enqueuedEventCount == 4)
        #expect(result.nextSteps.first?.contains("Nothing was pasted") == true)
    }

    @Test("A Paste button the app already showed is never tapped")
    func ownPasteButton() async throws {
        let fake = Fake(focused: true)
        fake.ownPaste = true
        fake.menuOpensOnPress = .max
        #expect(try await fake.paste().0.error?.code == "elementNotFound" && fake.inputs == ["menu", "menu"])
    }

    @Test("iOS's permission sheet is returned as a capture and never answered")
    func permissionSheet() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .sheet
        let result = try await fake.paste().0
        #expect(result.error?.code == "pastePermissionRequired" && fake.inputs == ["menu", "tap Paste"])
        #expect(result.data.capture?.applicationPID == 77 && !result.data.cache.requiresRefresh)
        #expect(result.data.capture?.targets.contains { $0.contains("Allow Paste") } == true)
        #expect(result.data.action?.enqueuedEventCount == 4)
        #expect(result.error?.message.contains("read the field before pasting again") == true
            && result.nextSteps.first?.contains("check the field before pasting again") == true)
    }

    @Test("A refused Paste tap reports the Menu key that was sent before it")
    func refusedTap() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .refused
        let result = try await fake.paste().0
        #expect(result.error?.code == "targetCovered" && fake.value == "old" && result.data.capture != nil)
        #expect(result.data.action?.kind == .typeText && result.data.action?.enqueuedEventCount == 2)
        #expect(result.data.action?.outcome == "failedNoReplay" && result.error?.message.contains("nothing was sent") == false)
        #expect(result.nextSteps.count == 1 && result.nextSteps[0].contains("Nothing was pasted"))
    }

    @Test("A field that changed while the menu opened is not taken for the paste")
    func changeBeforeTap() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .nothing
        fake.valueOnMenu = "autofilled"
        #expect(try await fake.paste().0.error?.code == "actionOutcomeUnknown" && fake.value == "autofilled")
    }

    @Test("Another field's change, or the chosen field's disappearance, is not taken for the paste")
    func otherField() async throws {
        for effect in [Fake.Effect.otherField, .fieldGone] {
            let fake = Fake(focused: true)
            fake.other = "other"
            fake.onPaste = effect
            let result = try await fake.paste().0
            #expect(result.error?.code == "actionOutcomeUnknown" && fake.inputs == ["menu", "tap Paste"], "\(effect)")
        }
    }

    @Test("Another app in front after the tap is not taken for the paste")
    func otherApp() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .otherApp
        #expect(try await fake.paste().0.error?.code == "actionOutcomeUnknown")
    }

    @Test("Paste is not tapped once the chosen field has lost focus")
    func focusLost() async throws {
        let fake = Fake(focused: true)
        fake.menuTakesFocus = true
        let result = try await fake.paste().0
        #expect(result.error?.code == "targetChanged" && fake.inputs == ["menu"])
        #expect(result.data.action?.enqueuedEventCount == 2 && result.data.capture != nil)
    }

    @Test("A change that refused the first Paste tap is not taken for the paste after the retry")
    func changeAtTap() async throws {
        let fake = Fake(focused: true)
        fake.valueAtRefusedTap = "autofilled"
        fake.onPaste = .nothing
        #expect(try await fake.paste().0.error?.code == "actionOutcomeUnknown" && fake.value == "autofilled")
        let working = Fake(focused: true)
        working.valueAtRefusedTap = "autofilled"
        let result = try await working.paste().0
        #expect(!result.didError && working.value == "autofilled안녕" && working.inputs == ["menu", "tap Paste"])
        #expect(result.data.action?.retried == true && result.data.action?.enqueuedEventCount == 4)
    }

    @Test("The app's own Paste button is not the menu's, wherever the keyboard moves it")
    func movedPasteButton() async throws {
        for opens in [1, Int.max] {
            let fake = Fake(focused: false)
            fake.ownPaste = true
            fake.keyboardMovesScreen = true
            fake.menuOpensOnPress = opens
            let result = try await fake.paste(focus: true).0
            #expect(fake.ownPasteTaps == 0)
            #expect(opens == 1 ? !result.didError : result.error?.code == "elementNotFound")
            #expect(fake.inputs == (opens == 1 ? ["tap Field", "menu", "tap Paste"] : ["tap Field", "menu", "menu"]))
        }
    }

    @Test("A Paste button that comes with the keyboard is there before the menu is asked for")
    func pasteButtonWithKeyboard() async throws {
        let fake = Fake(focused: false)
        fake.ownPaste = true
        fake.ownPasteComesWithKeyboard = true
        fake.keyboardMovesScreen = true
        fake.menuOpensOnPress = .max
        #expect(try await fake.paste(focus: true).0.error?.code == "elementNotFound" && fake.ownPasteTaps == 0)
    }

    @Test("A menu first seen as the time runs out is waited for, not opened again")
    func lateMenu() async throws {
        let fake = Fake(focused: true)
        fake.menuReadsLate = 5
        #expect(try await !fake.paste().0.didError && fake.inputs == ["menu", "tap Paste"])
    }

    @Test("An edit menu that was open already is named, and its Paste is left to the agent")
    func menuOpenAlready() async throws {
        let fake = Fake(focused: true)
        fake.openMenu()
        let result = try await fake.paste().0
        #expect(result.error?.code == "elementNotFound" && result.error?.message.contains("open already") == true)
        #expect(!fake.inputs.contains("tap Paste") && result.data.capture?.targets.contains { $0.contains("|Paste|") } == true)
    }

    @Test("A field that does not take the focus tap is reported with one receipt of that tap")
    func focusRefused() async throws {
        let fake = Fake(focused: false)
        fake.takesFocus = false
        let result = try await fake.paste(focus: true).0
        #expect(result.error?.code == "fieldNotFocused" && fake.inputs == ["tap Field"])
        #expect(result.data.batch == nil && result.data.action?.kind == .focusAndType && result.data.action?.enqueuedEventCount == 2)
    }

    @Test("A permission sheet before the tap says that nothing was pasted, and nothing else")
    func sheetBeforeTap() async throws {
        let fake = Fake(focused: true)
        fake.sheetOnMenu = true
        let result = try await fake.paste().0
        #expect(result.error?.code == "pastePermissionRequired" && fake.inputs == ["menu"])
        #expect(result.error?.message.contains("Nothing was pasted") == true)
        #expect(result.nextSteps.count == 1 && result.nextSteps[0].contains("Nothing was pasted") && !result.nextSteps[0].contains("check the field"))
    }

    @Test("A field read without a value, or another field with its ID, is not taken for the paste")
    func noEvidence() async throws {
        for effect in [Fake.Effect.valueGone, .fieldReplaced] {
            let fake = Fake(focused: true)
            fake.onPaste = effect
            #expect(try await fake.paste().0.error?.code == "actionOutcomeUnknown", "\(effect)")
        }
    }

    @Test("A read that fails once while the menu settles does not end the paste")
    func passingReadFailure() async throws {
        let fake = Fake(focused: true)
        fake.failedReads = [5]
        #expect(try await !fake.paste().0.didError && fake.inputs == ["menu", "tap Paste"])
    }

    @Test("A screen that cannot be read after the Menu key is called that, and not a missing menu")
    func unreadableBeforeTap() async throws {
        let fake = Fake(focused: true)
        fake.failedReads = Set(3...60)
        let result = try await fake.paste().0
        #expect(result.error?.code == "observationFailed" && result.error?.message.contains("nothing was sent") == false)
        #expect(result.data.action?.enqueuedEventCount == 2 && result.data.capture == nil && !fake.inputs.contains("tap Paste"))
    }

    @Test("A Paste item that is replaced while it ages is not tapped")
    func replacedItem() async throws {
        let fake = Fake(focused: true)
        fake.menuItemReplacedAtRead = 6
        #expect(try await fake.paste().0.error?.code == "elementNotFound" && fake.inputs == ["menu"])
    }

    @Test("The Paste tap itself is refused when the chosen field has lost focus since the last read")
    func focusLostAtTap() async throws {
        let fake = Fake(focused: true)
        fake.focusLostAtTap = true
        #expect(try await fake.paste().0.error?.code == "targetChanged" && fake.inputs == ["menu"] && fake.value == "old")
    }

    @Test("Input that may have been delivered without a reply is not sent again, and not called unsent")
    func lostReply() async throws {
        let menu = Fake(focused: true)
        menu.lostReplyTo = "menu"
        let first = try await menu.paste().0
        #expect(first.error?.code == "screenChanged" && menu.inputs == ["menu"] && first.nextSteps.allSatisfy { !$0.contains("not sent") })
        #expect(first.error?.message.contains("nothing was sent") == false)
        let tap = Fake(focused: true)
        tap.lostReplyTo = "tap Paste"
        let second = try await tap.paste().0
        #expect(tap.inputs == ["menu", "tap Paste"] && second.nextSteps.first?.contains("can have taken effect") == true)
        #expect(second.error?.message.contains("result is not known") == true)
    }

    @Test("A field that had focus on the screen the focus tap met is not taken for the tapped one's replacement")
    func replacementFocusedEarlier() async throws {
        let fake = Fake(focused: false)
        fake.other = "other"
        fake.otherFocusedAtRefusedTap = true
        fake.fieldGoneOnFocusTap = true
        #expect(try await fake.paste(focus: true).0.error?.code == "fieldNotFocused" && fake.inputs == ["tap Field"])
    }

    @Test("The field an app puts in place of the tapped one takes the paste, also when another had focus in an old snapshot")
    func replacedByFocus() async throws {
        for earlierFocus in [false, true] {
            let fake = Fake(focused: false)
            fake.other = "url"
            fake.otherTakesOver = true
            fake.otherHadFocusInSnapshot = earlierFocus
            let result = try await fake.paste(focus: true).0
            #expect(fake.other == "url안녕" && fake.inputs == ["tap Field", "menu", "tap Paste"])
            #expect(result.error?.message == nil, "\(earlierFocus)")
        }
    }

    @Test("A field that gets focus by itself as the focus tap is admitted is not the tapped one's replacement")
    func focusArrivesAtTap() async throws {
        let fake = Fake(focused: false)
        fake.other = "other"
        fake.otherTakesFocusAtTap = true
        fake.fieldGoneOnFocusTap = true
        #expect(try await fake.paste(focus: true).0.error?.code == "fieldNotFocused" && fake.inputs == ["tap Field"])
    }

    @Test("Once the tapped field had focus, a field of the next screen does not take the paste")
    func nextScreenAfterFocus() async throws {
        let fake = Fake(focused: false)
        fake.other = "login"
        fake.nextScreenAfterFocus = true
        let result = try await fake.paste(focus: true).0
        #expect(result.didError && fake.inputs == ["tap Field"] && fake.other == "login")
    }

    @Test("A field that submits itself once it has the text took the paste, though it is gone by the next read")
    func submitsItself() async throws {
        let fake = Fake(focused: true)
        fake.goneAfterPaste = true
        let result = try await fake.paste().0
        #expect(!result.didError && result.data.capture?.targets.contains { $0.contains("old안녕") } == true)
    }

    @Test("A tapped field that had focus under another label is not given up for a field of the next screen")
    func relabelledField() async throws {
        let fake = Fake(focused: false)
        fake.other = "login"
        fake.nextScreenAfterFocus = true
        fake.labelWhenFocused = "Editing"
        #expect(try await fake.paste(focus: true).0.error?.code == "fieldNotFocused" && fake.inputs == ["tap Field"])
    }

    @Test("A row with the same ID that the app adds after the paste does not hide the field's change")
    func sharedIDAfterPaste() async throws {
        let fake = Fake(focused: true)
        fake.addsRowAfterPaste = true
        #expect(try await !fake.paste().0.didError && fake.value == "old안녕")
    }

    @Test("The Menu key is not pressed again on a display that turned")
    func turnedWhileOpening() async throws {
        let fake = Fake(focused: true)
        fake.menuOpensOnPress = .max
        fake.turnsAfterRead = 5
        #expect(try await fake.paste().0.error?.code == "contextChanged" && fake.inputs == ["menu"])
    }

    @Test("A wrong --expected-pid is refused without reading or replacing the table")
    func wrongPID() async throws {
        let fake = Fake(focused: true)
        let result = try await fake.paste(expectedPID: 222).0
        #expect(result.error?.code == "contextChanged" && fake.inputs.isEmpty && result.data.capture == nil && fake.reads == 1)
    }

    @Test("A field that has moved partly off the screen is refused before the focus tap")
    func partlyOffScreen() async throws {
        let fake = Fake(focused: false)
        fake.fieldMovesRightAfterRead = 1
        let result = try await fake.paste(focus: true).0
        #expect(result.didError && fake.inputs.isEmpty)
    }

    @Test("An empty field that comes to report an empty value did not take the text")
    func stillEmpty() async throws {
        let fake = Fake(focused: true)
        fake.value = nil
        fake.onPaste = .emptied
        #expect(try await fake.paste().0.error?.code == "actionOutcomeUnknown")
        let working = Fake(focused: true)
        working.value = nil
        #expect(try await !working.paste().0.didError && working.value == "안녕")
    }

    @Test("A display that turned after the snapshot is refused before the focus tap")
    func turnedDisplay() async throws {
        let fake = Fake(focused: false)
        fake.turnsAfterRead = 1
        let result = try await fake.paste(focus: true).0
        #expect(result.error?.code == "contextChanged" && fake.inputs.isEmpty && result.data.capture != nil)
    }

    @Test("Another app's screen is returned only when the caller did not name the app")
    func otherAppsScreen() async throws {
        for named in [false, true] {
            let fake = Fake(focused: true)
            fake.onPaste = .otherApp
            let result = try await fake.paste(expectedPID: named ? 1234 : nil).0
            #expect(result.error?.code == "actionOutcomeUnknown" && (result.data.capture == nil) == named)
        }
    }

    @Test("A value that goes missing before the tap is not what the paste is compared with")
    func valueMissingBeforeTap() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .nothing
        fake.valueMissingWithMenu = true
        #expect(try await fake.paste().0.error?.code == "observationFailed" && fake.inputs == ["menu"])
    }

    @Test("A malformed request is refused without using its page options")
    func malformedPage() async throws {
        let fake = Fake(focused: true)
        var request = AgentModeRequest(kind: .typeText, snapshotID: try await fake.capture().snapshotID, ref: "e2", paste: true)
        request.rowOffset = .max
        #expect(await fake.send(request).agent?.error?.code == "invalidPaste")
    }

    @Test("A capture returned with a refusal before input is the current one")
    func currentCaptureOnRefusal() async throws {
        let fake = Fake(focused: true)
        fake.fieldKeepsMoving = true
        let result = try await fake.paste().0
        #expect(result.error?.code == "screenChanged" && fake.inputs.isEmpty)
        #expect(result.data.capture?.snapshotID == fake.controller.record?.id && result.data.capture != nil)
    }

    @Test("A screen that can no longer be read is not returned as the current one")
    func unreadableAfterTap() async throws {
        for readable in [0, 3, 7] {
            let fake = Fake(focused: true)
            fake.onPaste = .unreadable
            fake.readsBeforeUnreadable = readable
            let result = try await fake.paste().0
            #expect(result.error?.code == "actionOutcomeUnknown" && result.data.capture == nil && result.data.cache.requiresRefresh)
        }
    }

    @Test("--stdin and --file pastes are read up to the clipboard's limit by the command itself")
    func commandText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("axe-paste-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data((String(repeating: "가", count: 1000) + "\n").utf8).write(to: file)
        let type = try Type.parse(["--file", file.path, "--paste", "--agent", "--snapshot-id", Self.table, "--ref", "e7", "--udid", Self.udid])
        #expect(try type.pasteText() == String(repeating: "가", count: 1000) + "\n")
    }

    @Test("A second paste waits for the first to finish")
    func exclusive() async throws {
        @MainActor final class Order { var steps: [String] = [] }
        let order = Order()
        let started = AsyncStream<Void>.makeStream()
        let first = Task { @MainActor in
            defer { started.continuation.finish() }
            try await PasteText.exclusively {
                order.steps.append("first in")
                started.continuation.yield()
                try await Task.sleep(for: .milliseconds(200))
                order.steps.append("first out")
            }
        }
        var starts = started.stream.makeAsyncIterator()
        await starts.next()
        try await PasteText.exclusively { order.steps.append("second") }
        try await first.value
        #expect(order.steps == ["first in", "first out", "second"])
    }

    @Test("The text is read byte for byte, up to the clipboard's limit")
    func exactText() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data("\n안녕\n".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(try AgentModeCommandAdapter.readText(nil, useStdin: true, inputFile: nil,
            standardInput: pipe.fileHandleForReading, limit: SimulatorClipboard.maximumBytes) == "\n안녕\n")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("axe-paste-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        for (count, accepted) in [(65_536, true), (65_537, false)] {
            try Data(repeating: 65, count: count).write(to: file)
            #expect(((try? AgentModeCommandAdapter.readText(nil, useStdin: false, inputFile: file.path,
                limit: SimulatorClipboard.maximumBytes)) != nil) == accepted)
        }
    }

    @Test("A tapped Paste that changes no field is not repeated, and the reply says to check the field")
    func nothingArrived() async throws {
        let fake = Fake(focused: true)
        fake.onPaste = .nothing
        let result = try await fake.paste().0
        #expect(result.error?.code == "actionOutcomeUnknown" && fake.inputs == ["menu", "tap Paste"])
        #expect(result.data.capture != nil && result.nextSteps.first?.contains("check the field before pasting again") == true)
    }

    @Test("The command sends the field and no text")
    func command() throws {
        for (extra, kind) in [([], AgentModeRequest.Kind.typeText), (["--focus"], .focusAndType)] {
            let type = try Type.parse(["안녕", "--paste", "--agent", "--snapshot-id", Self.table, "--ref", "e7", "--udid", Self.udid] + extra)
            let request = try #require(try type.agentPasteRequest().agent)
            #expect(request.kind == kind && request.paste == true && request.text == nil && request.ref == "e7")
        }
    }

    @Test("Agent --paste takes a native field ref only", arguments: [
        (["--focus-id", "field"], "requires --snapshot-id and --ref"),
        (["--snapshot-id", table, "--ref", "w2", "--focus"], "not a web control"),
        (["--snapshot-id", table, "--ref", "e2", "--focus-check-interval", "1"], "without --focus-id or --focus-check-interval"),
        (["--snapshot-id", table, "--ref", "e2", "--layout", "us"], "cannot be combined with --layout"),
    ])
    func refusedOptions(options: [String], message: String) {
        #expect { _ = try Type.parse(["안녕", "--paste", "--agent", "--udid", Self.udid] + options) } throws: {
            Type.message(for: $0).contains(message)
        }
    }

    @Test("A paste request names one native field and carries no text")
    func validation() throws {
        let id = try #require(UUID(uuidString: Self.table))
        try AgentModeRequest(kind: .typeText, snapshotID: id, ref: "e2", paste: true).validate()
        for bad in [AgentModeRequest(kind: .typeText, snapshotID: id, ref: "e2", text: "a", paste: true),
                    AgentModeRequest(kind: .typeText, snapshotID: id, ref: "w2", paste: true),
                    AgentModeRequest(kind: .tap, snapshotID: id, ref: "e2", paste: true),
                    AgentModeRequest(kind: .typeText, ref: "e2", paste: true),
                    AgentModeRequest(kind: .typeText, snapshotID: id, ref: "e2", focusCheckInterval: 1, paste: true),
                    AgentModeRequest(kind: .typeText, snapshotID: id, ref: "e2", fieldMayMove: true, paste: true)] {
            #expect(throws: AgentModeFailure.self) { try bad.validate() }
        }
        try AgentModeRequest(kind: .focusAndType, snapshotID: id, ref: "e2", paste: true).validate()
    }

    @Test("--output after --paste selects the format")
    func outputAfterPaste() {
        let invocation = CLIOutputInvocation(arguments: ["type", "x", "--paste", "--output", "json", "--udid", Self.udid])
        #expect(invocation.format == .json && !invocation.arguments.contains("--output"))
    }

    /// One app with a text field, whose edit menu, paste and permission sheet are set by the test.
    @MainActor
    private final class Fake: AgentModeInputOwner {
        enum Effect { case text, emptied, sheet, nothing, refused, otherField, fieldGone, otherApp, unreadable, valueGone, fieldReplaced }
        let brokerID = UUID()
        let isBusy = false
        /// Each read of the screen takes half a second of the controller's clock, and no real time.
        private(set) var currentTime: TimeInterval = 0
        var focused: Bool
        var value: String? = "old"
        var turnsAfterRead = Int.max
        var otherTakesFocusAtTap = false
        var valueOnFocus: String?
        var valueOnMenu: String?
        var menuOpensOnPress = 1
        var ownPaste = false
        private(set) var ownPasteTaps = 0
        /// A second field of the app, and what the test makes the screen do.
        var other: String?
        var ownPasteComesWithKeyboard = false
        var readsBeforeUnreadable = 0
        /// Reads, counted from 1, that fail, and the one from which the menu's Paste is another object.
        var failedReads: Set<Int> = []
        var menuItemReplacedAtRead = Int.max
        var focusLostAtTap = false
        var fieldKeepsMoving = false
        /// The input whose reply is lost after it may have been delivered.
        var lostReplyTo: String?
        var otherFocusedAtRefusedTap = false
        var fieldGoneOnFocusTap = false
        var valueMissingWithMenu = false
        /// The focus tap removes the tapped field and gives focus to the other one, as Safari does.
        var otherTakesOver = false
        var otherHadFocusInSnapshot = false { didSet { otherFocused = otherHadFocusInSnapshot } }
        private var otherFocused = false
        private(set) var reads = 0
        var nextScreenAfterFocus = false
        var goneAfterPaste = false
        var addsRowAfterPaste = false
        var labelWhenFocused: String?
        private var readsAfterPaste = Int.max
        var fieldMovesRightAfterRead = Int.max
        private var readsAfterFocusTap = Int.max
        var takesFocus = true
        var menuTakesFocus = false
        var sheetOnMenu = false
        var keyboardMovesScreen = false
        /// Reads that come before the menu shows after its key.
        var menuReadsLate = 0
        /// The first Paste tap is refused because the field changed to this.
        var valueAtRefusedTap: String?
        var onPaste = Effect.text
        private(set) var inputs: [String] = []
        private var menu = false
        private var sheet = false
        private var fieldGone = false
        private var otherApp = false
        private var unreadable = false
        private var valueGone = false
        private var fieldObject: UInt64 = 10
        private var offset = 0.0
        private(set) var controller: AgentModeController!

        init(focused: Bool) {
            self.focused = focused
            controller = AgentModeController(simulatorUDID: UUID().uuidString, logger: AxeLogger(), owner: self,
                discoverDisplay: { _ in
                    try AgentModeController.display(of: .fixture(width: 390, height: 844))
                })
            controller.pasteLabels = {
                PasteLabels(paste: ["Paste"], permissionSheets: [.init(allow: "Allow Paste", deny: "Don’t Allow Paste")])
            }
            controller.pasteTiming = PasteTiming(menuAge: 0, pollInterval: 0, keyboardPause: 0)
        }

        func paste(focus: Bool = false, snapshot: UUID? = nil, expectedPID: Int32? = nil) async throws -> (AgentModeResult, SelectedHIDResponse) {
            let capture = try await capture()
            let row = try #require(capture.targets.first { $0.contains("|text-field|field|") || $0.contains("|text-field|Field|") })
            let response = await send(AgentModeRequest(kind: focus ? .focusAndType : .typeText, expectedPID: expectedPID,
                snapshotID: snapshot ?? capture.snapshotID, ref: String(row.prefix { $0 != "|" }), paste: true))
            return (try #require(response.agent), response)
        }

        func capture() async throws -> AgentModeCapture {
            try #require(await send(AgentModeRequest(kind: .describe)).agent?.data.capture)
        }

        func send(_ agent: AgentModeRequest) async -> SelectedHIDResponse {
            await controller.perform(SelectedHIDRequest(version: SelectedHIDRequest.version, requestID: UUID(),
                screenID: nil, screenUUID: nil, operation: .complete, token: nil, payload: .agent(agent)))
        }

        func openMenu() { menu = true }

        func maintain(retainingAgentSnapshot: Bool) async {}
        func rejectBusy(_ request: SelectedHIDRequest) -> SelectedHIDResponse { reply(request, "busy", 0) }

        func perform(_ request: SelectedHIDRequest, batchTap: (any AgentOwnedTapAdmission)?) async -> SelectedHIDResponse {
            if let keyboard = request.keyboard {
                guard keyboard.events.count == 2, case .down(101) = keyboard.events[0], case .up(101) = keyboard.events[1] else {
                    Issue.record("Not one press of the Menu key"); return reply(request, "failedBeforeInput", 0)
                }
                #expect(keyboard.fieldTarget.semanticID == (fieldGone ? "other" : "field") && (focused || otherFocused))
                inputs.append("menu")
                if lostReplyTo == "menu" { return lost(request) }
                value = valueOnMenu ?? value
                menu = menu || inputs.filter { $0 == "menu" }.count >= menuOpensOnPress
                if menuTakesFocus { focused = false }
                if sheetOnMenu { sheet = true }
                return reply(request, "enqueuedAndDrained", 2)
            }
            guard let ax = request.ax else { Issue.record("Unexpected request"); return reply(request, "failedBeforeInput", 0) }
            if ax.kind == .tap {
                let name: String
                switch ax.nativeTarget {
                case let .semantic(_, value, _)?: name = value
                case let .nativeObject(identity, _)?: name = identity.objectID == 50 ? "own Paste" : "Paste"
                case nil: Issue.record("Unexpected tap target"); return reply(request, "failedBeforeInput", 0)
                }
                if name == "own Paste" { ownPasteTaps += 1 }
                if name == "Paste", let changed = valueAtRefusedTap {
                    valueAtRefusedTap = nil
                    value = changed
                    var refused = reply(request, "failedBeforeInput", 0, error: "changed")
                    refused.agent = AgentModeResult(error: .screenChanged,
                        cache: AgentModeCacheState(status: "invalidated", reason: "screenChanged", requiresRefresh: true))
                    return refused
                }
                if name == "Paste" {
                    if focusLostAtTap { focused = false }
                    do {
                        _ = try batchTap?.validateOwnedSnapshot(roots: AXNodeFixture.decode([tree(1234)]),
                            nativeIdentityMetadata: .init(complete: true), context: .fixture(width: 390, height: 844),
                            pid: 1234, nativeTarget: AXNodeFixture.decode([tree(1234)])[0].children.first { $0.label == "Paste" && $0.nativeIdentity?.objectID != 50 }!)
                    } catch {
                        var refused = reply(request, "failedBeforeInput", 0, error: "refused")
                        refused.agent = AgentModeResult(error: error as? AgentModeFailure ?? .screenChanged,
                            cache: AgentModeCacheState(status: "invalidated", reason: nil, requiresRefresh: true))
                        return refused
                    }
                }
                if name == "Paste", onPaste == .refused {
                    var covered = SelectedAXResult(kind: .tap, expectedPID: ax.expectedPID)
                    covered.failure = .targetRejected
                    return reply(request, "failedBeforeInput", 0, ax: covered, error: "covered")
                }
                if name == "Paste" {
                    inputs.append("tap Paste")
                    readsAfterPaste = reads + 1
                    if lostReplyTo == "tap Paste" { return lost(request) }
                    menu = false
                    switch onPaste {
                    case .text: if fieldGone { other = (other ?? "") + "안녕" } else { value = (value ?? "") + "안녕" }
                    case .emptied: value = ""
                    case .sheet: sheet = true
                    case .nothing, .refused: break
                    case .otherField: other = "changed"
                    case .fieldGone: fieldGone = true
                    case .otherApp: otherApp = true
                    case .unreadable: unreadable = true
                    case .valueGone: valueGone = true
                    case .fieldReplaced: (fieldObject, value) = (12, "else")
                    }
                } else {
                    if otherFocusedAtRefusedTap, !otherFocused {
                        otherFocused = true
                        other = "other, focused"
                        var refused = reply(request, "failedBeforeInput", 0, error: "changed")
                        refused.agent = AgentModeResult(error: .screenChanged,
                            cache: AgentModeCacheState(status: "invalidated", reason: "screenChanged", requiresRefresh: true))
                        return refused
                    }
                    if otherTakesFocusAtTap { otherFocused = true }
                    do {
                        _ = try batchTap?.validateOwnedSnapshot(roots: AXNodeFixture.decode([tree(1234)]),
                            nativeIdentityMetadata: .init(complete: true), context: .fixture(width: 390, height: 844),
                            pid: 1234, nativeTarget: AXNodeFixture.decode([tree(1234)])[0].children.first { $0.label == "Field" }!)
                    } catch {
                        var refused = reply(request, "failedBeforeInput", 0, error: "refused")
                        refused.agent = AgentModeResult(error: error as? AgentModeFailure ?? .screenChanged,
                            cache: AgentModeCacheState(status: "invalidated", reason: nil, requiresRefresh: true))
                        return refused
                    }
                    inputs.append("tap Field")
                    readsAfterFocusTap = reads + 1
                    if fieldGoneOnFocusTap { fieldGone = true }
                    if otherTakesOver { (fieldGone, otherFocused) = (true, true) }
                    focused = takesFocus
                    value = valueOnFocus ?? value
                    if keyboardMovesScreen { offset = -60 }
                }
                return reply(request, "enqueuedAndDrained", 2)
            }
            currentTime += 0.5
            let front: Int32 = sheet || otherApp ? 77 : 1234
            if menu, menuReadsLate > 0 { menuReadsLate -= 1 }
            reads += 1
            if goneAfterPaste, reads > readsAfterPaste { fieldGone = true }
            if nextScreenAfterFocus, reads > readsAfterFocusTap { (fieldGone, otherFocused) = (true, true) }
            if otherHadFocusInSnapshot, reads == 2 { otherFocused = false }
            if fieldKeepsMoving { offset -= 1 }
            if unreadable { readsBeforeUnreadable -= 1 }
            let ready = !failedReads.contains(reads) && (!unreadable || readsBeforeUnreadable >= 0) && (ax.expectedPID == nil || ax.expectedPID == front)
            var result = SelectedAXResult(kind: .describe, expectedPID: front)
            result.acquisition = try? JSONDecoder().decode(SelectedAXAcquisition.self, from: Data("""
                {"outcome":"\(ready ? "ready" : "processChanged")","attempts":[{"index":1,"startUptime":0,"endUptime":1,\
                "rootPID":\(front),"outcome":"\(ready ? "ready" : "processChanged")"}],"phases":[]}
                """.utf8))
            if ready {
                result.roots = try? AXNodeFixture.decode([tree(front)])
                result.nativeIdentityMetadata = try? JSONDecoder().decode(FBSimulatorAXNativeIdentityMetadata.self,
                    from: Data(#"{"complete":true}"#.utf8))
                // The keyboard is still moving the screen on the first read after the focus tap.
                if offset < 0, offset > -120 { offset -= 20 }
            } else { result.failure = .acquisitionFailed }
            return reply(request, ready ? "ready" : "failedBeforeInput", 0, ax: result, error: ready ? nil : "processChanged")
        }

        private func tree(_ pid: Int32) -> AXNodeFixture {
            func node(_ object: UInt64, _ type: String, _ label: String, y: Double, id: String? = nil, value: String? = nil,
                      focused: Bool = false) -> AXNodeFixture {
                AXNodeFixture(type: type, identifier: id, label: label, value: value.map { .string($0) },
                    frame: .init(x: id == "field" && reads > fieldMovesRightAfterRead ? 250 : 20, y: y, width: 200, height: 44), pid: pid, focused: focused, enabled: true,
                    hidden: false, nativeObjectID: object)
            }
            var children: [AXNodeFixture] = []
            if sheet {
                children = [node(60, "Button", "Don’t Allow Paste", y: 300), node(61, "Button", "Allow Paste", y: 400)]
            } else if otherApp {
                children = [node(70, "TextField", "Field", y: 200, id: "field", value: "else")]
            } else {
                if !fieldGone {
                    children.append(node(fieldObject, "TextField", focused ? labelWhenFocused ?? "Field" : "Field", y: 200 + offset, id: "field",
                        value: valueGone || (valueMissingWithMenu && menu) ? nil : value, focused: focused))
                }
                if addsRowAfterPaste, inputs.contains("tap Paste") {
                    children.append(node(13, "TextField", "Field", y: 460, id: "field", value: ""))
                }
                if let other { children.append(node(11, "TextField", "Other", y: 500, id: "other", value: other, focused: otherFocused)) }
                if ownPaste, !ownPasteComesWithKeyboard || offset <= -120 { children.append(node(50, "Button", "Paste", y: 600 + offset)) }
                if menu, menuReadsLate == 0 {
                    children += [node(reads >= menuItemReplacedAtRead ? 22 : 20, "Button", "Paste", y: 260), node(21, "Button", "AutoFill", y: 320)]
                }
            }
            return AXNodeFixture(type: "Application", label: "Example", frame: .init(x: 0, y: 0, width: 390, height: 844),
                pid: pid, enabled: true, hidden: false, nativeObjectID: 1, children: children)
        }

        /// A key or touch whose reply was lost: not counted, but released afterwards.
        private func lost(_ request: SelectedHIDRequest) -> SelectedHIDResponse {
            var response = SelectedHIDResponse(version: SelectedHIDRequest.version, requestID: request.requestID, brokerID: brokerID,
                outcome: "failedNoReplay", token: nil, enqueuedEventCount: 0, cleanup: "releaseEnqueuedAndDrained",
                error: "lost", context: try? .fixture(width: 390, height: 844))
            response.agent = AgentModeResult(error: .screenChanged,
                cache: AgentModeCacheState(status: "invalidated", reason: "screenChanged", requiresRefresh: true))
            return response
        }

        private func reply(_ request: SelectedHIDRequest, _ outcome: String, _ events: Int,
                           ax: SelectedAXResult? = nil, error: String? = nil) -> SelectedHIDResponse {
            SelectedHIDResponse(version: SelectedHIDRequest.version, requestID: request.requestID, brokerID: brokerID,
                outcome: outcome, token: nil, enqueuedEventCount: events, cleanup: "notNeeded", error: error,
                context: try? .fixture(width: 390, height: 844, rotation: reads > turnsAfterRead ? 0 : 90), ax: ax)
        }
    }
}
