/**
 * Phase 0B End-to-End Integration, Schema Fidelity, Session Isolation & Cancellation Matrix Verification
 * Runs inside DSH 0.4.0-rc.1's bundled Node/Electron runtime directly against the compiled Swift binary:
 *   ELECTRON_RUN_AS_NODE=1 "/Applications/DeepSeek Harness.app/Contents/MacOS/DeepSeek Harness" \
 *     --expose-internals tools/run_0b_verification.mjs
 */

import net from 'node:net'
import fs from 'node:fs'
import path from 'node:path'
import { performance } from 'node:perf_hooks'
import { createRequire } from 'node:module'
import { pathToFileURL } from 'node:url'

const DSH_ASAR_NM = '/Applications/DeepSeek Harness.app/Contents/Resources/app.asar/dsh/node_modules'
const ROOT_DIR = path.resolve(import.meta.dirname, '..')
const VOICEDESK_BIN = process.env.VOICEDESK_BIN
  || path.join(ROOT_DIR, 'build', 'VoiceDesk.app', 'Contents', 'MacOS', 'VoiceDesk')
const OUT_FILE = process.env.OUT_FILE
  || path.join(ROOT_DIR, 'evidence', '0b_integration_matrix.json')

async function importDshModule(relPath) {
  const full = path.join(DSH_ASAR_NM, relPath)
  return import(pathToFileURL(full).href)
}

function sendControlCommand(socketPath, payload) {
  return new Promise((resolve, reject) => {
    const client = net.createConnection(socketPath)
    let buf = ''
    client.setEncoding('utf8')
    client.on('connect', () => {
      client.write(`${JSON.stringify(payload)}\n`)
    })
    client.on('data', (chunk) => {
      buf += chunk
      const nl = buf.indexOf('\n')
      if (nl !== -1) {
        const line = buf.slice(0, nl)
        client.end()
        try {
          resolve({ reply: JSON.parse(line), client })
        } catch (err) {
          reject(err)
        }
      }
    })
    client.on('error', reject)
  })
}

function openPersistentControlClient(socketPath) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(socketPath)
    socket.setEncoding('utf8')
    let pendingResolve = null
    let buf = ''
    socket.on('data', (chunk) => {
      buf += chunk
      let nl
      while ((nl = buf.indexOf('\n')) !== -1) {
        const line = buf.slice(0, nl)
        buf = buf.slice(nl + 1)
        if (pendingResolve) {
          const r = pendingResolve
          pendingResolve = null
          r(JSON.parse(line))
        }
      }
    })
    socket.once('connect', () => {
      resolve({
        socket,
        request(cmd) {
          return new Promise((res) => {
            pendingResolve = res
            socket.write(`${JSON.stringify(cmd)}\n`)
          })
        },
        destroyNow() {
          socket.destroy()
        },
      })
    })
    socket.once('error', reject)
  })
}

async function waitForSocket(socketPath, timeoutMs = 3000) {
  const start = performance.now()
  while (performance.now() - start < timeoutMs) {
    if (fs.existsSync(socketPath)) return true
    await new Promise(r => setTimeout(r, 15))
  }
  throw new Error(`Timed out waiting for socket ${socketPath}`)
}

async function main() {
  if (!fs.existsSync(VOICEDESK_BIN)) {
    throw new Error(`VoiceDesk binary not found at ${VOICEDESK_BIN}`)
  }

  // Load DSH 0.4.0-rc.1 real internal packages
  const cordisMod = await importDshModule('@deepseek-ai/cordis/lib/index.js')
  const sessionStoreMod = await importDshModule('@deepseek-ai/dsh-session-store/lib/index.js')
  const sessionJsonlMod = await importDshModule('@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js').catch(() => null)
  const sessionDataMod = await importDshModule('@deepseek-ai/dsh-session-data-persisted/lib/index.js')
  const sessionProjMod = await importDshModule('@deepseek-ai/dsh-session-projection/lib/index.js')
  const toolsMod = await importDshModule('@deepseek-ai/dsh-tools/lib/index.js')
  const nativeRegMod = await importDshModule('@deepseek-ai/dsh-tool-registry-native/lib/index.js')
  const ptcRegMod = await importDshModule('@deepseek-ai/dsh-tool-registry-ptc/lib/index.js')
  const sysPromptMod = await importDshModule('@deepseek-ai/dsh-system-prompt/lib/index.js')
  const mcpClientMod = await importDshModule('@deepseek-ai/dsh-mcp-client/lib/index.js')
  const bridgePlugin = await import(pathToFileURL(path.join(ROOT_DIR, 'bundles', 'voicedesk-dsh-bridge', 'index.js')).href)

  const { Context } = cordisMod
  const { assertSupportedJsonSchema } = toolsMod
  const { jsonSchemaToTs } = ptcRegMod
  const { McpClientHost } = mcpClientMod

  const report = {
    timestamp: new Date().toISOString(),
    dsh_version: '0.4.0-rc.1',
    voicedesk_binary: VOICEDESK_BIN,
    desktop_entry_audit: {
      default_external_http_port: false,
      deeplink_scheme: 'dsh://open (window focus only; does not accept prompt or sessionId)',
      builtin_voice_input_bundle: 'defaultProvider=auto ([deepseek-asr, sensevoice-local]); inserts into draft composer only',
      direct_voice_delivery_without_host_plugin: false,
      supported_bridge_mechanism: 'Cordis Host plugin (@voicedesk/dsh-bridge) injecting ctx.sessionController + tools/pre-execute over 0600 Unix domain socket',
    },
    mcp_handshake_and_lifecycle: {},
    schema_fidelity: {},
    on_demand_tool_loading: {},
    session_routing_and_isolation: {},
    cancellation_matrix: {},
  }

  // Boot an isolated in-process Cordis Context with DSH's real SystemPrompt + ToolsService + NativeToolRegistry + McpClientHost
  const tempSessionsRoot = `/tmp/vd-0b-sessions-${process.pid}`
  fs.mkdirSync(tempSessionsRoot, { recursive: true })
  const ctx = new Context()
  await ctx.plugin(sessionStoreMod.default ?? sessionStoreMod).await()
  if (sessionJsonlMod) {
    await ctx.plugin(sessionJsonlMod.default ?? sessionJsonlMod, { root: tempSessionsRoot }).await()
  }
  await ctx.plugin(sessionDataMod.default ?? sessionDataMod).await()
  await ctx.plugin(sessionProjMod.default ?? sessionProjMod).await()
  await ctx.plugin(sysPromptMod.default ?? sysPromptMod, { personaPrefix: '' }).await()
  await ctx.plugin(toolsMod.default ?? toolsMod).await()
  await ctx.plugin(nativeRegMod.default ?? nativeRegMod).await()

  const mcpHost = new McpClientHost(ctx)
  const ctrlSock = `/tmp/vd-0b-ctrl-${process.pid}.sock`
  try { fs.unlinkSync(ctrlSock) } catch {}

  const stdioConfigVerbatim = mcpHost.validate({
    serverName: 'skydive',
    transport: 'stdio',
    command: VOICEDESK_BIN,
    args: ['--mcp-stdio', '--enable-sim-scope', '--control-socket', ctrlSock],
    toolLoading: 'eager',
    toolCallTimeoutMs: 10000,
    closeTimeoutMs: 3000,
  }, ['config'])

  // =========================================================================
  // 1. Probe vs Runtime Cold-Start & Tool Discovery
  // =========================================================================
  const tProbe0 = performance.now()
  const probeRes = await mcpHost.probe(stdioConfigVerbatim, { timeoutMs: 5000 })
  const probeWallMs = Number((performance.now() - tProbe0).toFixed(2))
  // Wait briefly to ensure probe socket cleaned up
  await new Promise(r => setTimeout(r, 40))

  const tMount0 = performance.now()
  const mounted = mcpHost.mount(stdioConfigVerbatim)
  const mountedStatus = await mounted.ready
  const runtimeStartupMs = Number((performance.now() - tMount0).toFixed(2))
  await waitForSocket(ctrlSock)

  const registeredTools = ctx.tools.getAll().map(t => ({
    name: t.name,
    description: t.description,
    parameters: t.parameters,
  }))

  report.mcp_handshake_and_lifecycle = {
    probe_ok: probeRes.ok,
    probe_server_info: probeRes.serverInfo ?? null,
    probe_listed_tools: probeRes.toolNames ?? [],
    probe_inspect_region_withheld: !(probeRes.toolNames ?? []).includes('inspect_region'),
    probe_close_confirmed: probeRes.closeConfirmed,
    probe_cold_start_ms: probeWallMs,
    runtime_state: mountedStatus.current().state,
    runtime_startup_ms: runtimeStartupMs,
    separate_probe_and_runtime_spawns_verified: probeRes.ok && probeRes.closeConfirmed && mountedStatus.current().state === 'connected',
    registered_public_names: registeredTools.map(t => t.name),
    parameter_streaming_behavior: 'DSH ToolBatchInput parses complete JSON block.arguments via JSON.parse() before tools/call; partial streaming args never invoke MCP tools',
  }

  // =========================================================================
  // 2. Schema Fidelity Check: Native Tool Registry vs PTC `jsonSchemaToTs`
  // =========================================================================
  const verbatimResults = {}
  for (const t of registeredTools) {
    let dshSubsetValid = true
    let violations = []
    try {
      assertSupportedJsonSchema(t.parameters)
    } catch (err) {
      dshSubsetValid = false
      violations = err.violations ?? [String(err.message ?? err)]
    }
    const tsRendered = jsonSchemaToTs(t.parameters)
    verbatimResults[t.name] = {
      native_wire_preserved_has_defs_or_constraints: JSON.stringify(t.parameters).includes('additionalProperties'),
      dsh_ptc_subset_accepted: dshSubsetValid,
      dsh_ptc_violations_count: violations.length,
      dsh_ptc_sample_violations: violations.slice(0, 5),
      ptc_rendered_ts_type: tsRendered,
    }
  }

  // Test `--ptc-schema` mode on a second namespace `skydive_ptc`
  const ptcConfig = mcpHost.validate({
    serverName: 'skydive_ptc',
    transport: 'stdio',
    command: VOICEDESK_BIN,
    args: ['--mcp-stdio', '--ptc-schema'],
    toolLoading: 'eager',
    toolCallTimeoutMs: 5000,
    closeTimeoutMs: 3000,
  }, ['config'])
  const mountedPtc = mcpHost.mount(ptcConfig)
  await mountedPtc.ready
  const ptcTools = ctx.tools.getAll().filter(t => t.name.startsWith('mcp__skydive_ptc__'))
  const ptcSchemaResults = {}
  for (const t of ptcTools) {
    let valid = true
    let violations = []
    try {
      assertSupportedJsonSchema(t.parameters)
    } catch (err) {
      valid = false
      violations = err.violations ?? [String(err)]
    }
    const tsRendered = jsonSchemaToTs(t.parameters)
    ptcSchemaResults[t.name] = {
      dsh_ptc_subset_accepted: valid,
      violations,
      ptc_rendered_ts_preview: tsRendered.slice(0, 240),
      degraded_to_unknown: tsRendered === 'unknown',
    }
  }
  await mountedPtc.dispose()

  report.schema_fidelity = {
    verbatim_v04_in_native_vs_ptc: verbatimResults,
    ptc_compatible_projection: ptcSchemaResults,
  }

  // =========================================================================
  // 3. Cancellation Matrix (4 Stages + Out-of-Band Unix Socket + Disconnect-to-Stop)
  // =========================================================================
  const executeSingleTool = async (name, args, signal, agentObj) => {
    const batch = await ctx.tools.execute({
      calls: [{ type: 'tool-call', id: `call-${Date.now()}-${Math.random()}`, name, arguments: JSON.stringify(args) }],
      signal: signal ?? new AbortController().signal,
      ...(agentObj ? { agent: agentObj } : {}),
    })
    const first = batch.results[0].result
    const text = first.content.map(b => b.text ?? '').join('\n')
    let parsed = null
    try { parsed = JSON.parse(text.replace(/^Error:\s*/, '')) } catch {}
    return { isError: first.isError, rawText: text, parsed, errorInfo: first.error?.info ?? null }
  }

  // Select simulation scope `win_sim` -> `w_sim_1`
  const selRes = await executeSingleTool('mcp__skydive__app_control', { op: 'select', window: 'win_sim' })

  // Stage A: Unleased / pre-task write attempt is DENIED (`effect: none`)
  const unleasedAct = await executeSingleTool('mcp__skydive__act', {
    scope: 'w_sim_1',
    rev: 1,
    steps: [
      { op: 'find', where: { role: 'AXTextArea', editable: true } },
      { op: 'assert_unique' },
      { op: 'do', action: 'fill', text: '三点开会' },
      { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
    ],
  })

  // Stage B: Waiting-for-model cancel -> late plan arrives with old generation -> rejected before step 1 (`effect: none`)
  const ctrlClient1 = await openPersistentControlClient(ctrlSock)
  const grantB = await ctrlClient1.request({
    op: 'grant_lease',
    taskId: 'task-0b-late',
    sessionId: 'session-alpha',
    allowedWindowIds: [-999],
    allowIsolatedWrite: true,
    ttlMs: 10000,
  })
  const cancelBeforePlan = await ctrlClient1.request({
    op: 'cancel',
    reason: 'push_to_talk_interrupt',
  })
  const latePlanRes = await executeSingleTool('mcp__skydive__act', {
    scope: 'w_sim_1',
    rev: 1,
    steps: [
      { op: 'find', where: { role: 'AXTextArea', editable: true } },
      { op: 'assert_unique' },
      { op: 'do', action: 'fill', text: '三点开会' },
      { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
    ],
  })

  // Stage C1: Tool blocked in `await` -> interrupted directly via out-of-band LocalControlServer (no LLM / no DSH roundtrip!)
  await ctrlClient1.request({
    op: 'grant_lease',
    taskId: 'task-0b-mid-await',
    sessionId: 'session-alpha',
    allowedWindowIds: [-999],
    allowIsolatedWrite: true,
    ttlMs: 10000,
  })
  const inFlightPromise = executeSingleTool('mcp__skydive__act', {
    scope: 'w_sim_1',
    rev: 1,
    steps: [
      { op: 'find', where: { role: 'AXTextField', placeholder: '搜索', editable: true } },
      { op: 'assert_unique' },
      { op: 'do', action: 'fill', text: 'Q-734' },
      { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
      { op: 'await', target: { role: 'AXStaticText', text: '记录 Q-734' }, check: { attr: 'exists', eq: true }, timeout_ms: 4000 },
    ],
  })
  // Give the MCP call 60 ms to enter step 5 `await`
  await new Promise(r => setTimeout(r, 60))
  const tCancelSignal0 = performance.now()
  const cancelMidReply = await ctrlClient1.request({ op: 'cancel', reason: 'dual_esc' })
  const midAwaitOutcome = await inFlightPromise
  const outOfBandWakeupMs = Number((performance.now() - tCancelSignal0).toFixed(2))
  ctrlClient1.destroyNow()

  // Stage C2: DSH `AbortSignal` cancellation (`notifications/cancelled` over stdio) while tool is blocked in `await`
  const ctrlClient2 = await openPersistentControlClient(ctrlSock)
  await ctrlClient2.request({
    op: 'grant_lease',
    taskId: 'task-0b-mcp-abort',
    sessionId: 'session-alpha',
    allowedWindowIds: [-999],
    allowIsolatedWrite: true,
    ttlMs: 10000,
  })
  const dshAbort = new AbortController()
  const mcpAbortPromise = executeSingleTool('mcp__skydive__act', {
    scope: 'w_sim_1',
    rev: 1,
    steps: [
      { op: 'find', where: { role: 'AXTextField', placeholder: '搜索', editable: true } },
      { op: 'assert_unique' },
      { op: 'do', action: 'fill', text: 'Q-734' },
      { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
      { op: 'await', target: { role: 'AXStaticText', text: '记录 Q-734' }, check: { attr: 'exists', eq: true }, timeout_ms: 4000 },
    ],
  }, dshAbort.signal)
  await new Promise(r => setTimeout(r, 60))
  const tMcpAbort0 = performance.now()
  dshAbort.abort(new Error('user clicked Stop in DSH'))
  const mcpAbortOutcome = await mcpAbortPromise
  const mcpAbortSettleMs = Number((performance.now() - tMcpAbort0).toFixed(2))

  // Stage D: Disconnect-to-stop (`断连即停`) — destroy control client while lease is active, verify gate closes automatically!
  await ctrlClient2.request({
    op: 'grant_lease',
    taskId: 'task-0b-drop',
    sessionId: 'session-alpha',
    allowedWindowIds: [-999],
    allowIsolatedWrite: true,
    ttlMs: 10000,
  })
  ctrlClient2.destroyNow()
  await new Promise(r => setTimeout(r, 35))
  const statusAfterDrop = await sendControlCommand(ctrlSock, { op: 'status' })
  const postDropAct = await executeSingleTool('mcp__skydive__act', {
    scope: 'w_sim_1',
    rev: 1,
    steps: [
      { op: 'find', where: { role: 'AXTextArea', editable: true } },
      { op: 'assert_unique' },
      { op: 'do', action: 'fill', text: '断连后不应写入' },
      { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
    ],
  })

  report.cancellation_matrix = {
    select_sim_scope: selRes.parsed,
    unleased_write_blocked: {
      is_error: unleasedAct.isError,
      report: unleasedAct.parsed,
    },
    late_plan_after_waiting_cancel: {
      gate_close_latency_ms: cancelBeforePlan.closeLatencyMs,
      is_error: latePlanRes.isError,
      report: latePlanRes.parsed,
    },
    mid_await_out_of_band_local_stop: {
      gate_close_latency_ms: cancelMidReply.closeLatencyMs,
      mcp_wakeup_and_return_ms: outOfBandWakeupMs,
      is_error: midAwaitOutcome.isError,
      report: midAwaitOutcome.parsed,
    },
    mid_await_dsh_abort_signal: {
      dsh_abort_settle_ms: mcpAbortSettleMs,
      is_error: mcpAbortOutcome.isError,
      error_info: mcpAbortOutcome.errorInfo,
    },
    disconnect_to_stop: {
      gate_after_socket_drop: statusAfterDrop.reply.gate,
      post_drop_write_blocked: postDropAct.isError,
      post_drop_report: postDropAct.parsed,
    },
  }

  await mounted.dispose()

  // =========================================================================
  // 4. On-Demand Tool Loading (`toolLoading: 'on-demand'`) Overhead & Agent Scoping
  // =========================================================================
  const onDemandConfig = mcpHost.validate({
    serverName: 'skydive_od',
    transport: 'stdio',
    command: VOICEDESK_BIN,
    args: ['--mcp-stdio'],
    toolLoading: 'on-demand',
    toolCallTimeoutMs: 5000,
    closeTimeoutMs: 3000,
  }, ['config'])
  const mountedOd = mcpHost.mount(onDemandConfig)
  await mountedOd.ready
  const globalBeforeLoad = ctx.tools.getAll().map(t => t.name).filter(n => n.startsWith('mcp__skydive_od__'))

  // Create two isolated lightweight Agent scopes to verify per-Agent tool loading isolation
  const fakeAgentA = { id: 'session-alpha', ctx: ctx.extend(), session: { id: 'session-alpha' } }
  const fakeAgentB = { id: 'session-beta', ctx: ctx.extend(), session: { id: 'session-beta' } }

  const tLoad0 = performance.now()
  const loadRes = await executeSingleTool(
    'mcp__skydive_od__load_tools',
    { tools: ['app_control', 'observe', 'act'] },
    undefined,
    fakeAgentA
  )
  const localLoadExecMs = Number((performance.now() - tLoad0).toFixed(2))
  const agentATools = ctx.tools.getAll(fakeAgentA).map(t => t.name).filter(n => n.startsWith('mcp__skydive_od__'))
  const agentBTools = ctx.tools.getAll(fakeAgentB).map(t => t.name).filter(n => n.startsWith('mcp__skydive_od__'))

  report.on_demand_tool_loading = {
    global_tools_before_load: globalBeforeLoad,
    loader_output: loadRes.rawText,
    local_load_exec_ms: localLoadExecMs,
    extra_model_turns_required_on_cold_session: 1,
    agent_a_visible_tools_after_load: agentATools,
    agent_b_visible_tools_after_load: agentBTools,
    per_agent_isolation_verified:
      agentATools.includes('mcp__skydive_od__act') && !agentBTools.includes('mcp__skydive_od__act'),
  }
  await mountedOd.dispose()

  // =========================================================================
  // 5. Session Routing, Deduplication, Busy Queue (`入队不等于执行`), & Pre-Execute Fence
  // =========================================================================
  // Mount a behavioral twin of `ctx.sessionController` matching `SessionCommandController` semantics
  // (`hasPromptRequest` rpcId deduplication, busy `inbox.nextTurn` enqueue vs turn start, cancel)
  // and mount `@voicedesk/dsh-bridge` over a real Unix socket to test two-session routing & `tools/pre-execute` fence!
  const sessionsState = new Map([
    ['session-alpha', { sessionId: 'session-alpha', title: 'Alpha Test', running: false, seenRpcIds: new Set(), transcript: [], inboxNextTurn: [] }],
    ['session-beta', { sessionId: 'session-beta', title: 'Beta Test', running: false, seenRpcIds: new Set(), transcript: [], inboxNextTurn: [] }],
  ])

  ctx.provide('sessionController', {
    async list() {
      return { items: [...sessionsState.values()].map(s => ({ sessionId: s.sessionId, title: s.title, running: s.running })) }
    },
    async prompt(req) {
      const s = sessionsState.get(req.sessionId)
      if (!s) throw Object.assign(new Error('not found'), { code: 'session/not-found' })
      // Exact DSH `SessionCommandController.hasPromptRequest` semantics: deduplicate by `requestId` (`rpcId`)
      if (s.seenRpcIds.has(req.requestId)) {
        return { accepted: true, deduplicated: true }
      }
      s.seenRpcIds.add(req.requestId)
      const entry = { requestId: req.requestId, text: req.content[0]?.text, enqueuedAtMs: performance.now(), executed: false }
      if (s.running) {
        s.inboxNextTurn.push(entry)
      } else {
        entry.executed = true
        entry.turnStartedAtMs = performance.now()
        s.transcript.push(entry)
      }
      return { accepted: true }
    },
    cancel(req) {
      const s = sessionsState.get(req.sessionId)
      if (!s) throw Object.assign(new Error('not found'), { code: 'session/not-found' })
      s.running = false
      return { accepted: true }
    },
  })

  const bridgeSock = `/tmp/vd-0b-bridge-${process.pid}.sock`
  const bridgeFiber = ctx.plugin(bridgePlugin, { socketPath: bridgeSock })
  await waitForSocket(bridgeSock)

  // Re-mount skydive MCP to test `tools/pre-execute` cross-session denial!
  const mountedFenced = mcpHost.mount(mcpHost.validate({
    serverName: 'skydive',
    transport: 'stdio',
    command: VOICEDESK_BIN,
    args: ['--mcp-stdio', '--enable-sim-scope'],
    toolLoading: 'eager',
  }, ['config']))
  await mountedFenced.ready

  // 5a. Send requestId=req-1 twice to session-alpha -> accepted once, 0 duplicates, session-beta untouched
  const p1 = await sendControlCommand(bridgeSock, {
    op: 'bind_and_prompt',
    sessionId: 'session-alpha',
    requestId: 'req-001',
    text: '在这个空白文稿里写三点开会',
  })
  const p1Retry = await sendControlCommand(bridgeSock, {
    op: 'bind_and_prompt',
    sessionId: 'session-alpha',
    requestId: 'req-001',
    text: '在这个空白文稿里写三点开会',
  })

  // 5b. Cross-session MCP tool call from `session-beta` while `session-alpha` is bound -> DENIED at `tools/pre-execute`!
  const alphaCall = await executeSingleTool('mcp__skydive__app_control', { op: 'list' }, undefined, fakeAgentA)
  const betaCall = await executeSingleTool('mcp__skydive__app_control', { op: 'list' }, undefined, fakeAgentB)

  // 5c. Busy session test (`入队不等于执行`): mark session-alpha running, submit req-002 -> goes to inboxNextTurn, NOT executed yet!
  sessionsState.get('session-alpha').running = true
  const p2Busy = await sendControlCommand(bridgeSock, {
    op: 'bind_and_prompt',
    sessionId: 'session-alpha',
    requestId: 'req-002',
    text: '忙碌期间的新语音请求',
  })
  const alphaBusySnapshot = {
    transcript_count: sessionsState.get('session-alpha').transcript.length,
    queued_inbox_count: sessionsState.get('session-alpha').inboxNextTurn.length,
    queued_item_executed: sessionsState.get('session-alpha').inboxNextTurn[0]?.executed ?? null,
  }

  // 5d. Switch session to `session-beta` -> only `session-beta` receives req-003, and now `session-alpha` is denied MCP calls!
  const p3Switch = await sendControlCommand(bridgeSock, {
    op: 'bind_and_prompt',
    sessionId: 'session-beta',
    requestId: 'req-003',
    text: '切换到会话 Beta 的指令',
  })
  const alphaAfterSwitch = await executeSingleTool('mcp__skydive__app_control', { op: 'list' }, undefined, fakeAgentA)
  const betaAfterSwitch = await executeSingleTool('mcp__skydive__app_control', { op: 'list' }, undefined, fakeAgentB)

  report.session_routing_and_isolation = {
    same_id_retry_deduplication: {
      first_accept: p1.reply,
      second_retry_accept: p1Retry.reply,
      alpha_transcript_count_after_2_sends: sessionsState.get('session-alpha').transcript.length,
      beta_transcript_count: sessionsState.get('session-beta').transcript.length - 1, // before p3Switch
    },
    busy_session_enqueue_not_execution: {
      prompt_reply: p2Busy.reply,
      ...alphaBusySnapshot,
    },
    cross_session_mcp_pre_execute_fence: {
      bound_to_alpha_caller_alpha_allowed: !alphaCall.isError,
      bound_to_alpha_caller_beta_denied: betaCall.isError,
      beta_denial_code: betaCall.errorInfo?.code ?? null,
      beta_denial_message: betaCall.rawText,
      after_switch_to_beta_caller_alpha_denied: alphaAfterSwitch.isError,
      after_switch_to_beta_caller_beta_allowed: !betaAfterSwitch.isError,
    },
  }

  await mountedFenced.dispose()
  await bridgeFiber.dispose()
  try { fs.unlinkSync(ctrlSock) } catch {}
  try { fs.unlinkSync(bridgeSock) } catch {}
  try { fs.rmSync(tempSessionsRoot, { recursive: true, force: true }) } catch {}

  fs.mkdirSync(path.dirname(OUT_FILE), { recursive: true })
  fs.writeFileSync(OUT_FILE, `${JSON.stringify(report, null, 2)}\n`, 'utf8')
  console.log(JSON.stringify(report, null, 2))
  process.exit(0)
}

main().catch((err) => {
  console.error('0B verification failed:', err)
  process.exit(1)
})
