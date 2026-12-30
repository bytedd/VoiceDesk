import Foundation

public struct AXSelector: Sendable, Equatable, Codable {
    public let role: String
    public let subrole: String?
    public let within: String?
    public let text: String?
    public let placeholder: String?
    public let editable: Bool?
    public let enabled: Bool?

    public init(
        role: String,
        subrole: String? = nil,
        within: String? = nil,
        text: String? = nil,
        placeholder: String? = nil,
        editable: Bool? = nil,
        enabled: Bool? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.within = within
        self.text = text
        self.placeholder = placeholder
        self.editable = editable
        self.enabled = enabled
    }
}

public enum CheckTarget: Sendable, Equatable {
    case lastAction
    case selector(AXSelector)
}

public enum AttributeCheck: Sendable, Equatable {
    case boolAttr(name: String, eq: Bool)
    case stringAttr(name: String, eq: String)
    case valueEqualsInput
}

public enum ActStep: Sendable, Equatable {
    case find(AXSelector)
    case findVisual(vref: String)
    case assertUnique
    case doOpen
    case doClick(clickType: ClickType)
    case doFill(text: String, replace: Bool)
    case doScroll(direction: ScrollDirection, amount: ScrollAmount)
    case doSubmit(intent: SubmitIntent)
    case awaitCondition(target: CheckTarget, check: AttributeCheck, timeoutMs: Int)
    case verifyCondition(target: CheckTarget, check: AttributeCheck, timeoutMs: Int)
}

public struct ValidatedActPlan: Sendable, Equatable {
    public let scope: String
    public let rev: Int
    public let steps: [ActStep]
}

public struct PlanValidationError: Error, Sendable, Equatable {
    public let code: ExecutionErrorCode
    public let stepIndex: Int?
    public let reason: String

    public init(code: ExecutionErrorCode = .invalidPlan, stepIndex: Int? = nil, reason: String) {
        self.code = code
        self.stepIndex = stepIndex
        self.reason = reason
    }
}

/// Validates complete `act` plans before any step is dispatched (Appendix A2, A3, A4, v0.5).
public enum PlanValidator {
    private static let boolAttributes: Set<String> = [
        "exists", "enabled", "editable", "focused", "selected", "busy"
    ]
    private static let stringAttributes: Set<String> = [
        "text", "value", "title", "placeholder"
    ]

    public static func isValidAXRole(_ value: String) -> Bool {
        guard value.hasPrefix("AX"), value.utf8.count >= 3, value.utf8.count <= 66 else {
            return false
        }
        let suffix = value.dropFirst(2)
        guard let first = suffix.first, first.isASCII && first.isLetter else {
            return false
        }
        for ch in suffix.dropFirst() {
            if !(ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")) {
                return false
            }
        }
        return true
    }

    public static func validateActArguments(_ root: JSONValue) -> Result<ValidatedActPlan, PlanValidationError> {
        guard let obj = root.objectValue else {
            return .failure(PlanValidationError(reason: "act payload must be a JSON object"))
        }
        let allowedRootKeys: Set<String> = ["scope", "rev", "steps"]
        for key in obj.keys where !allowedRootKeys.contains(key) {
            return .failure(PlanValidationError(reason: "unexpected root property '\(key)'"))
        }
        guard let scope = obj["scope"]?.stringValue, !scope.isEmpty, scope.count <= 64 else {
            return .failure(PlanValidationError(reason: "scope must be a non-empty string up to 64 chars"))
        }
        guard let rev = obj["rev"]?.intValue, rev >= 1 else {
            return .failure(PlanValidationError(reason: "rev must be an integer >= 1"))
        }
        guard let rawSteps = obj["steps"]?.arrayValue, !rawSteps.isEmpty, rawSteps.count <= 24 else {
            return .failure(PlanValidationError(reason: "steps must contain 1..24 items"))
        }

        var parsedSteps: [ActStep] = []
        parsedSteps.reserveCapacity(rawSteps.count)

        for (idx, rawStep) in rawSteps.enumerated() {
            let stepNo = idx + 1
            switch parseStep(rawStep, stepNo: stepNo) {
            case .success(let step):
                parsedSteps.append(step)
            case .failure(let err):
                return .failure(err)
            }
        }

        // Runtime structural & A3/A4 plan-acceptance invariants:
        // 1. Cannot end with an unverified bare `do` step (except scroll which still benefits from await/verify; v0.5 forbids bare `do` at end).
        if let last = parsedSteps.last {
            switch last {
            case .doOpen, .doClick, .doFill, .doScroll, .doSubmit:
                return .failure(PlanValidationError(
                    stepIndex: parsedSteps.count,
                    reason: "plan cannot end with an unverified bare 'do' step"
                ))
            default:
                break
            }
        }

        enum PendingFindTarget: Equatable {
            case ax(AXSelector)
            case visual(String)
        }

        // Track sequential state across the plan:
        var currentFoundTarget: PendingFindTarget?
        var uniqueBindingAvailable = false
        var hasPriorAction = false
        var lastActionAXSelector: AXSelector?
        var lastFillRecord: (selector: AXSelector, text: String, verified: Bool)?
        var pendingFillNeedsVerify = false
        var pendingSearchSubmitIndex: Int?
        var pendingSearchSubmitQuery: String?
        var searchSubmitHasPostCheck = false

        for (idx, step) in parsedSteps.enumerated() {
            let stepNo = idx + 1

            switch step {
            case .find(let selector):
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "fill must be verified before locating the next element"
                    ))
                }
                currentFoundTarget = .ax(selector)
                uniqueBindingAvailable = false

            case .findVisual(let vref):
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "fill must be verified before locating a visual target"
                    ))
                }
                currentFoundTarget = .visual(vref)
                uniqueBindingAvailable = false

            case .assertUnique:
                guard currentFoundTarget != nil else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "assert_unique must follow a find or find_visual step"
                    ))
                }
                guard idx >= 1 else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "assert_unique must immediately follow find or find_visual"
                    ))
                }
                switch parsedSteps[idx - 1] {
                case .find, .findVisual:
                    break
                default:
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "assert_unique must immediately follow find or find_visual"
                    ))
                }
                uniqueBindingAvailable = true

            case .doOpen:
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "previous fill must be verified before another action"
                    ))
                }
                guard uniqueBindingAvailable,
                      case .ax(let boundSelector) = currentFoundTarget,
                      idx >= 2,
                      case .assertUnique = parsedSteps[idx - 1],
                      case .find = parsedSteps[idx - 2] else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(open) must immediately follow find -> assert_unique"
                    ))
                }
                uniqueBindingAvailable = false
                currentFoundTarget = nil
                hasPriorAction = true
                lastActionAXSelector = boundSelector

            case .doClick:
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "previous fill must be verified before do(click)"
                    ))
                }
                guard uniqueBindingAvailable,
                      let boundTarget = currentFoundTarget,
                      idx >= 2,
                      case .assertUnique = parsedSteps[idx - 1] else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(click) must immediately follow find/find_visual -> assert_unique"
                    ))
                }
                switch parsedSteps[idx - 2] {
                case .find, .findVisual: break
                default:
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(click) must immediately follow find/find_visual -> assert_unique"
                    ))
                }
                uniqueBindingAvailable = false
                currentFoundTarget = nil
                hasPriorAction = true
                if case .ax(let sel) = boundTarget {
                    lastActionAXSelector = sel
                } else {
                    lastActionAXSelector = nil
                }

            case .doFill(let text, _):
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "previous fill must be verified before another fill"
                    ))
                }
                guard uniqueBindingAvailable,
                      case .ax(let boundSelector) = currentFoundTarget,
                      idx >= 2,
                      case .assertUnique = parsedSteps[idx - 1],
                      case .find = parsedSteps[idx - 2] else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(fill) must immediately follow find -> assert_unique"
                    ))
                }
                uniqueBindingAvailable = false
                currentFoundTarget = nil
                hasPriorAction = true
                lastActionAXSelector = boundSelector
                lastFillRecord = (selector: boundSelector, text: text, verified: false)
                pendingFillNeedsVerify = true

            case .doScroll:
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "previous fill must be verified before do(scroll)"
                    ))
                }
                // Container-level scroll does NOT require prior find -> assert_unique,
                // though it may optionally consume a bound container if immediately preceded by find -> assert_unique.
                if uniqueBindingAvailable {
                    uniqueBindingAvailable = false
                    if case .ax(let sel) = currentFoundTarget {
                        lastActionAXSelector = sel
                    }
                    currentFoundTarget = nil
                }
                hasPriorAction = true

            case .doSubmit(let intent):
                if pendingFillNeedsVerify {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "fill must be verified before submit"
                    ))
                }
                guard uniqueBindingAvailable,
                      let boundTarget = currentFoundTarget,
                      idx >= 2,
                      case .assertUnique = parsedSteps[idx - 1] else {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(submit) must immediately follow a fresh find/find_visual -> assert_unique"
                    ))
                }
                switch parsedSteps[idx - 2] {
                case .find, .findVisual: break
                default:
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "do(submit) must immediately follow a fresh find/find_visual -> assert_unique"
                    ))
                }

                if intent == .search {
                    // A4 Plan Acceptance check for search: same AX search field must have been filled and verified earlier in this same plan!
                    guard case .ax(let boundSelector) = boundTarget,
                          let filled = lastFillRecord,
                          filled.verified,
                          filled.selector == boundSelector else {
                        return .failure(PlanValidationError(
                            stepIndex: stepNo,
                            reason: "A4 violation: submit(search) requires prior fill -> verify on the exact same search selector within this plan"
                        ))
                    }
                    lastActionAXSelector = boundSelector
                    pendingSearchSubmitIndex = stepNo
                    pendingSearchSubmitQuery = filled.text
                    searchSubmitHasPostCheck = false
                } else {
                    // Phase 2 high-risk intents (`send`, `form_submit`, `delete`, `confirm`) target a button/control directly.
                    if case .ax(let boundSelector) = boundTarget {
                        lastActionAXSelector = boundSelector
                    } else {
                        lastActionAXSelector = nil
                    }
                }
                uniqueBindingAvailable = false
                currentFoundTarget = nil
                hasPriorAction = true

            case .awaitCondition(let target, let check, _),
                 .verifyCondition(let target, let check, _):
                let isVerify: Bool
                if case .verifyCondition = step { isVerify = true } else { isVerify = false }

                if case .lastAction = target, !hasPriorAction {
                    return .failure(PlanValidationError(
                        stepIndex: stepNo,
                        reason: "target='last_action' requires a preceding do action"
                    ))
                }

                if case .valueEqualsInput = check {
                    guard lastFillRecord != nil else {
                        return .failure(PlanValidationError(
                            stepIndex: stepNo,
                            reason: "equals_input=true is only valid after a fill step"
                        ))
                    }
                    let matchesFillTarget: Bool
                    switch target {
                    case .lastAction:
                        matchesFillTarget = (lastActionAXSelector == lastFillRecord?.selector)
                    case .selector(let sel):
                        matchesFillTarget = (sel == lastFillRecord?.selector)
                    }
                    guard isVerify && matchesFillTarget else {
                        return .failure(PlanValidationError(
                            stepIndex: stepNo,
                            reason: "equals_input=true must verify the most recently filled target"
                        ))
                    }
                    if var rec = lastFillRecord {
                        rec.verified = true
                        lastFillRecord = rec
                    }
                    pendingFillNeedsVerify = false
                } else if isVerify, pendingFillNeedsVerify, let rec = lastFillRecord {
                    if case .stringAttr(let attrName, let eqText) = check,
                       attrName == "value",
                       eqText == rec.text {
                        let matchesFillTarget: Bool
                        switch target {
                        case .lastAction: matchesFillTarget = (lastActionAXSelector == rec.selector)
                        case .selector(let sel): matchesFillTarget = (sel == rec.selector)
                        }
                        if matchesFillTarget {
                            lastFillRecord = (selector: rec.selector, text: rec.text, verified: true)
                            pendingFillNeedsVerify = false
                        }
                    }
                }

                // A4: After `submit(search)`, there must be a condition verifying results correlated with this round's query.
                if pendingSearchSubmitIndex != nil, let query = pendingSearchSubmitQuery {
                    if checkCorrelatesWithQuery(target: target, check: check, query: query) {
                        searchSubmitHasPostCheck = true
                    }
                }
            }
        }

        if pendingFillNeedsVerify {
            return .failure(PlanValidationError(
                stepIndex: parsedSteps.count,
                reason: "every fill step must be followed by a value verification step"
            ))
        }

        if let submitStep = pendingSearchSubmitIndex, !searchSubmitHasPostCheck {
            return .failure(PlanValidationError(
                stepIndex: submitStep,
                reason: "A4 violation: submit(search) must be followed by a result await/verify condition correlated with the submitted query"
            ))
        }

        return .success(ValidatedActPlan(scope: scope, rev: rev, steps: parsedSteps))
    }

    private static func checkCorrelatesWithQuery(target: CheckTarget, check: AttributeCheck, query: String) -> Bool {
        if case .selector(let sel) = target {
            if let text = sel.text, text.contains(query) { return true }
            if let placeholder = sel.placeholder, placeholder.contains(query) { return true }
        }
        if case .stringAttr(_, let eqVal) = check, eqVal.contains(query) {
            return true
        }
        return false
    }

    private static func parseStep(_ raw: JSONValue, stepNo: Int) -> Result<ActStep, PlanValidationError> {
        guard let obj = raw.objectValue, let op = obj["op"]?.stringValue else {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "step must be an object with string 'op'"))
        }

        switch op {
        case "find":
            let allowed: Set<String> = ["op", "where"]
            for k in obj.keys where !allowed.contains(k) {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in find"))
            }
            guard let whereVal = obj["where"] else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "find requires 'where'"))
            }
            switch parseSelector(whereVal, stepNo: stepNo) {
            case .success(let sel): return .success(.find(sel))
            case .failure(let err): return .failure(err)
            }

        case "find_visual":
            let allowed: Set<String> = ["op", "vref"]
            for k in obj.keys where !allowed.contains(k) {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in find_visual"))
            }
            guard let vref = obj["vref"]?.stringValue, !vref.isEmpty, vref.count <= 64 else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "find_visual requires non-empty string 'vref' (1..64 chars)"))
            }
            return .success(.findVisual(vref: vref))

        case "assert_unique":
            if obj.count != 1 {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "assert_unique takes no extra fields"))
            }
            return .success(.assertUnique)

        case "do":
            guard let action = obj["action"]?.stringValue else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "do requires string 'action'"))
            }
            switch action {
            case "open":
                let allowed: Set<String> = ["op", "action"]
                for k in obj.keys where !allowed.contains(k) {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in do(open)"))
                }
                return .success(.doOpen)

            case "click":
                let allowed: Set<String> = ["op", "action", "click_type"]
                for k in obj.keys where !allowed.contains(k) {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in do(click)"))
                }
                let clickType: ClickType
                if let rawType = obj["click_type"] {
                    guard let typeStr = rawType.stringValue, let parsed = ClickType(rawValue: typeStr) else {
                        return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(click) click_type must be single|double|right"))
                    }
                    clickType = parsed
                } else {
                    clickType = .single
                }
                return .success(.doClick(clickType: clickType))

            case "fill":
                let allowed: Set<String> = ["op", "action", "text", "replace"]
                for k in obj.keys where !allowed.contains(k) {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in do(fill)"))
                }
                guard let text = obj["text"]?.stringValue, !text.isEmpty, text.count <= 2000 else {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(fill) requires text (1..2000 chars)"))
                }
                let replace: Bool
                if let rawReplace = obj["replace"] {
                    guard let flag = rawReplace.boolValue else {
                        return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(fill) replace must be a boolean"))
                    }
                    replace = flag
                } else {
                    replace = false
                }
                return .success(.doFill(text: text, replace: replace))

            case "scroll":
                let allowed: Set<String> = ["op", "action", "direction", "amount"]
                for k in obj.keys where !allowed.contains(k) {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in do(scroll)"))
                }
                guard let dirStr = obj["direction"]?.stringValue,
                      let dir = ScrollDirection(rawValue: dirStr) else {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(scroll) requires direction in up|down|left|right"))
                }
                let amount: ScrollAmount
                if let rawAmt = obj["amount"] {
                    guard let amtStr = rawAmt.stringValue, let parsed = ScrollAmount(rawValue: amtStr) else {
                        return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(scroll) amount must be small|half|page"))
                    }
                    amount = parsed
                } else {
                    amount = .half
                }
                return .success(.doScroll(direction: dir, amount: amount))

            case "submit":
                let allowed: Set<String> = ["op", "action", "intent"]
                for k in obj.keys where !allowed.contains(k) {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in do(submit)"))
                }
                guard let intentStr = obj["intent"]?.stringValue,
                      let intent = SubmitIntent(rawValue: intentStr) else {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "do(submit) requires intent in search|send|form_submit|delete|confirm"))
                }
                return .success(.doSubmit(intent: intent))

            default:
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "unsupported do action '\(action)'"))
            }

        case "await", "verify":
            let allowed: Set<String> = ["op", "target", "check", "timeout_ms"]
            for k in obj.keys where !allowed.contains(k) {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in \(op)"))
            }
            guard let rawTarget = obj["target"], let rawCheck = obj["check"] else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "\(op) requires 'target' and 'check'"))
            }
            let timeoutMs: Int
            if let rawTimeout = obj["timeout_ms"] {
                guard let t = rawTimeout.intValue, t >= 50, t <= 5000 else {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "timeout_ms must be integer in 50..5000"))
                }
                timeoutMs = t
            } else {
                timeoutMs = 1500
            }

            let target: CheckTarget
            if let str = rawTarget.stringValue {
                guard str == "last_action" else {
                    return .failure(PlanValidationError(stepIndex: stepNo, reason: "invalid target string '\(str)'"))
                }
                target = .lastAction
            } else {
                switch parseSelector(rawTarget, stepNo: stepNo) {
                case .success(let sel): target = .selector(sel)
                case .failure(let err): return .failure(err)
                }
            }

            let check: AttributeCheck
            switch parseCheck(rawCheck, stepNo: stepNo) {
            case .success(let c): check = c
            case .failure(let err): return .failure(err)
            }

            return op == "await"
                ? .success(.awaitCondition(target: target, check: check, timeoutMs: timeoutMs))
                : .success(.verifyCondition(target: target, check: check, timeoutMs: timeoutMs))

        default:
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "unsupported step op '\(op)'"))
        }
    }

    public static func parseStandaloneSelector(_ raw: JSONValue) -> Result<AXSelector, PlanValidationError> {
        parseSelector(raw, stepNo: 1)
    }

    private static func parseSelector(_ raw: JSONValue, stepNo: Int) -> Result<AXSelector, PlanValidationError> {
        guard let obj = raw.objectValue else {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector must be an object"))
        }
        let allowed: Set<String> = ["role", "subrole", "within", "text", "placeholder", "editable", "enabled"]
        for k in obj.keys where !allowed.contains(k) {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected selector key '\(k)'"))
        }
        guard let role = obj["role"]?.stringValue, isValidAXRole(role) else {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.role must match ^AX[A-Za-z][A-Za-z0-9_]{0,63}$"))
        }
        var subrole: String?
        if let rawSub = obj["subrole"] {
            guard let s = rawSub.stringValue, isValidAXRole(s) else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.subrole must match ^AX[A-Za-z][A-Za-z0-9_]{0,63}$"))
            }
            subrole = s
        }
        var within: String?
        if let rawWithin = obj["within"] {
            guard let w = rawWithin.stringValue, !w.isEmpty, w.count <= 64 else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.within must be 1..64 chars"))
            }
            within = w
        }
        var text: String?
        if let rawText = obj["text"] {
            guard let t = rawText.stringValue, !t.isEmpty, t.count <= 160 else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.text must be 1..160 chars"))
            }
            text = t
        }
        var placeholder: String?
        if let rawPh = obj["placeholder"] {
            guard let p = rawPh.stringValue, !p.isEmpty, p.count <= 160 else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.placeholder must be 1..160 chars"))
            }
            placeholder = p
        }
        var editable: Bool?
        if let rawEd = obj["editable"] {
            guard let b = rawEd.boolValue else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.editable must be boolean"))
            }
            editable = b
        }
        var enabled: Bool?
        if let rawEn = obj["enabled"] {
            guard let b = rawEn.boolValue else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "selector.enabled must be boolean"))
            }
            enabled = b
        }
        return .success(AXSelector(
            role: role,
            subrole: subrole,
            within: within,
            text: text,
            placeholder: placeholder,
            editable: editable,
            enabled: enabled
        ))
    }

    private static func parseCheck(_ raw: JSONValue, stepNo: Int) -> Result<AttributeCheck, PlanValidationError> {
        guard let obj = raw.objectValue, let attr = obj["attr"]?.stringValue else {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "check must be an object with string 'attr'"))
        }
        if obj.keys.contains("equals_input") {
            let allowed: Set<String> = ["attr", "equals_input"]
            for k in obj.keys where !allowed.contains(k) {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in equals_input check"))
            }
            guard attr == "value", obj["equals_input"]?.boolValue == true else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "equals_input check requires attr='value' and equals_input=true"))
            }
            return .success(.valueEqualsInput)
        }

        let allowed: Set<String> = ["attr", "eq"]
        for k in obj.keys where !allowed.contains(k) {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "unexpected key '\(k)' in check"))
        }
        guard let eqVal = obj["eq"] else {
            return .failure(PlanValidationError(stepIndex: stepNo, reason: "check requires 'eq'"))
        }

        if boolAttributes.contains(attr) {
            guard let b = eqVal.boolValue else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "check.eq for '\(attr)' must be boolean"))
            }
            return .success(.boolAttr(name: attr, eq: b))
        }
        if stringAttributes.contains(attr) {
            guard let s = eqVal.stringValue, s.count <= 2000 else {
                return .failure(PlanValidationError(stepIndex: stepNo, reason: "check.eq for '\(attr)' must be string <= 2000 chars"))
            }
            return .success(.stringAttr(name: attr, eq: s))
        }
        return .failure(PlanValidationError(stepIndex: stepNo, reason: "unsupported check.attr '\(attr)'"))
    }
}
