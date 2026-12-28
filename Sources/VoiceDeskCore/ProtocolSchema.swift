import Foundation

/// Appendix A3 standard error codes.
public enum ExecutionErrorCode: String, Error, Sendable, Codable, CaseIterable {
    case invalidPlan = "INVALID_PLAN"
    case staleScope = "STALE_SCOPE"
    case notFound = "NOT_FOUND"
    case ambiguous = "AMBIGUOUS"
    case timeout = "TIMEOUT"
    case insufficientEvidence = "INSUFFICIENT_EVIDENCE"
    case unverifiedEffect = "UNVERIFIED_EFFECT"
    case denied = "DENIED"
    case cancelled = "CANCELLED"
    case busy = "BUSY"
    case visualRequired = "VISUAL_REQUIRED"
    case asrUnavailable = "ASR_UNAVAILABLE"
}

/// Appendix A3 & A5 external write effect lattice: any unverified dispatch -> unknown; all verified -> verified; never dispatched -> none.
public enum EffectState: String, Sendable, Codable {
    case none
    case verified
    case unknown

    public func combined(with next: EffectState) -> EffectState {
        if self == .unknown || next == .unknown { return .unknown }
        if self == .verified || next == .verified { return .verified }
        return .none
    }
}

/// Appendix A3 terminal execution states.
public enum PlanExecutionStatus: String, Sendable, Codable {
    case completed
    case cancelled
    case blocked
    case unknown
}

/// Appendix A3 & A5 canonical execution report. Steps are 1-indexed.
public struct PlanExecutionReport: Sendable, Codable, Equatable {
    public let status: PlanExecutionStatus
    public let rev: Int
    public let completed: Int
    public let failedStep: Int?
    public let code: ExecutionErrorCode?
    public let effect: EffectState
    public let lastDispatchedStep: Int?
    public let inFlightStep: Int?
    public let detail: String?

    enum CodingKeys: String, CodingKey {
        case status
        case rev
        case completed
        case failedStep = "failed_step"
        case code
        case effect
        case lastDispatchedStep = "last_dispatched_step"
        case inFlightStep = "in_flight_step"
        case detail
    }

    public init(
        status: PlanExecutionStatus,
        rev: Int,
        completed: Int,
        failedStep: Int? = nil,
        code: ExecutionErrorCode? = nil,
        effect: EffectState,
        lastDispatchedStep: Int? = nil,
        inFlightStep: Int? = nil,
        detail: String? = nil
    ) {
        self.status = status
        self.rev = rev
        self.completed = completed
        self.failedStep = failedStep
        self.code = code
        self.effect = effect
        self.lastDispatchedStep = lastDispatchedStep
        self.inFlightStep = inFlightStep
        self.detail = detail
    }
}

/// Appendix A2 v0.4 tool schemas for MCP `tools/list`.
public enum ProtocolSchema {
    /// Verbatim Appendix A2 v0.4 JSON array (all 4 tools; `inspect_region` filtered out unless `includeVisualInspect` is true).
    public static let verbatimV04AllToolsJSON = #"""
[
  {"name":"app_control","description":"列出已授权窗口，或选择一个任务窗口。","inputSchema":{"type":"object","oneOf":[
    {"type":"object","properties":{"op":{"const":"list"}},"required":["op"],"additionalProperties":false},
    {"type":"object","properties":{"op":{"const":"select"},"window":{"type":"string","minLength":1,"maxLength":64}},"required":["op","window"],"additionalProperties":false}
  ]}},
  {"name":"observe","description":"查询任务相关控件；提供基线版本时优先返回变化。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","minLength":1,"maxLength":64},"query":{"type":"string","minLength":1,"maxLength":100},"since":{"type":"integer","minimum":1}},"required":["scope","query"],"additionalProperties":false}},
  {"name":"act","description":"按 AX 属性定位并验证。submit 仅限已授权搜索，不接受按键，异常即停。","inputSchema":{"type":"object",
    "$defs":{"selector":{"type":"object","properties":{
      "role":{"type":"string","pattern":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},
      "subrole":{"type":"string","pattern":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},
      "within":{"type":"string","minLength":1,"maxLength":64},
      "text":{"type":"string","minLength":1,"maxLength":160},
      "placeholder":{"type":"string","minLength":1,"maxLength":160},
      "editable":{"type":"boolean"},"enabled":{"type":"boolean"}
    },"required":["role"],"additionalProperties":false}},"properties":{
    "scope":{"type":"string","minLength":1,"maxLength":64},"rev":{"type":"integer","minimum":1},"steps":{"type":"array","minItems":1,"maxItems":24,"items":{"oneOf":[
      {"type":"object","properties":{"op":{"const":"find"},"where":{"$ref":"#/$defs/selector"}},"required":["op","where"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"assert_unique"}},"required":["op"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"open"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"fill"},"text":{"type":"string","minLength":1,"maxLength":2000}},"required":["op","action","text"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"submit"},"intent":{"const":"search"}},"required":["op","action","intent"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"enum":["await","verify"]},
        "target":{"oneOf":[{"const":"last_action"},{"$ref":"#/$defs/selector"}]},
        "check":{"oneOf":[
          {"type":"object","properties":{"attr":{"enum":["exists","enabled","editable","focused","selected","busy"]},"eq":{"type":"boolean"}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"enum":["text","value","title","placeholder"]},"eq":{"type":"string","maxLength":2000}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"const":"value"},"equals_input":{"const":true}},"required":["attr","equals_input"],"additionalProperties":false}
        ]},"timeout_ms":{"type":"integer","minimum":50,"maximum":5000}},"required":["op","target","check"],"additionalProperties":false}
    ]}}},"required":["scope","rev","steps"],"additionalProperties":false}},
  {"name":"inspect_region","description":"仅查询授权窗口中的指定区域，优先本地 OCR。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","minLength":1,"maxLength":64},"rev":{"type":"integer","minimum":1},"ref":{"type":"string","minLength":1,"maxLength":64},"mode":{"enum":["ocr","crop"]}},"required":["scope","rev","ref","mode"],"additionalProperties":false}}
]
"""#

    /// PTC-compatible projection of the same Phase 1 v0.4 contract that conforms to DSH `dsh-tools/json-schema`
    /// (`type/oneOf/properties/required/additionalProperties/items/enum/const + description`) so `jsonSchemaToTs`
    /// renders exact TypeScript SDK types instead of `unknown`, while the Swift executor enforces all string/range/regex bounds.
    public static let ptcCompatiblePhase1ToolsJSON = #"""
[
  {"name":"app_control","description":"列出已授权窗口，或选择一个任务窗口。","inputSchema":{"type":"object","properties":{
    "op":{"type":"string","enum":["list","select"]},
    "window":{"type":"string","description":"op='select' 时必填（1..64 字符窗口别名）；op='list' 时禁止传入"}
  },"required":["op"],"additionalProperties":false}},
  {"name":"observe","description":"查询任务相关控件；提供基线版本时优先返回变化。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","description":"1..64 chars scope handle"},"query":{"type":"string","description":"1..100 chars query"},"since":{"type":"integer","description":"baseline rev >= 1"}},"required":["scope","query"],"additionalProperties":false}},
  {"name":"act","description":"按 AX 属性定位并验证。submit 仅限已授权搜索，不接受按键，异常即停。","inputSchema":{"type":"object","properties":{
    "scope":{"type":"string","description":"1..64 chars scope handle"},
    "rev":{"type":"integer","description":"snapshot rev >= 1"},
    "steps":{"type":"array","description":"1..24 linear steps","items":{"oneOf":[
      {"type":"object","properties":{"op":{"type":"string","const":"find"},"where":{"type":"object","properties":{
        "role":{"type":"string","description":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},
        "subrole":{"type":"string","description":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},
        "within":{"type":"string"},
        "text":{"type":"string"},
        "placeholder":{"type":"string"},
        "editable":{"type":"boolean"},
        "enabled":{"type":"boolean"}
      },"required":["role"],"additionalProperties":false}},"required":["op","where"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"assert_unique"}},"required":["op"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"open"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"fill"},"text":{"type":"string","description":"1..2000 chars"}},"required":["op","action","text"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"submit"},"intent":{"type":"string","const":"search"}},"required":["op","action","intent"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","enum":["await","verify"]},
        "target":{"oneOf":[
          {"type":"string","const":"last_action"},
          {"type":"object","properties":{
            "role":{"type":"string"},
            "subrole":{"type":"string"},
            "within":{"type":"string"},
            "text":{"type":"string"},
            "placeholder":{"type":"string"},
            "editable":{"type":"boolean"},
            "enabled":{"type":"boolean"}
          },"required":["role"],"additionalProperties":false}
        ]},
        "check":{"oneOf":[
          {"type":"object","properties":{"attr":{"type":"string","enum":["exists","enabled","editable","focused","selected","busy"]},"eq":{"type":"boolean"}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"type":"string","enum":["text","value","title","placeholder"]},"eq":{"type":"string"}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"type":"string","const":"value"},"equals_input":{"type":"boolean","const":true}},"required":["attr","equals_input"],"additionalProperties":false}
        ]},
        "timeout_ms":{"type":"integer","description":"50..5000 ms"}},"required":["op","target","check"],"additionalProperties":false}
    ]}}},"required":["scope","rev","steps"],"additionalProperties":false}}
]
"""#

    /// Returns the MCP `tools/list` tools array. By Appendix A2, `inspect_region` is NOT registered before the visual phase.
    public static func toolsList(includeVisualInspect: Bool = false, ptcCompatible: Bool = false) throws -> [JSONValue] {
        if ptcCompatible {
            guard let arr = try JSONValue.parse(ptcCompatiblePhase1ToolsJSON).arrayValue else {
                return []
            }
            return arr
        }
        guard let allTools = try JSONValue.parse(verbatimV04AllToolsJSON).arrayValue else {
            return []
        }
        if includeVisualInspect {
            return allTools
        }
        return allTools.filter { tool in
            tool.objectValue?["name"]?.stringValue != "inspect_region"
        }
    }
}
