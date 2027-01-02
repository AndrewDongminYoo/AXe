import Foundation
import Testing
@testable import AXe

/// Which button `axe type --paste` may tap. A wrong answer here taps something the user did not ask for.
@Suite("Type --paste")
struct PasteTextTests {
    private static let udid = "4A4D3F14-5E8B-4C5B-9D1E-4F2A5B6C7D8E"
    private let labels = PasteLabels(
        paste: ["Paste", "Einsetzen"],
        permissionSheets: [.init(allow: "Allow Paste", deny: "Don’t Allow Paste"),
                           .init(allow: "Einsetzen erlauben", deny: "Einsetzen nicht erlauben")])

    private func button(_ label: String, x: Double = 144, y: Double = 270, id: String? = nil) -> String {
        let identifier = id.map { #","AXUniqueId":"\#($0)""# } ?? ""
        return #"{"type":"Button","AXLabel":"\#(label)","frame":{"x":\#(x),"y":\#(y),"width":234,"height":77}\#(identifier)}"#
    }

    private func screen(_ elements: String...) throws -> PasteScreen {
        let tree = #"[{"type":"Application","children":[\#(elements.joined(separator: ","))]}]"#
        return PasteScreen(roots: try JSONDecoder().decode([AccessibilityElement].self, from: Data(tree.utf8)))
    }

    @Test("The edit menu's Paste is found in any language the runtime ships", arguments: ["Paste", "Einsetzen"])
    func menuItem(label: String) throws {
        let target = try screen(button("AutoFill", y: 358), button(label)).menuPaste(labels, notIn: screen())
        #expect(target?.point.x == 261 && target?.point.y == 308.5)
    }

    @Test("A Paste button that was there before the menu is never the target")
    func alreadyOnScreen() throws {
        let own = button("Paste", x: 20, y: 100)
        #expect(try screen(own).menuPaste(labels, notIn: screen(own)) == nil)
        #expect(try screen(own, button("Paste")).menuPaste(labels, notIn: screen(own))?.place[0] == 144)
    }

    @Test("An iPad keyboard bar's Paste button is never the target, even when it appears with the menu")
    func keyboardBar() throws {
        let bar = button("Paste", x: 120, y: 849, id: "assistantPaste:forEvent:")
        #expect(try screen(bar).menuPaste(labels, notIn: screen()) == nil)
        #expect(try screen(bar, button("Paste")).menuPaste(labels, notIn: screen())?.place[0] == 144)
    }

    @Test("Other buttons, Allow above all, are never the target",
          arguments: ["Allow", "OK", "Allow Paste", "Don’t Allow Paste", "Paste and Match Style", "paste"])
    func otherButtons(label: String) throws {
        #expect(try screen(button(label)).menuPaste(labels, notIn: screen()) == nil)
    }

    @Test("In an agent's read a moved button is known by its native object, and hidden and keyboard-bar buttons do not count")
    func agentRead() throws {
        func button(_ object: UInt64, y: Double, id: String? = nil, hidden: Bool = false) -> AXNodeFixture {
            AXNodeFixture(type: "Button", identifier: id, label: "Paste", frame: .init(x: 20, y: y, width: 90, height: 40),
                pid: 9, enabled: true, hidden: hidden, nativeObjectID: object)
        }
        func screen(_ children: AXNodeFixture...) throws -> PasteScreen {
            let root = AXNodeFixture(type: "Application", label: "App", frame: .init(x: 0, y: 0, width: 390, height: 844),
                pid: 9, enabled: true, hidden: false, nativeObjectID: 1, children: children)
            return PasteScreen(snapshot: try AgentModeSnapshot(roots: AXNodeFixture.decode([root]),
                nativeIdentityMetadata: .init(complete: true), context: .fixture(width: 390, height: 844)))
        }
        let own = button(2, y: 600), moved = button(2, y: 400), menu = button(3, y: 200)
        #expect(try screen(moved).menuPaste(labels, notIn: screen(own)) == nil)
        #expect(try screen(moved, menu).menuPaste(labels, notIn: screen(own))?.index == 2)
        #expect(try screen(menu).menuPaste(labels, notIn: screen())?.index == 1)
        // The same number of buttons as before is not a menu, whatever object and place the one has.
        #expect(try screen(menu).menuPaste(labels, notIn: screen(own)) == nil)
        #expect(try screen(button(4, y: 800, id: "assistantPaste:forEvent:")).menuPaste(labels, notIn: screen()) == nil)
        #expect(try screen(button(5, y: 300, hidden: true)).menuPaste(labels, notIn: screen()) == nil)
    }

    @Test("Two new Paste buttons are refused")
    func twoButtons() throws {
        #expect(throws: CLIError.self) {
            try screen(button("Paste"), button("Paste", y: 500)).menuPaste(labels, notIn: screen())
        }
    }

    @Test("Only iOS's paste permission sheet, with both its buttons, stops a paste")
    func permissionSheet() throws {
        let sheet = try screen(button("Einsetzen nicht erlauben"), button("Einsetzen erlauben", y: 400))
        #expect { try sheet.requireNoPermissionSheet(labels) } throws: {
            ($0 as? CLIOutputFailure)?.code == "pastePermissionRequired"
        }
        try screen(button("Allow"), button("Don’t Allow")).requireNoPermissionSheet(labels)
        try screen(button("Allow Paste")).requireNoPermissionSheet(labels)
    }

    @Test("The names come from the runtime's own string tables")
    func runtimeNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paste-labels-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (framework, language, strings) in [
            ("UIKitCore", "ko", ["Paste": "붙여넣기", "Copy": "복사하기"]),
            ("DragUI", "ko", ["PASTE_AUTHORIZATION_BUTTON_ALLOW": "허용", "PASTE_AUTHORIZATION_BUTTON_DENY": "안 함"]),
            ("DragUI", "xx", ["PASTE_AUTHORIZATION_BUTTON_ALLOW": "only half"]),
        ] {
            let folder = root.appendingPathComponent("System/Library/PrivateFrameworks/\(framework).framework/\(language).lproj")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: strings, format: .binary, options: 0)
                .write(to: folder.appendingPathComponent("Localizable.strings"))
        }
        let read = PasteLabels(runtimeRoot: root)
        #expect(read.paste == ["붙여넣기"])
        #expect(read.permissionSheets == [.init(allow: "허용", deny: "안 함")])
    }

    @Test("--paste refuses layout and selected-screen options", arguments: [
        ["--layout", "us"],
        ["--input-mode", "selected"],
    ])
    func refusedOptions(options: [String]) {
        #expect {
            _ = try Type.parse(["안녕", "--paste", "--udid", Self.udid] + options)
        } throws: { Type.message(for: $0).contains("--paste cannot be combined") }
    }

    @Test("--paste is refused in a batch step and on a physical device, and takes 1 to 65536 bytes")
    func refusedPlaces() throws {
        let command = try Type.parse(["안녕", "--paste", "--udid", Self.udid])
        #expect(throws: (any Error).self) { try command.requireNoPasteInBatch() }
        #expect { try command.validateOnDevice(inBatch: false) } throws: {
            ($0 as? CLIOutputFailure)?.code == "unsupportedOnDevice"
        }
        try Type.parse(["a", "--udid", Self.udid]).requireNoPasteInBatch()
    }

    @Test("A paste takes 1 to 65536 bytes", arguments: [(0, false), (1, true), (65_536, true), (65_537, false)])
    @MainActor func bounds(count: Int, accepted: Bool) {
        #expect(((try? SimulatorClipboard.requireBounds(Data(repeating: 65, count: count))) != nil) == accepted)
    }
}
