import Foundation

/// Execution capability stage (Skydive Lite V2.2 · Appendix A1.3).
/// Strict stage gating: unenabled stage features return `DENIED`, never silently degrade.
public enum ExecutionStage: String, Sendable, Codable, CaseIterable, Comparable {
    case p1
    case p2
    case p3

    public var capabilityName: String {
        switch self {
        case .p1: return "p1_safe"
        case .p2: return "p2_side_effect"
        case .p3: return "p3_vision"
        }
    }

    private var rank: Int {
        switch self {
        case .p1: return 1
        case .p2: return 2
        case .p3: return 3
        }
    }

    public static func < (lhs: ExecutionStage, rhs: ExecutionStage) -> Bool {
        lhs.rank < rhs.rank
    }

    public static func parse(_ raw: String) -> ExecutionStage? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "p1", "phase1", "p1_safe", "1": return .p1
        case "p2", "phase2", "p2_side_effect", "2": return .p2
        case "p3", "phase3", "p3_vision", "3": return .p3
        default: return nil
        }
    }
}

/// Scope access isolation mode for cross-app dual-window flows (Phase 2).
public enum ScopeAccessMode: String, Sendable, Codable, Equatable {
    case read
    case write
}

/// Supported `do(submit)` intents across Phase 1 (`search`) and Phase 2 (`send`, `form_submit`, `delete`, `confirm`).
public enum SubmitIntent: String, Sendable, Codable, CaseIterable, Equatable {
    case search
    case send
    case formSubmit = "form_submit"
    case delete
    case confirm

    public var isHighRiskSideEffect: Bool {
        self != .search
    }

    public var displayLabel: String {
        switch self {
        case .search: return "搜索提交"
        case .send: return "发送"
        case .formSubmit: return "提交表单"
        case .delete: return "删除"
        case .confirm: return "高危确认"
        }
    }
}

/// Supported `do(click)` types (single / double / right click on verified AX or visual handles).
public enum ClickType: String, Sendable, Codable, CaseIterable, Equatable {
    case single
    case double
    case right
}

/// Supported `do(scroll)` directions (Phase 2).
public enum ScrollDirection: String, Sendable, Codable, CaseIterable, Equatable {
    case up
    case down
    case left
    case right
}

/// Supported `do(scroll)` amounts (Phase 2).
public enum ScrollAmount: String, Sendable, Codable, CaseIterable, Equatable {
    case small
    case half
    case page

    public var lineDelta: Int32 {
        switch self {
        case .small: return 3
        case .half: return 10
        case .page: return 22
        }
    }
}

/// Appendix A3 standard error codes (v0.5).
public enum ExecutionErrorCode: String, Error, Sendable, Codable, CaseIterable {
    case invalidPlan = "INVALID_PLAN"
    case staleScope = "STALE_SCOPE"
    case notFound = "NOT_FOUND"
    case ambiguous = "AMBIGUOUS"
    case timeout = "TIMEOUT"
    case insufficientEvidence = "INSUFFICIENT_EVIDENCE"
    case unverifiedEffect = "UNVERIFIED_EFFECT"
    case denied = "DENIED"
    case confirmationRejected = "CONFIRMATION_REJECTED"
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

public struct CandidateSummary: Sendable, Codable, Equatable {
    public let ref: String?
    public let role: String
    public let subrole: String?
    public let text: String?
    public let placeholder: String?

    public init(ref: String?, role: String, subrole: String?, text: String?, placeholder: String?) {
        self.ref = ref
        self.role = role
        self.subrole = subrole
        self.text = text.map { String($0.prefix(80)) }
        self.placeholder = placeholder.map { String($0.prefix(80)) }
    }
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
    public let candidates: [CandidateSummary]?
    public let totalMatches: Int?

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
        case candidates
        case totalMatches = "total_matches"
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
        detail: String? = nil,
        candidates: [CandidateSummary]? = nil,
        totalMatches: Int? = nil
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
        self.candidates = candidates
        self.totalMatches = totalMatches
    }
}

/// Appendix A2 v0.5 tool schemas for MCP `tools/list`.
public enum ProtocolSchema {
    /// Complete v0.5 JSON schema (all 4 tools; `inspect_region` registered only in Phase 3 or when `includeVisualInspect` is true).
    public static let verbatimV05AllToolsJSON = #"""
[
  {"name":"app_control","description":"列出已授权窗口、选择任务窗口、将授权窗口置顶聚焦，或打开指定应用。","inputSchema":{"type":"object","oneOf":[
    {"type":"object","properties":{"op":{"const":"list"}},"required":["op"],"additionalProperties":false},
    {"type":"object","properties":{"op":{"const":"select"},"window":{"type":"string","minLength":1,"maxLength":64},"access":{"enum":["read","write"],"default":"write"}},"required":["op","window"],"additionalProperties":false},
    {"type":"object","properties":{"op":{"const":"focus"},"window":{"type":"string","minLength":1,"maxLength":64},"scope":{"type":"string","minLength":1,"maxLength":64}},"required":["op"],"additionalProperties":false},
    {"type":"object","properties":{"op":{"const":"open_app"},"app":{"type":"string","minLength":1,"maxLength":120}},"required":["op","app"],"additionalProperties":false}
  ]}},
  {"name":"observe","description":"查询任务相关控件；提供基线版本时优先返回变化。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","minLength":1,"maxLength":64},"query":{"type":"string","minLength":1,"maxLength":100},"since":{"type":"integer","minimum":1}},"required":["scope","query"],"additionalProperties":false}},
  {"name":"act","description":"按可观测属性定位并执行验证。高危动作由本地独立弹窗确认，不接受裸按键或盲坐标，异常即停。","inputSchema":{"type":"object",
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
      {"type":"object","properties":{"op":{"const":"find_visual"},"vref":{"type":"string","minLength":1,"maxLength":64}},"required":["op","vref"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"assert_unique"}},"required":["op"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"open"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"click"},"click_type":{"enum":["single","double","right"],"default":"single"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"fill"},"text":{"type":"string","minLength":1,"maxLength":2000},"replace":{"type":"boolean","default":false}},"required":["op","action","text"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"scroll"},"direction":{"enum":["up","down","left","right"]},"amount":{"enum":["small","half","page"],"default":"half"}},"required":["op","action","direction"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"const":"do"},"action":{"const":"submit"},"intent":{"enum":["search","send","form_submit","delete","confirm"]}},"required":["op","action","intent"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"enum":["await","verify"]},
        "target":{"oneOf":[{"const":"last_action"},{"$ref":"#/$defs/selector"}]},
        "check":{"oneOf":[
          {"type":"object","properties":{"attr":{"enum":["exists","enabled","editable","focused","selected","busy"]},"eq":{"type":"boolean"}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"enum":["text","value","title","placeholder"]},"eq":{"type":"string","maxLength":2000}},"required":["attr","eq"],"additionalProperties":false},
          {"type":"object","properties":{"attr":{"const":"value"},"equals_input":{"const":true}},"required":["attr","equals_input"],"additionalProperties":false}
        ]},"timeout_ms":{"type":"integer","minimum":50,"maximum":5000}},"required":["op","target","check"],"additionalProperties":false}
    ]}}},"required":["scope","rev","steps"],"additionalProperties":false}},
  {"name":"annotate","description":"在用户屏幕上高亮框选或箭头标注目标控件以配合语音指路（只读不点击，支持 op='show' 与 op='clear'）。","inputSchema":{"type":"object","properties":{"op":{"enum":["show","clear"]},"scope":{"type":"string","minLength":1,"maxLength":64},"rev":{"type":"integer","minimum":1},"ref":{"type":"string","minLength":1,"maxLength":64},"vref":{"type":"string","minLength":1,"maxLength":64},"where":{"type":"object","properties":{"role":{"type":"string","pattern":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},"subrole":{"type":"string","pattern":"^AX[A-Za-z][A-Za-z0-9_]{0,63}$"},"within":{"type":"string","minLength":1,"maxLength":64},"text":{"type":"string","minLength":1,"maxLength":160},"placeholder":{"type":"string","minLength":1,"maxLength":160},"editable":{"type":"boolean"},"enabled":{"type":"boolean"}},"required":["role"],"additionalProperties":false},"label":{"type":"string","minLength":1,"maxLength":120},"style":{"enum":["arrow","ring","box"],"default":"arrow"},"color":{"enum":["accent","amber","green"],"default":"accent"},"duration_ms":{"type":"integer","minimum":1000,"maximum":30000,"default":6000}},"required":["op"],"additionalProperties":false}},
  {"name":"inspect_region","description":"Phase 3 视觉兜底：查询授权窗口中的指定区域。默认仅执行本地 Apple Vision OCR；crop 模式需单次显式授权，支持 Set-of-Mark 网格标注。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","minLength":1,"maxLength":64},"rev":{"type":"integer","minimum":1},"ref":{"type":"string","minLength":1,"maxLength":64},"mode":{"enum":["ocr","crop"],"default":"ocr"},"grid_overlay":{"type":"boolean","default":true},"max_edge":{"type":"integer","minimum":256,"maximum":1024,"default":1024}},"required":["scope","rev","ref"],"additionalProperties":false}}
]
"""#

    /// Backward-compatible alias for earlier callers/tests.
    public static var verbatimV04AllToolsJSON: String { verbatimV05AllToolsJSON }

    /// PTC-compatible projection of the v0.5 contract conforming strictly to DSH `dsh-tools/json-schema`
    /// (`type/oneOf/properties/required/additionalProperties/items/enum/const + description/default`)
    /// with `type` and `oneOf` mutually exclusive on the same node, and every `const` having same-node `type`.
    public static let ptcCompatibleToolsJSON = #"""
[
  {"name":"app_control","description":"列出已授权窗口、选择任务窗口、将授权窗口置顶聚焦，或打开指定应用。","inputSchema":{"type":"object","properties":{
    "op":{"type":"string","enum":["list","select","focus","open_app"]},
    "window":{"type":"string","description":"op='select' 必填，op='focus' 可选（1..64 字符窗口别名如 win_123）"},
    "scope":{"type":"string","description":"op='focus' 可选：已选中的窗口 scope 句柄"},
    "app":{"type":"string","description":"op='open_app' 时必填：应用名称或 Bundle ID（如 'System Settings'、'Google Chrome'、'Safari'）"},
    "access":{"type":"string","enum":["read","write"],"default":"write","description":"Phase 2 读写权限隔离：read 为只读来源窗口，write 为写入目标窗口"}
  },"required":["op"],"additionalProperties":false}},
  {"name":"observe","description":"查询任务相关控件；提供基线版本时优先返回变化。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","description":"1..64 chars scope handle"},"query":{"type":"string","description":"1..100 chars query"},"since":{"type":"integer","description":"baseline rev >= 1"}},"required":["scope","query"],"additionalProperties":false}},
  {"name":"act","description":"按可观测属性定位并执行验证。高危动作由本地独立弹窗确认，不接受裸按键或盲坐标，异常即停。","inputSchema":{"type":"object","properties":{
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
      {"type":"object","properties":{"op":{"type":"string","const":"find_visual"},"vref":{"type":"string","description":"Phase 3 视觉句柄 (如 v1 或 g5)"}},"required":["op","vref"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"assert_unique"}},"required":["op"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"open"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"click"},"click_type":{"type":"string","enum":["single","double","right"],"default":"single","description":"点击类型：single（默认）、double（双击）、right（右键）"}},"required":["op","action"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"fill"},"text":{"type":"string","description":"1..2000 chars"},"replace":{"type":"boolean","default":false,"description":"为 true 时允许覆盖输入框中的已有非空文本"}},"required":["op","action","text"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"scroll"},"direction":{"type":"string","enum":["up","down","left","right"]},"amount":{"type":"string","enum":["small","half","page"],"default":"half"}},"required":["op","action","direction"],"additionalProperties":false},
      {"type":"object","properties":{"op":{"type":"string","const":"do"},"action":{"type":"string","const":"submit"},"intent":{"type":"string","enum":["search","send","form_submit","delete","confirm"]}},"required":["op","action","intent"],"additionalProperties":false},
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
    ]}}},"required":["scope","rev","steps"],"additionalProperties":false}},
  {"name":"annotate","description":"在用户屏幕上高亮框选或箭头标注目标控件以配合语音指路（只读不点击，支持 op='show' 与 op='clear'）。","inputSchema":{"type":"object","properties":{"op":{"type":"string","enum":["show","clear"],"description":"show 显示屏幕标注，clear 立即清除标注"},"scope":{"type":"string","description":"op='show' 时必填：1..64 字符窗口 scope 句柄"},"rev":{"type":"integer","description":"可选快照版本 >= 1"},"ref":{"type":"string","description":"目标控件句柄（如 e_12）或 'window'"},"vref":{"type":"string","description":"Phase 3 视觉句柄（如 v1 或 g5）"},"where":{"type":"object","description":"按 AX 选择器定位目标控件","properties":{"role":{"type":"string"},"subrole":{"type":"string"},"within":{"type":"string"},"text":{"type":"string"},"placeholder":{"type":"string"},"editable":{"type":"boolean"},"enabled":{"type":"boolean"}},"required":["role"],"additionalProperties":false},"label":{"type":"string","description":"1..120 字符引导标签文案"},"style":{"type":"string","enum":["arrow","ring","box"],"default":"arrow"},"color":{"type":"string","enum":["accent","amber","green"],"default":"accent"},"duration_ms":{"type":"integer","default":6000,"description":"自动消失毫秒数 1000..30000"}},"required":["op"],"additionalProperties":false}}
]
"""#

    /// Backward-compatible alias.
    public static var ptcCompatiblePhase1ToolsJSON: String { ptcCompatibleToolsJSON }

    /// PTC-compatible `inspect_region` tool definition (conforms to DSH `jsonSchemaToTs` subset).
    public static let ptcCompatibleInspectRegionJSON = #"""
{"name":"inspect_region","description":"Phase 3 视觉兜底：仅查询授权窗口中的指定区域，默认本地 OCR；crop 需显式授权，支持 SoM 网格标注。","inputSchema":{"type":"object","properties":{"scope":{"type":"string","description":"1..64 chars scope handle"},"rev":{"type":"integer","description":"snapshot rev >= 1"},"ref":{"type":"string","description":"1..64 chars element handle or 'window'"},"mode":{"type":"string","enum":["ocr","crop"],"default":"ocr","description":"默认 ocr，crop 仅限显式视觉截图租约"},"grid_overlay":{"type":"boolean","default":true,"description":"crop 模式下是否叠加 Set-of-Mark 编号网格"},"max_edge":{"type":"integer","default":1024,"description":"crop 模式最大边长 (256..1024)"}},"required":["scope","rev","ref"],"additionalProperties":false}}
"""#

    /// Returns the MCP `tools/list` tools array.
    /// `inspect_region` is registered only when `stage >= .p3` or `includeVisualInspect` is true.
    public static func toolsList(
        stage: ExecutionStage = .p1,
        includeVisualInspect: Bool = false,
        ptcCompatible: Bool = false
    ) throws -> [JSONValue] {
        let exposeInspect = (stage >= .p3) || includeVisualInspect
        if ptcCompatible {
            guard var arr = try JSONValue.parse(ptcCompatibleToolsJSON).arrayValue else {
                return []
            }
            if exposeInspect, let inspectTool = try? JSONValue.parse(ptcCompatibleInspectRegionJSON) {
                arr.append(inspectTool)
            }
            return arr
        }
        guard let allTools = try JSONValue.parse(verbatimV05AllToolsJSON).arrayValue else {
            return []
        }
        if exposeInspect {
            return allTools
        }
        return allTools.filter { tool in
            tool.objectValue?["name"]?.stringValue != "inspect_region"
        }
    }

    /// Backward-compatible overload preserving existing 2-parameter call sites.
    public static func toolsList(includeVisualInspect: Bool = false, ptcCompatible: Bool = false) throws -> [JSONValue] {
        try toolsList(stage: includeVisualInspect ? .p3 : .p1, includeVisualInspect: includeVisualInspect, ptcCompatible: ptcCompatible)
    }
}
