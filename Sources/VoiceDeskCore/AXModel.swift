import Foundation

/// Immutable attribute snapshot of one AX element. Tri-state (`Bool?`/`String?`) is preserved:
/// per Appendix A3, unknown / missing / unreadable attributes are NEVER coerced to `false` or `""`.
public struct AXNodeSnapshot: Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String?
    public let value: String?
    public let text: String?
    public let placeholder: String?
    public let enabled: Bool?
    public let editable: Bool?
    public let focused: Bool?
    public let selected: Bool?
    public let busy: Bool?
    public let isSensitive: Bool

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        value: String? = nil,
        text: String? = nil,
        placeholder: String? = nil,
        enabled: Bool? = nil,
        editable: Bool? = nil,
        focused: Bool? = nil,
        selected: Bool? = nil,
        busy: Bool? = nil,
        isSensitive: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.text = text ?? Self.computeText(role: role, title: title, value: value)
        self.placeholder = placeholder
        self.enabled = enabled
        self.editable = editable
        self.focused = focused
        self.selected = selected
        self.busy = busy
        self.isSensitive = isSensitive
    }

    /// Appendix A3: `text` comes from visible title or static text value.
    public static func computeText(role: String, title: String?, value: String?) -> String? {
        if role == "AXStaticText", let value, !value.isEmpty {
            return value
        }
        if let title, !title.isEmpty { return title }
        if role == "AXStaticText" { return value }
        return nil
    }

    public func boolAttribute(_ name: String) -> Bool? {
        switch name {
        case "enabled": return enabled
        case "editable": return editable
        case "focused": return focused
        case "selected": return selected
        case "busy": return busy
        default: return nil
        }
    }

    public func stringAttribute(_ name: String) -> String? {
        switch name {
        case "text": return text
        case "value": return value
        case "title": return title
        case "placeholder": return placeholder
        default: return nil
        }
    }

    /// Redacted short summary for `observe` items and ambiguity candidates (never full document dumps).
    public func summaryDictionary(ref: String? = nil, maxTextLength: Int = 120) -> [String: JSONValue] {
        var dict: [String: JSONValue] = ["role": .string(role)]
        if let ref { dict["ref"] = .string(ref) }
        if let subrole { dict["subrole"] = .string(subrole) }
        if let text { dict["text"] = .string(String(text.prefix(maxTextLength))) }
        if let placeholder { dict["placeholder"] = .string(String(placeholder.prefix(maxTextLength))) }
        if role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" {
            if let value { dict["value"] = .string(String(value.prefix(maxTextLength))) }
        }
        if let enabled { dict["enabled"] = .bool(enabled) }
        if let editable { dict["editable"] = .bool(editable) }
        return dict
    }
}

/// Bounded in-memory snapshot of a scope's AX tree. Handles identify exact AXUIElements for this scope.
public struct AXTreeNode: Sendable {
    public let handle: String
    public let snapshot: AXNodeSnapshot
    public let children: [AXTreeNode]

    public init(handle: String, snapshot: AXNodeSnapshot, children: [AXTreeNode] = []) {
        self.handle = handle
        self.snapshot = snapshot
        self.children = children
    }

    public func findNode(handle target: String) -> AXTreeNode? {
        if handle == target { return self }
        for child in children {
            if let found = child.findNode(handle: target) { return found }
        }
        return nil
    }

    public func flatten() -> [AXTreeNode] {
        var out: [AXTreeNode] = []
        out.reserveCapacity(64)
        appendFlattened(into: &out)
        return out
    }

    private func appendFlattened(into out: inout [AXTreeNode]) {
        out.append(self)
        for child in children {
            child.appendFlattened(into: &out)
        }
    }
}

public struct AXScanTree: Sendable {
    public let root: AXTreeNode
    public let isComplete: Bool

    public init(root: AXTreeNode, isComplete: Bool) {
        self.root = root
        self.isComplete = isComplete
    }
}

/// Exact-match selector evaluation (Appendix A3: all specified attributes exact-match and intersect).
public enum SelectorMatcher {
    public static func matches(snapshot: AXNodeSnapshot, selector: AXSelector) -> Bool {
        guard snapshot.role == selector.role else { return false }
        if let subrole = selector.subrole, snapshot.subrole != subrole { return false }
        if let placeholder = selector.placeholder, snapshot.placeholder != placeholder { return false }
        if let text = selector.text, snapshot.text != text { return false }
        if let editable = selector.editable, snapshot.editable != editable { return false }
        if let enabled = selector.enabled, snapshot.enabled != enabled { return false }
        return true
    }

    public static func filter(root: AXTreeNode, selector: AXSelector) -> [AXTreeNode] {
        var out: [AXTreeNode] = []
        collectMatches(node: root, selector: selector, into: &out)
        return out
    }

    private static func collectMatches(node: AXTreeNode, selector: AXSelector, into out: inout [AXTreeNode]) {
        if matches(snapshot: node.snapshot, selector: selector) {
            out.append(node)
        }
        for child in node.children {
            collectMatches(node: child, selector: selector, into: &out)
        }
    }

    /// Observe free-text query: matches case-insensitively against role, subrole, text, placeholder or exact handle.
    public static func matchesObserveQuery(snapshot: AXNodeSnapshot, ref: String, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty || q == "*" { return true }
        if ref.lowercased() == q { return true }
        if snapshot.role.lowercased().contains(q) { return true }
        if let sub = snapshot.subrole?.lowercased(), sub.contains(q) { return true }
        if let text = snapshot.text?.lowercased(), text.contains(q) { return true }
        if let ph = snapshot.placeholder?.lowercased(), ph.contains(q) { return true }
        return false
    }
}

public enum ConditionOutcome: Sendable, Equatable {
    case met
    case unmet
    case inconclusive(code: ExecutionErrorCode, reason: String)
}

/// Pure condition evaluator enforcing Appendix A3 rules for `exists`, uniqueness, tri-state and `equals_input`.
public enum ConditionEvaluator {
    public static func evaluate(
        matches: [AXNodeSnapshot],
        scanComplete: Bool,
        check: AttributeCheck,
        lastFillText: String?
    ) -> ConditionOutcome {
        if case .boolAttr(let name, let eq) = check, name == "exists" {
            if eq {
                return matches.isEmpty ? .unmet : .met
            }
            // Claiming nonexistence requires a complete, successful query with zero matches.
            if !matches.isEmpty { return .unmet }
            return scanComplete
                ? .met
                : .unmet
        }

        // All non-existence checks require a unique target.
        if matches.count > 1 {
            return .inconclusive(code: .ambiguous, reason: "condition requires a unique target but matched \(matches.count)")
        }
        if matches.isEmpty {
            return .unmet
        }
        let snap = matches[0]
        switch check {
        case .boolAttr(let name, let eq):
            guard let actual = snap.boolAttribute(name) else {
                // Unknown attribute never equals false or true.
                return .unmet
            }
            return actual == eq ? .met : .unmet

        case .stringAttr(let name, let eq):
            guard let actual = snap.stringAttribute(name) else {
                return .unmet
            }
            return actual == eq ? .met : .unmet

        case .valueEqualsInput:
            guard let expected = lastFillText else {
                return .inconclusive(code: .invalidPlan, reason: "equals_input requires a preceding verified fill input")
            }
            guard let actual = snap.value else { return .unmet }
            return actual == expected ? .met : .unmet
        }
    }
}
