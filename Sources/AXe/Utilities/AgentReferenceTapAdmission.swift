import Foundation
import FBSimulatorControl

/// Checks the owned native tree of one AX tap operation against a published table.
/// The operation's own read is the fresh screen evidence; no separate pre-description
/// is compared with it. Native temporal target, point, PID and live-context validation
/// before the first event are unchanged.
protocol AgentOwnedTapAdmission: Sendable {
    var requiresNativeIdentity: Bool { get }
    func validateContext(_ context: SelectedHIDContext, pid: Int32) throws
    func validateOwnedSnapshot(roots: [FBSimulatorAXNode], nativeIdentityMetadata: FBSimulatorAXNativeIdentityMetadata?,
                               context: SelectedHIDContext, pid: Int32,
                               nativeTarget: FBSimulatorAXNode) throws -> AgentModeAdmission
}

/// The field that holds the keyboard's focus, and the native object it was, when the tree told.
struct AgentFocusedField: Sendable {
    let target: SelectedNativeTarget
    let object: FBSimulatorAXNativeIdentity?

    /// The field on a later screen. Once its object is known it is found by that, also when another
    /// field has come to share its ID, and a tree that does not name the object is no evidence of it.
    func find(in snapshot: AgentModeSnapshot) -> FBSimulatorAXNode? {
        if let object {
            let same = snapshot.nodes.filter { $0.nativeIdentity == object }
            if same.count == 1 { return same[0] }
        }
        guard let node = try? snapshot.match(target: target), object == nil || node.nativeIdentity == object else { return nil }
        return node
    }
}

/// What a step of `type --paste` also needs of the focus on the tree that admits its tap. The
/// fingerprint does not hold focus, so a tap is not refused when focus alone has changed.
enum AgentTapFocus: Sendable {
    /// As on the published table, so that a field focused after the tap was focused by it.
    case unchanged
    /// On this field: the edit menu's Paste acts on whichever field has focus.
    case on(AgentFocusedField)
}

/// One `tap --agent --snapshot-id --ref`. The owned tree must have the published table's
/// exact native fingerprint, the same as the former pre-description had to; the target
/// and its execution authority are resolved on that owned tree before input.
struct AgentReferenceTapAdmission: AgentOwnedTapAdmission {
    private let published: AgentModeSnapshot
    private let context: SelectedHIDContext
    private let expectedPID: Int32
    private let ref: String
    private let original: FBSimulatorAXNode
    private let reference: SelectedNativeTarget
    private let execution: SelectedNativeTarget
    private let upgradesPhysicalButton: Bool
    private let tapStyle: SelectedTapStyle?
    private let preDelay: Double
    private let postDelay: Double
    private let focus: AgentTapFocus?

    init(published: AgentModeSnapshot, context: SelectedHIDContext, pid: Int32, mode: AgentModeRequest,
         focus: AgentTapFocus? = nil) throws {
        try mode.validate()
        guard mode.kind == .tap, let ref = mode.ref, mode.point == nil, mode.selectorKind == nil,
              mode.tapSelector == nil, pid > 0 else {
            throw AgentModeFailure("invalidReference", "An owned reference tap requires one published reference.")
        }
        self.published = published
        self.context = context
        expectedPID = pid
        self.ref = ref
        original = try published.node(ref: ref, requiredAction: .tap)
        reference = try published.target(ref: ref)
        // The same resolution the pre-description applied to its fresh tree, now on the table.
        upgradesPhysicalButton = (mode.tapStyle == nil || mode.tapStyle == .physical) && original.type == "Button"
        execution = try Self.executionTarget(in: published, reference: reference, node: original,
            context: context, upgrade: upgradesPhysicalButton)
        tapStyle = mode.tapStyle
        preDelay = mode.preDelay
        postDelay = mode.postDelay
        self.focus = focus
    }

    var requiresNativeIdentity: Bool {
        if case let .on(field)? = focus, field.object != nil { return true }
        return execution.nativeIdentity != nil
    }

    func request(requestID: UUID) throws -> SelectedHIDRequest {
        guard let uuid = UUID(uuidString: context.screenUUID) else {
            throw AgentModeFailure.missingContext
        }
        let ax = SelectedAXRequest(kind: .tap, expectedPID: expectedPID, endpoint: nil,
            selectorKind: nil, selectorValue: nil, preDelay: preDelay, postDelay: postDelay,
            elementType: original.type, tapStyle: tapStyle, nativeTarget: execution)
        let request = SelectedHIDRequest(version: SelectedHIDRequest.version, requestID: requestID,
            screenID: context.screenID, screenUUID: uuid, operation: .complete, token: nil, payload: .ax(ax))
        try request.validate()
        return request
    }

    func validateContext(_ context: SelectedHIDContext, pid: Int32) throws {
        _ = try AgentModePIDPolicy.verifiedPID(pid, expected: expectedPID)
        guard self.context == context else {
            throw AgentModeFailure("contextChanged", "The app or display changed after this snapshot was taken, so nothing was sent. \(AgentModeFailure.actFromCapture)")
        }
    }

    func validateOwnedSnapshot(roots: [FBSimulatorAXNode], nativeIdentityMetadata: FBSimulatorAXNativeIdentityMetadata?,
                               context: SelectedHIDContext, pid: Int32,
                               nativeTarget: FBSimulatorAXNode) throws -> AgentModeAdmission {
        try validateContext(context, pid: pid)
        let fresh = try AgentModeSnapshot(roots: roots, nativeIdentityMetadata: nativeIdentityMetadata, context: context)
        guard fresh.visibleFingerprint == published.visibleFingerprint else {
            throw AgentModeFailure.screenChanged
        }
        switch focus {
        case nil: break
        case .unchanged?:
            guard fresh.nodes.map({ $0.focused == true }) == published.nodes.map({ $0.focused == true }) else {
                throw AgentModeFailure.screenChanged
            }
        case let .on(field)?:
            guard field.find(in: fresh)?.focused == true else {
                throw AgentModeFailure("targetChanged", "The field lost the keyboard's focus, so nothing was sent. \(AgentModeFailure.actFromCapture)")
            }
        }
        try published.validateProtectedReference(ref, in: fresh)
        let current = try fresh.match(target: reference)
        try AgentModeTarget(original, nativeTarget: reference).validate(current)
        let currentExecution = try Self.executionTarget(in: fresh, reference: reference, node: current,
            context: context, upgrade: upgradesPhysicalButton)
        guard currentExecution == execution else {
            throw AgentModeFailure("targetChanged", "Your target changed or moved after this snapshot was taken, so nothing was sent. \(AgentModeFailure.actFromCapture)")
        }
        let target = try AgentModeTarget(current, nativeTarget: execution)
        try target.validate(nativeTarget)
        var admission = AgentModeAdmission(context: context, expectedPID: pid,
            visibleFingerprint: fresh.visibleFingerprint,
            target: target, nativeTarget: execution)
        if case let .semantic(kind, value, _) = execution {
            admission.selectorKind = kind
            admission.selectorValue = value
        }
        return admission
    }

    private static func executionTarget(in snapshot: AgentModeSnapshot, reference: SelectedNativeTarget,
                                        node: FBSimulatorAXNode, context: SelectedHIDContext,
                                        upgrade: Bool) throws -> SelectedNativeTarget {
        guard upgrade else { return reference }
        return try snapshot.physicalButtonExecutionTarget(reference: reference, node: node, context: context)
    }
}
