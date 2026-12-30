#!/usr/bin/env node
/**
 * Unit tests for @voicedesk/dsh-bridge (mock ctx + real Unix domain sockets, no third-party deps).
 * Covers both default global-session mode (allowAllSessions: true + single-writer lock + auto-routing)
 * and optional strict single-session mode (allowAllSessions: false).
 * Run: node tools/test_bridge.mjs
 */

import assert from 'node:assert/strict'
import fs from 'node:fs'
import net from 'node:net'
import path from 'node:path'
import * as bridgePlugin from '../bundles/voicedesk-dsh-bridge/index.js'

function createMockCtx() {
  const preExecuteHandlers = []
  const eventHandlers = new Map()
  const disposeCalls = []
  const transcripts = { s1: [], s2: [] }
  const promptCalls = []
  const cancelCalls = []
  const listCalls = []
  const modelSelectCalls = []
  const seenRequestIds = new Set()
  const defaultSelection = { provider: 'deepseek-account', model: 'k3.1-pro', reasoningEffort: 'high' }
  const modelSelections = { s1: null, s2: null }
  let auxiliaryService = null
  let auxiliaryAutomatic = undefined
  const sessions = [
    { sessionId: 's1', title: 'Session One', running: false },
    { sessionId: 's2', title: 'Session Two', running: true },
  ]

  const ctx = {
    get(serviceName) {
      if (serviceName === 'auxiliaryModel') return auxiliaryService
      return undefined
    },
    on(event, handler) {
      if (event === 'tools/pre-execute') {
        preExecuteHandlers.push(handler)
        return () => {
          disposeCalls.push(event)
          const idx = preExecuteHandlers.indexOf(handler)
          if (idx !== -1) preExecuteHandlers.splice(idx, 1)
        }
      }
      if (!eventHandlers.has(event)) eventHandlers.set(event, [])
      const list = eventHandlers.get(event)
      list.push(handler)
      return () => {
        disposeCalls.push(event)
        const idx = list.indexOf(handler)
        if (idx !== -1) list.splice(idx, 1)
      }
    },
    sessionController: {
      async list(params, signal) {
        listCalls.push({ params, hasSignal: signal instanceof AbortSignal })
        return { items: sessions }
      },
      async prompt(req, signal) {
        promptCalls.push({ req, hasSignal: signal instanceof AbortSignal })
        assert.ok(Object.hasOwn(transcripts, req.sessionId), `unknown mock session ${req.sessionId}`)
        if (seenRequestIds.has(req.requestId)) {
          return { accepted: true, deduplicated: true }
        }
        seenRequestIds.add(req.requestId)
        transcripts[req.sessionId].push(req.content[0]?.text)
        return { accepted: true }
      },
      cancel(req) {
        cancelCalls.push(req)
        const s = sessions.find(x => x.sessionId === req.sessionId)
        if (s) s.running = false
        return { accepted: true }
      },
      async create(req) {
        const sid = 's-created-' + (sessions.length + 1)
        sessions.push({ sessionId: sid, title: null, running: false, blank: true })
        transcripts[sid] = []
        return { sessionId: sid, agentPreset: 'standard' }
      },
      async rename(req) {
        const s = sessions.find(x => x.sessionId === req.sessionId)
        if (s) s.title = req.title
        return { title: req.title, seq: 1 }
      },
      async projections(req) {
        return {
          kind: 'sequenced',
          values: { modelSelection: { lastUsed: null, next: modelSelections[req.sessionId] ?? null } },
        }
      },
      async state(req) {
        const s = sessions.find(x => x.sessionId === req.sessionId)
        return {
          cursor: 10,
          active: true,
          running: Boolean(s?.running),
          queue: [],
          pendingInput: req.sessionId === 's1' ? ['question'] : [],
        }
      },
      async resolveAgent(sessionId) {
        assert.ok(Object.hasOwn(transcripts, sessionId), `unknown mock session ${sessionId}`)
        return {
          agent: {
            model: {
              select(selection) {
                modelSelectCalls.push({ sessionId, selection: { ...selection } })
                modelSelections[sessionId] = { ...selection }
              },
            },
          },
        }
      },
    },
    modelController: {
      async catalog() {
        return {
          ...(auxiliaryAutomatic === undefined ? {} : { auxiliaryAutomatic }),
          default: { ...defaultSelection },
          groups: [{
            id: 'deepseek-account',
            name: 'DeepSeek Account',
            models: [
              {
                id: 'k3.1-pro',
                name: 'K3.1 Pro',
                reasoning: { efforts: [{ id: 'low', name: 'Low' }, { id: 'high', name: 'High' }], defaultEffort: 'high' },
              },
              {
                id: 'k3.1-mini',
                name: 'K3.1 Mini',
                reasoning: { efforts: [{ id: 'low', name: 'Low' }, { id: 'medium', name: 'Medium' }] },
              },
            ],
          }],
          failures: [],
        }
      },
    },
    llm: {
      async resolveCallConfig(selection) {
        assert.equal(selection.provider, 'deepseek-account')
        return selection
      },
    },
  }

  function emit(event, ...args) {
    for (const h of eventHandlers.get(event) ?? []) {
      h(...args)
    }
  }

  return {
    ctx, emit, preExecuteHandlers, eventHandlers, disposeCalls, transcripts, promptCalls, cancelCalls, listCalls, sessions,
    defaultSelection, modelSelections, modelSelectCalls,
    setAuxiliaryService(svc) { auxiliaryService = svc },
    setAuxiliaryAutomatic(auto) { auxiliaryAutomatic = auto },
  }
}

async function runFence(state, sessionId, toolName = 'mcp__skydive__act', nextFn = null) {
  assert.equal(state.preExecuteHandlers.length, 1, 'expected exactly one pre-execute handler')
  let nextCalls = 0
  const nextResult = { kind: 'allow', next: true }
  const exec = sessionId === undefined
    ? { name: toolName }
    : { name: toolName, agent: { session: { id: sessionId } } }
  const result = await state.preExecuteHandlers[0](exec, async () => {
    nextCalls++
    if (nextFn) return await nextFn()
    return nextResult
  })
  return { result, nextCalls, nextResult }
}

function assertDenied(fence, expectedCode = 'DENIED') {
  assert.equal(fence.result?.kind, 'deny')
  assert.equal(typeof fence.result.reason, 'string')
  assert.deepEqual(fence.result.info, { name: 'VoiceDeskAuthError', code: expectedCode })
  assert.equal(fence.nextCalls, 0, 'next() must NOT be called on deny')
}

function assertAllowed(fence) {
  assert.equal(fence.nextCalls, 1, 'next() must be called once on allow')
  assert.deepEqual(fence.result, fence.nextResult)
}

function request(sockPath, payload, { raw = false, timeoutMs = 3000 } = {}) {
  return new Promise((resolve, reject) => {
    const conn = net.createConnection(sockPath)
    let buf = ''
    let settled = false
    const finish = (fn, val) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      fn(val)
    }
    const timer = setTimeout(() => {
      conn.destroy()
      finish(reject, new Error(`timeout waiting for reply from ${sockPath}`))
    }, timeoutMs)
    conn.setEncoding('utf8')
    conn.on('connect', () => {
      conn.write(raw ? payload : `${JSON.stringify(payload)}\n`)
    })
    conn.on('data', (chunk) => {
      buf += chunk
      const nl = buf.indexOf('\n')
      if (nl !== -1) {
        const line = buf.slice(0, nl)
        conn.end()
        conn.resume()
        try { finish(resolve, JSON.parse(line)) } catch (err) { finish(reject, err) }
      }
    })
    conn.on('error', (err) => finish(reject, err))
    conn.on('close', () => finish(reject, new Error('socket closed before reply')))
  })
}

async function waitForServer(sockPath, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs
  let lastErr
  while (Date.now() < deadline) {
    try {
      const r = await request(sockPath, { op: 'status' }, { timeoutMs: 1000 })
      if (r.ok === true) return
    } catch (err) {
      lastErr = err
    }
    await new Promise(r => setTimeout(r, 20))
  }
  throw new Error(`server did not become ready at ${sockPath}: ${lastErr?.message ?? 'timeout'}`)
}

const delay = (ms) => new Promise(r => setTimeout(r, ms))

async function main() {
  assert.equal(bridgePlugin.name, 'voicedesk-dsh-bridge')
  assert.deepEqual(bridgePlugin.inject, ['sessionController', 'modelController', 'llm', 'tools'])
  assert.equal(typeof bridgePlugin.apply, 'function')

  const tmpRoot = fs.mkdtempSync('/tmp/vd-bridge-test-')
  const sockPath = path.join(tmpRoot, 'bridge.sock')
  const state = createMockCtx()
  const runtimeErrors = []
  const onUncaught = (err) => runtimeErrors.push(err)
  process.on('uncaughtException', onUncaught)
  process.on('unhandledRejection', onUncaught)

  let dispose = null
  let failure = null
  try {
    // 1. Default mode (allowAllSessions: true) + socket mode 0600
    dispose = bridgePlugin.apply(state.ctx, { socketPath: sockPath })
    assert.equal(typeof dispose, 'function')
    await waitForServer(sockPath)
    assert.equal(fs.statSync(sockPath).mode & 0o777, 0o600)
    console.log('PASS 1: socket file permission is 0600')

    // 2. list_sessions & create_session
    const listed = await request(sockPath, { op: 'list_sessions' })
    assert.equal(listed.ok, true)
    assert.deepEqual(listed.items.map(i => ({ sessionId: i.sessionId, title: i.title, running: i.running })), [
      { sessionId: 's1', title: 'Session One', running: false },
      { sessionId: 's2', title: 'Session Two', running: true },
    ])
    const cs = await request(sockPath, { op: 'create_session', cwd: '/tmp/vd-test-cwd', title: '[VoiceDesk] 专用测试会话' })
    assert.equal(cs.ok, true)
    assert.ok(typeof cs.sessionId === 'string' && cs.sessionId.length > 0)
    console.log('PASS 2: list_sessions & create_session work')

    // 3. Default global mode: ANY valid DSH session can invoke skydive tools without prior binding,
    //    while missing session id is still denied.
    assertAllowed(await runFence(state, 's1', 'mcp__skydive__app_control'))
    assertAllowed(await runFence(state, 's2', 'mcp__skydive__act'))
    assertDenied(await runFence(state, undefined, 'mcp__skydive__act'), 'DENIED')
    console.log('PASS 3: default global mode allows any DSH session and denies missing session id')

    // 4. Single-writer lock: while s1 holds in-flight mcp__skydive__act, concurrent s2 act is BUSY
    let releaseS1
    const s1Gate = new Promise(resolve => { releaseS1 = resolve })
    const s1ActPromise = runFence(state, 's1', 'mcp__skydive__act', async () => {
      await s1Gate
      return { kind: 'allow', next: true }
    })
    await delay(10)
    assertDenied(await runFence(state, 's2', 'mcp__skydive__act'), 'BUSY')
    // Read-only observe from s2 is not blocked by act writer lock
    assertAllowed(await runFence(state, 's2', 'mcp__skydive__observe'))
    releaseS1()
    assertAllowed(await s1ActPromise)
    // After s1 finishes, s2 can act
    assertAllowed(await runFence(state, 's2', 'mcp__skydive__act'))
    console.log('PASS 4: single-writer lock blocks concurrent act from another session and releases cleanly')

    // 5. Auto-routing bind_and_prompt without sessionId routes to last active session (s2) + dedup
    const auto1 = await request(sockPath, { op: 'bind_and_prompt', requestId: 'req-auto-1', text: '三点开会' })
    const auto2 = await request(sockPath, { op: 'bind_and_prompt', requestId: 'req-auto-1', text: '三点开会' })
    assert.equal(auto1.ok, true)
    assert.equal(auto1.sessionId, 's2')
    assert.equal(auto2.sessionId, 's2')
    assert.deepEqual(state.transcripts.s2, ['三点开会'])
    console.log('PASS 5: bind_and_prompt without sessionId auto-routes to last active session with dedup')

    // 6. cancel_session without sessionId cancels running sessions
    const cancelAll = await request(sockPath, { op: 'cancel_session' })
    assert.equal(cancelAll.ok, true)
    assert.equal(cancelAll.accepted, true)
    assert.equal(state.cancelCalls.at(-1).sessionId, 's2')
    console.log('PASS 6: cancel_session without sessionId cancels active/running session')

    // 7. Non-skydive tools pass through untouched
    assertAllowed(await runFence(state, 's3', 'bash'))
    assertAllowed(await runFence(state, undefined, 'read'))
    console.log('PASS 7: non-skydive tools unaffected')

    // 8. Abrupt disconnects and error paths stay resilient
    for (let i = 0; i < 10; i++) {
      const c = net.createConnection(sockPath)
      c.on('error', () => {})
      c.on('connect', () => {
        c.write(i % 2 === 0 ? '{"op":"list_sess' : `${JSON.stringify({ op: 'list_sessions' })}\n`)
        c.destroy()
      })
    }
    await delay(80)
    assert.equal(runtimeErrors.length, 0)
    assert.equal((await request(sockPath, 'not-json\n', { raw: true })).code, 'BAD_JSON')
    assert.equal((await request(sockPath, { op: 'nope' })).code, 'UNKNOWN_OP')
    assert.equal((await request(sockPath, { op: 'list_sessions' })).ok, true)
    console.log('PASS 8: abrupt disconnects and malformed payloads handled cleanly')

    // 8A. Model directory, session-local selection and restore-default use the same auto-session route.
    const initialModel = await request(sockPath, { op: 'get_model_state' })
    assert.equal(initialModel.ok, true)
    assert.equal(initialModel.sessionId, 's2')
    assert.deepEqual(initialModel.current, state.defaultSelection)
    assert.deepEqual(initialModel.groups[0].models.map(model => model.id), ['k3.1-pro', 'k3.1-mini'])

    const switched = await request(sockPath, {
      op: 'select_model', provider: 'deepseek-account', model: 'k3.1-mini',
    })
    assert.equal(switched.ok, true)
    assert.equal(switched.sessionId, 's2')
    assert.deepEqual(switched.selected, { provider: 'deepseek-account', model: 'k3.1-mini' })
    assert.deepEqual(state.defaultSelection, { provider: 'deepseek-account', model: 'k3.1-pro', reasoningEffort: 'high' })
    assert.equal(state.modelSelections.s1, null, 'another Session must not inherit the route')

    const restored = await request(sockPath, { op: 'restore_default_model' })
    assert.equal(restored.ok, true)
    assert.deepEqual(restored.selected, state.defaultSelection)
    assert.deepEqual((await request(sockPath, { op: 'get_model_state' })).current, state.defaultSelection)

    const invalidModel = await request(sockPath, { op: 'select_model', provider: 'deepseek-account', model: 'missing' })
    assert.equal(invalidModel.ok, false)
    assert.equal(invalidModel.code, 'MODEL_UNAVAILABLE')
    assert.equal(state.modelSelectCalls.length, 2)
    assert.equal(initialModel.auxiliary, null)

    // 8A-2. Auxiliary model priority: explicit auxiliary config, automatic candidate, and fallback to default primary.
    const restoredNoAux = await request(sockPath, { op: 'restore_default_model', preferAuxiliary: true })
    assert.equal(restoredNoAux.ok, true)
    assert.equal(restoredNoAux.auxiliary, null)
    assert.deepEqual(restoredNoAux.selected, state.defaultSelection)

    state.setAuxiliaryService({
      config: {
        model: { get: () => ({ provider: 'deepseek-account', model: 'k3.1-mini' }) },
        reasoningEffort: { get: () => 'medium' },
      },
    })
    const withExplicitAux = await request(sockPath, { op: 'get_model_state' })
    assert.equal(withExplicitAux.ok, true)
    assert.deepEqual(withExplicitAux.auxiliary, { provider: 'deepseek-account', model: 'k3.1-mini', reasoningEffort: 'medium' })

    const restoredPreferAux = await request(sockPath, { op: 'restore_default_model', preferAuxiliary: true })
    assert.equal(restoredPreferAux.ok, true)
    assert.deepEqual(restoredPreferAux.selected, { provider: 'deepseek-account', model: 'k3.1-mini', reasoningEffort: 'medium' })

    const restoredPrimaryOnly = await request(sockPath, { op: 'restore_default_model' })
    assert.equal(restoredPrimaryOnly.ok, true)
    assert.deepEqual(restoredPrimaryOnly.selected, state.defaultSelection)

    // Unsupported reasoningEffort on auxiliary model is stripped cleanly instead of failing.
    state.setAuxiliaryService({
      config: {
        model: { get: () => ({ provider: 'deepseek-account', model: 'k3.1-mini' }) },
        reasoningEffort: { get: () => 'ultra-unsupported' },
      },
    })
    const withStrippedEffort = await request(sockPath, { op: 'get_model_state' })
    assert.deepEqual(withStrippedEffort.auxiliary, { provider: 'deepseek-account', model: 'k3.1-mini' })

    // Automatic auxiliary mode uses catalog.auxiliaryAutomatic when available, or returns null on 'primary'.
    state.setAuxiliaryService({
      config: {
        model: { get: () => 'automatic' },
        reasoningEffort: { get: () => undefined },
      },
    })
    state.setAuxiliaryAutomatic({ provider: 'deepseek-account', model: 'k3.1-mini' })
    const withAutoAux = await request(sockPath, { op: 'get_model_state' })
    assert.deepEqual(withAutoAux.auxiliary, { provider: 'deepseek-account', model: 'k3.1-mini' })

    state.setAuxiliaryAutomatic('primary')
    const withAutoPrimary = await request(sockPath, { op: 'get_model_state' })
    assert.equal(withAutoPrimary.auxiliary, null)

    // Unlisted explicit auxiliary model degrades to null (fallback to default primary).
    state.setAuxiliaryService({
      config: {
        model: { get: () => ({ provider: 'deepseek-account', model: 'removed-model' }) },
        reasoningEffort: { get: () => 'low' },
      },
    })
    const withUnlistedAux = await request(sockPath, { op: 'get_model_state' })
    assert.equal(withUnlistedAux.auxiliary, null)

    // Per-plugin slot preferences (auxiliary-model-voicedesk-voice): primary, explicit override, and effort override.
    state.setAuxiliaryService({
      config: {
        model: { get: () => ({ provider: 'deepseek-account', model: 'k3.1-mini' }) },
        reasoningEffort: { get: () => 'medium' },
      },
      preferences: new Map([
        ['voicedesk-voice', () => ({ model: 'primary', reasoningEffort: undefined })],
      ]),
    })
    const withSlotPrimary = await request(sockPath, { op: 'get_model_state' })
    assert.equal(withSlotPrimary.auxiliary, null)

    state.setAuxiliaryService({
      config: {
        model: { get: () => 'automatic' },
        reasoningEffort: { get: () => undefined },
      },
      preferences: new Map([
        ['voicedesk-voice', () => ({ model: { provider: 'deepseek-account', model: 'k3.1-mini' }, reasoningEffort: 'low' })],
      ]),
    })
    const withSlotExplicit = await request(sockPath, { op: 'get_model_state' })
    assert.deepEqual(withSlotExplicit.auxiliary, { provider: 'deepseek-account', model: 'k3.1-mini', reasoningEffort: 'low' })

    state.setAuxiliaryService(null)
    state.setAuxiliaryAutomatic(undefined)
    console.log('PASS 8A: model catalog, auxiliary model resolution, session-local switch and default restoration work')

    // 8B. Passive session state and steer-mode prompts target one explicit Session without cancelling others.
    const busyState = await request(sockPath, { op: 'get_session_state', sessionId: 's1' })
    assert.equal(busyState.ok, true)
    assert.equal(busyState.sessionId, 's1')
    assert.deepEqual(busyState.pendingInput, ['question'])
    const idleState = await request(sockPath, { op: 'get_session_state', sessionId: 's2' })
    assert.equal(idleState.ok, true)
    assert.equal(idleState.running, false)
    const steer = await request(sockPath, {
      op: 'bind_and_prompt', sessionId: 's2', requestId: 'req-steer-1', text: '改成蓝色', delivery: 'steer',
    })
    assert.equal(steer.ok, true)
    assert.equal(state.promptCalls.at(-1).req.mode, 'steer')
    assert.equal(state.promptCalls.at(-1).req.sessionId, 's2')
    state.sessions.find(s => s.sessionId === 's1').running = true
    state.sessions.find(s => s.sessionId === 's2').running = true
    const cancelOne = await request(sockPath, { op: 'cancel_session', sessionId: 's2' })
    assert.equal(cancelOne.ok, true)
    assert.equal(state.sessions.find(s => s.sessionId === 's2').running, false)
    assert.equal(state.sessions.find(s => s.sessionId === 's1').running, true)
    state.sessions.find(s => s.sessionId === 's1').running = false
    console.log('PASS 8B: session state, steer delivery and per-session cancel isolation work')

    // 8C. Live assistant reply streaming (`subscribe_events`), `get_session_state.assistantReply`,
    //     and dynamic active-session following when user switches sessions in DSH UI.
    const streamFrames = []
    const subConn = await new Promise((resolve, reject) => {
      const c = net.createConnection(sockPath)
      let subBuf = ''
      c.setEncoding('utf8')
      c.on('connect', () => {
        c.write(`${JSON.stringify({ op: 'subscribe_events' })}\n`)
      })
      c.on('data', (chunk) => {
        subBuf += chunk
        let nl
        while ((nl = subBuf.indexOf('\n')) !== -1) {
          const line = subBuf.slice(0, nl).trim()
          subBuf = subBuf.slice(nl + 1)
          if (!line) continue
          const parsed = JSON.parse(line)
          streamFrames.push(parsed)
          if (parsed.type === 'ready') resolve(c)
        }
      })
      c.on('error', reject)
    })

    const mockAgentS1 = { session: { id: 's1', header: { origin: null } } }
    state.emit('agent/assistant-stream', {
      agent: mockAgentS1,
      frame: { type: 'start', attemptId: 'att-1', turn: 1, step: 1, revision: 1 },
    })
    // Reasoning delta must NOT be pushed to voice/subtitle subscribers
    state.emit('agent/assistant-stream', {
      agent: mockAgentS1,
      frame: { type: 'chunk', attemptId: 'att-1', chunk: { type: 'reasoning-delta', index: 0, text: 'secret thought' } },
    })
    state.emit('agent/assistant-stream', {
      agent: mockAgentS1,
      frame: { type: 'chunk', attemptId: 'att-1', chunk: { type: 'text-delta', index: 1, text: '我已经看到' } },
    })
    state.emit('agent/assistant-stream', {
      agent: mockAgentS1,
      frame: { type: 'chunk', attemptId: 'att-1', chunk: { type: 'text-delta', index: 1, text: '右上角的设置按钮了。' } },
    })
    await delay(25)
    const midSnap = await request(sockPath, { op: 'get_session_state', sessionId: 's1' })
    assert.equal(midSnap.assistantReply.text, '我已经看到右上角的设置按钮了。')
    assert.equal(midSnap.assistantReply.streaming, true)

    state.emit('agent/assistant-stream', {
      agent: mockAgentS1,
      frame: { type: 'end', attemptId: 'att-1', revision: 4 },
    })
    await delay(25)
    const doneSnap = await request(sockPath, { op: 'get_session_state', sessionId: 's1' })
    assert.equal(doneSnap.assistantReply.streaming, false)
    assert.equal(doneSnap.assistantReply.text, '我已经看到右上角的设置按钮了。')
    assert.equal(streamFrames.some(f => f.type === 'assistant_delta' && f.delta === '我已经看到'), true)
    assert.equal(streamFrames.some(f => f.text?.includes('secret thought')), false)
    assert.equal(streamFrames.some(f => f.type === 'assistant_done' && f.sessionId === 's1'), true)

    // Dynamic session switch: if s2 gets a fresher updatedAt in DSH UI, auto-route follows s2!
    const nowTs = Date.now() + 5000
    state.sessions.find(s => s.sessionId === 's1').updatedAt = nowTs - 10000
    state.sessions.find(s => s.sessionId === 's2').updatedAt = nowTs
    const switchedState = await request(sockPath, { op: 'get_session_state' })
    assert.equal(switchedState.sessionId, 's2')
    subConn.destroy()
    console.log('PASS 8C: live assistant stream push, reasoning filter, and dynamic session following work')

    // 9. Dispose cleans socket and listener
    dispose()
    assert.equal(fs.existsSync(sockPath), false)
    assert.equal(state.preExecuteHandlers.length, 0)
    dispose = null
    console.log('PASS 9: dispose cleans socket and listener')

    // 10. Optional strict single-session mode (allowAllSessions: false) still works
    const strictSock = path.join(tmpRoot, 'strict.sock')
    const strictState = createMockCtx()
    const disposeStrict = bridgePlugin.apply(strictState.ctx, { socketPath: strictSock, allowAllSessions: false })
    await waitForServer(strictSock)
    try {
      assertDenied(await runFence(strictState, 's1', 'mcp__skydive__act'), 'DENIED')
      const noSid = await request(strictSock, { op: 'bind_and_prompt', requestId: 'r-no-sid', text: 'hi' })
      assert.equal(noSid.ok, false)
      assert.equal(noSid.code, 'INVALID_ARGS')

      const b = await request(strictSock, { op: 'bind_and_prompt', sessionId: 's1', requestId: 'r-strict-1', text: 'strict test', ttlMs: 1000 })
      assert.equal(b.ok, true)
      assertAllowed(await runFence(strictState, 's1', 'mcp__skydive__act'))
      assertDenied(await runFence(strictState, 's2', 'mcp__skydive__act'), 'DENIED')

      const realNow = Date.now
      try {
        Date.now = () => realNow() + 2000
        assertDenied(await runFence(strictState, 's1', 'mcp__skydive__act'), 'DENIED')
      } finally {
        Date.now = realNow
      }
      console.log('PASS 10: optional strict mode (allowAllSessions: false) enforces single-session isolation & TTL')
    } finally {
      disposeStrict()
    }

    // 11. Auto-routing creates a new session when DSH has 0 sessions
    const emptySock = path.join(tmpRoot, 'empty.sock')
    const emptyState = createMockCtx()
    emptyState.sessions.length = 0
    const disposeEmpty = bridgePlugin.apply(emptyState.ctx, { socketPath: emptySock })
    await waitForServer(emptySock)
    try {
      const created = await request(emptySock, { op: 'bind_and_prompt', requestId: 'req-empty-1', text: '自动新建会话测试' })
      assert.equal(created.ok, true)
      assert.ok(created.sessionId.startsWith('s-created-'))
      console.log('PASS 11: auto-routing creates a new session when none exist')
    } finally {
      disposeEmpty()
    }

    // 12. Edge-case hardening: 1 MiB payload cap, reentrant writer-lock refcounting,
    //     cancel_session does not clear active writer lock, and prompt failure rolls back state.
    const edgeSock = path.join(tmpRoot, 'edge.sock')
    const edgeState = createMockCtx()
    let shouldFailPrompt = false
    const origPrompt = edgeState.ctx.sessionController.prompt
    edgeState.ctx.sessionController.prompt = async (req, signal) => {
      if (shouldFailPrompt) throw new Error('simulated prompt rejection')
      return await origPrompt(req, signal)
    }
    const disposeEdge = bridgePlugin.apply(edgeState.ctx, { socketPath: edgeSock, allowAllSessions: false })
    await waitForServer(edgeSock)
    try {
      const hugeLine = `${JSON.stringify({ op: 'bind_and_prompt', sessionId: 's1', requestId: 'big', text: 'x'.repeat(1_050_000) })}\n`
      const hugeRes = await request(edgeSock, hugeLine, { raw: true })
      assert.equal(hugeRes.ok, false)
      assert.equal(hugeRes.code, 'PAYLOAD_TOO_LARGE')

      shouldFailPrompt = true
      const failRes = await request(edgeSock, { op: 'bind_and_prompt', sessionId: 's1', requestId: 'fail-1', text: 'will fail' })
      assert.equal(failRes.ok, false)
      assertDenied(await runFence(edgeState, 's1', 'mcp__skydive__act'), 'DENIED')
      shouldFailPrompt = false

      const okBind = await request(edgeSock, { op: 'bind_and_prompt', sessionId: 's1', requestId: 'ok-1', text: 'go' })
      assert.equal(okBind.ok, true)
      let relA, relB
      const gateA = new Promise(r => { relA = r })
      const gateB = new Promise(r => { relB = r })
      const pA = runFence(edgeState, 's1', 'mcp__skydive__act', async () => { await gateA; return { kind: 'allow', next: true } })
      const pB = runFence(edgeState, 's1', 'mcp__skydive__act', async () => { await gateB; return { kind: 'allow', next: true } })
      await delay(10)
      relA()
      assertAllowed(await pA)
      await request(edgeSock, { op: 'cancel_session', sessionId: 's1' })
      relB()
      assertAllowed(await pB)
      console.log('PASS 12: payload cap, prompt-failure rollback, and reentrant writer-lock refcounting verified')
    } finally {
      disposeEdge()
    }

    console.log('PASS ALL 14 bridge test groups')
  } catch (err) {
    failure = err
  } finally {
    if (dispose) dispose()
    process.off('uncaughtException', onUncaught)
    process.off('unhandledRejection', onUncaught)
    try { fs.rmSync(tmpRoot, { recursive: true, force: true }) } catch {}
  }

  if (failure) {
    process.stderr.write(`FAIL: ${failure?.stack ?? failure}\n`)
    process.exit(1)
  }
  process.exit(0)
}

main().catch((err) => {
  process.stderr.write(`FAIL: ${err?.stack ?? err}\n`)
  process.exit(1)
})
