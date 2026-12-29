/**
 * @voicedesk/dsh-bridge — Host plugin for VoiceDesk ↔ DSH integration.
 *
 * 1. Exposes an owner-only (0600) Unix domain socket (default `$DSH_HOME/state/voicedesk/bridge.sock`)
 *    so the signed VoiceDesk Swift app can list sessions, dynamically follow the latest active session,
 *    submit finalized transcripts via `ctx.sessionController.prompt()` with `requestId` deduplication,
 *    cancel a running turn via `ctx.sessionController.cancel()`, and subscribe to real-time streaming
 *    assistant replies (`subscribe_events`) for live capsule subtitles and local TTS voice responses.
 * 2. Registers a `tools/pre-execute` waterfall listener (`ctx.on('tools/pre-execute', ...)`) that:
 *    - By default (`allowAllSessions: true`), allows any DSH session to invoke `mcp__skydive__*` tools
 *      (relying on VoiceDesk's window lease, whitelist, and cancellation gate), while enforcing a
 *      single-writer lock so two concurrent DSH sessions cannot execute `mcp__skydive__act` at the same time.
 *    - When configured with `allowAllSessions: false`, enforces strict single-session binding + lease TTL.
 */

import { createServer } from 'node:net'
import { chmodSync, mkdirSync, unlinkSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { homedir } from 'node:os'

export const name = 'voicedesk-dsh-bridge'
export const inject = ['sessionController', 'modelController', 'llm', 'tools']

const DEFAULT_TTL_MS = 120000
const MAX_TTL_MS = 600000
const MAX_STORED_REPLY_CHARS = 8000

function extractTextFromBlocks(blocks) {
  if (!Array.isArray(blocks)) return ''
  const parts = []
  for (const block of blocks) {
    if (block && block.type === 'text' && typeof block.text === 'string' && block.text) {
      parts.push(block.text)
    }
  }
  return parts.join('\n').trim()
}

export function apply(ctx, config = {}) {
  const allowAllSessions = config.allowAllSessions !== false
  const socketPath = config.disableSocket === true
    ? null
    : (config.socketPath || process.env.VOICEDESK_BRIDGE_SOCKET
      || join(process.env.DSH_HOME || join(homedir(), '.dsh'), 'state', 'voicedesk', 'bridge.sock'))

  let authorizedSessionId = null
  let bindingExpiresAt = null
  let activeTaskId = null
  let lastActiveSessionId = null
  let lastActiveTouchedAt = 0
  let activeWriterSessionId = null
  let activeWriterCount = 0
  let replySeqCounter = 0
  const assistantReplies = new Map()
  const eventSubscribers = new Set()
  const extraDisposers = []
  const MAX_BUFFER_BYTES = 1024 * 1024

  const touchActiveSession = (sessionId) => {
    if (typeof sessionId === 'string' && sessionId) {
      lastActiveSessionId = sessionId
      lastActiveTouchedAt = Date.now()
    }
  }

  const clearBinding = () => {
    authorizedSessionId = null
    bindingExpiresAt = null
    activeTaskId = null
  }

  const broadcastEvent = (payload) => {
    if (eventSubscribers.size === 0) return
    const line = `${JSON.stringify({ ok: true, ...payload })}\n`
    for (const sub of eventSubscribers) {
      try {
        if (!sub.destroyed && !sub.writableEnded) {
          sub.write(line)
        } else {
          eventSubscribers.delete(sub)
        }
      } catch {
        eventSubscribers.delete(sub)
      }
    }
  }

  const trimReplyText = (text) => {
    if (text.length <= MAX_STORED_REPLY_CHARS) return text
    return text.slice(text.length - MAX_STORED_REPLY_CHARS)
  }

  const registerOptionalListener = (eventName, handler) => {
    try {
      const disp = ctx.on(eventName, handler, { global: true })
      if (typeof disp === 'function') extraDisposers.push(disp)
      else if (disp && typeof disp.dispose === 'function') extraDisposers.push(() => disp.dispose())
    } catch {
      // Optional event hooks may not exist in minimal unit-test mocks.
    }
  }

  // Enforce either global-session single-writer protection (default) or strict single-session binding.
  const disposePreExecute = ctx.on('tools/pre-execute', async (exec, next) => {
    if (typeof exec?.name === 'string' && exec.name.startsWith('mcp__skydive__')) {
      const callerSessionId = exec.agent?.session?.id
      if (!callerSessionId) {
        return {
          kind: 'deny',
          reason: 'skydive tool denied: missing caller DSH session id',
          info: { name: 'VoiceDeskAuthError', code: 'DENIED' },
        }
      }

      if (!allowAllSessions) {
        const expired = bindingExpiresAt !== null && Date.now() > bindingExpiresAt
        if (!authorizedSessionId || callerSessionId !== authorizedSessionId || expired) {
          if (expired) clearBinding()
          return {
            kind: 'deny',
            reason: `skydive tool denied: session "${callerSessionId}" does not hold the active VoiceDesk task binding`,
            info: { name: 'VoiceDeskAuthError', code: 'DENIED' },
          }
        }
      }

      touchActiveSession(callerSessionId)

      // Single-writer lock across concurrent DSH sessions for desktop action execution (refcounted for reentrancy).
      if (exec.name === 'mcp__skydive__act') {
        if (activeWriterSessionId && activeWriterSessionId !== callerSessionId) {
          return {
            kind: 'deny',
            reason: `skydive act denied: another session ("${activeWriterSessionId}") currently holds the desktop writer lock`,
            info: { name: 'VoiceDeskAuthError', code: 'BUSY' },
          }
        }
        activeWriterSessionId = callerSessionId
        activeWriterCount += 1
        try {
          return await next()
        } finally {
          activeWriterCount = Math.max(0, activeWriterCount - 1)
          if (activeWriterCount === 0 && activeWriterSessionId === callerSessionId) {
            activeWriterSessionId = null
          }
        }
      }
    }
    return next()
  })

  // Subscribe to DSH live assistant token stream for real-time subtitles & local TTS voice reply.
  registerOptionalListener('agent/assistant-stream', (payload) => {
    const agent = payload?.agent
    const frame = payload?.frame
    const sid = agent?.session?.id
    if (typeof sid !== 'string' || !sid || !frame || typeof frame !== 'object') return
    if (agent?.session?.header?.origin === 'subagent') return

    touchActiveSession(sid)
    const now = Date.now()

    if (frame.type === 'start') {
      const prev = assistantReplies.get(sid)
      if (prev && prev.streaming && prev.text) {
        prev.streaming = false
        prev.updatedAt = now
        broadcastEvent({
          type: 'assistant_done',
          sessionId: sid,
          seq: prev.seq,
          text: prev.text,
          streaming: false,
          updatedAt: now,
        })
      }
      const next = {
        seq: ++replySeqCounter,
        attemptId: frame.attemptId ?? null,
        text: '',
        streaming: true,
        updatedAt: now,
      }
      assistantReplies.set(sid, next)
      return
    }

    if (frame.type === 'chunk') {
      const chunk = frame.chunk
      if (!chunk || chunk.type !== 'text-delta' || typeof chunk.text !== 'string' || chunk.text.length === 0) {
        return
      }
      let current = assistantReplies.get(sid)
      if (!current || !current.streaming || (frame.attemptId && current.attemptId && current.attemptId !== frame.attemptId)) {
        current = {
          seq: ++replySeqCounter,
          attemptId: frame.attemptId ?? null,
          text: '',
          streaming: true,
          updatedAt: now,
        }
        assistantReplies.set(sid, current)
      }
      current.text = trimReplyText(current.text + chunk.text)
      current.streaming = true
      current.updatedAt = now
      broadcastEvent({
        type: 'assistant_delta',
        sessionId: sid,
        seq: current.seq,
        delta: chunk.text,
        text: current.text,
        streaming: true,
        updatedAt: now,
      })
      return
    }

    if (frame.type === 'end') {
      const current = assistantReplies.get(sid)
      if (current && current.streaming) {
        current.streaming = false
        current.updatedAt = now
        if (current.text) {
          broadcastEvent({
            type: 'assistant_done',
            sessionId: sid,
            seq: current.seq,
            text: current.text,
            streaming: false,
            updatedAt: now,
          })
        }
      }
    }
  })

  // Track user/assistant committed events so non-streamed messages and session switches in DSH UI stay in sync.
  registerOptionalListener('session/event', (session, event) => {
    const sid = session?.id
    if (typeof sid !== 'string' || !sid || !event || typeof event !== 'object') return
    if (session?.header?.origin === 'subagent') return

    if (event.type === 'user/message') {
      touchActiveSession(sid)
      broadcastEvent({
        type: 'session_switched',
        sessionId: sid,
        updatedAt: Date.now(),
      })
      return
    }

    if (event.type === 'assistant/message') {
      touchActiveSession(sid)
      const committedText = trimReplyText(extractTextFromBlocks(event.data?.message?.content))
      if (!committedText) return
      const now = Date.now()
      const current = assistantReplies.get(sid)
      if (current && (current.text === committedText || committedText.endsWith(current.text)) && !current.streaming) {
        return
      }
      const seq = current && current.streaming ? current.seq : ++replySeqCounter
      const finalized = {
        seq,
        attemptId: null,
        text: committedText,
        streaming: false,
        updatedAt: now,
      }
      assistantReplies.set(sid, finalized)
      broadcastEvent({
        type: 'assistant_done',
        sessionId: sid,
        seq: finalized.seq,
        text: finalized.text,
        streaming: false,
        updatedAt: now,
      })
    }
  })

  const disposeListener = () => {
    if (typeof disposePreExecute === 'function') disposePreExecute()
    else if (disposePreExecute && typeof disposePreExecute.dispose === 'function') disposePreExecute.dispose()
    for (const fn of extraDisposers.splice(0).reverse()) {
      try { fn() } catch {}
    }
  }

  if (!socketPath) {
    return disposeListener
  }

  mkdirSync(dirname(socketPath), { recursive: true, mode: 0o700 })
  try { unlinkSync(socketPath) } catch {}

  const sockets = new Set()

  async function resolveAutoSessionId(signal) {
    const res = await ctx.sessionController.list({}, signal)
    const items = res?.items ?? []
    // 1. Prefer an actively running session first.
    const running = items.find(i => Boolean(i.running))
    if (running?.sessionId) return running.sessionId

    // 2. When sessions carry real `updatedAt` timestamps (DSH sorts newest-first, or user switched session in UI),
    //    pick whichever was active more recently between the list's newest session and `lastActiveSessionId`.
    let newestItem = null
    for (const item of items) {
      if (item?.sessionId && typeof item.updatedAt === 'number' && Number.isFinite(item.updatedAt)) {
        if (!newestItem || item.updatedAt > newestItem.updatedAt) newestItem = item
      }
    }
    if (newestItem) {
      if (lastActiveSessionId
        && items.some(i => i.sessionId === lastActiveSessionId)
        && lastActiveTouchedAt >= newestItem.updatedAt) {
        return lastActiveSessionId
      }
      return newestItem.sessionId
    }

    // 3. Fallback when items do not expose `updatedAt`: last active session, then first available, then auto-create.
    if (lastActiveSessionId && items.some(i => i.sessionId === lastActiveSessionId)) {
      return lastActiveSessionId
    }
    if (items.length > 0 && items[0]?.sessionId) return items[0].sessionId
    const created = await ctx.sessionController.create({})
    return created.sessionId
  }

  async function resolveModelSessionId(req, signal) {
    const requested = typeof req.sessionId === 'string' ? req.sessionId.trim() : ''
    if (requested && requested !== '*' && requested !== 'auto') return requested
    if (!allowAllSessions) {
      const err = new Error('sessionId is required when allowAllSessions is false')
      err.code = 'INVALID_ARGS'
      throw err
    }
    return resolveAutoSessionId(signal)
  }

  async function readModelState(sessionId, signal) {
    const [catalog, projection] = await Promise.all([
      ctx.modelController.catalog(),
      ctx.sessionController.projections({ sessionId }, signal),
    ])
    const recorded = projection?.values?.modelSelection?.next
    return {
      sessionId,
      current: { ...(recorded ?? catalog.default) },
      default: { ...catalog.default },
      groups: catalog.groups,
      failures: catalog.failures,
    }
  }

  async function applyModelSelection(sessionId, selection, catalog) {
    const group = catalog.groups.find(candidate => candidate.id === selection.provider)
    const listed = group?.models.some(candidate => candidate.id === selection.model)
    if (!group || !listed) {
      const err = new Error(`model "${selection.provider}/${selection.model}" is unavailable`)
      err.code = 'MODEL_UNAVAILABLE'
      throw err
    }
    const selected = {
      provider: selection.provider,
      model: selection.model,
      ...(typeof selection.reasoningEffort === 'string' && selection.reasoningEffort
        ? { reasoningEffort: selection.reasoningEffort }
        : {}),
    }
    await ctx.llm.resolveCallConfig(selected)
    const resolved = await ctx.sessionController.resolveAgent(sessionId)
    if ('error' in resolved) throw resolved.error
    // Session-only selection: unlike sessionController.selectModel, do not rewrite the deployment default.
    resolved.agent.model.select(selected)
    return selected
  }

  function serializeAssistantReply(sessionId) {
    const entry = assistantReplies.get(sessionId)
    if (!entry || !entry.text) return null
    return {
      seq: entry.seq,
      text: entry.text,
      streaming: Boolean(entry.streaming),
      updatedAt: entry.updatedAt,
    }
  }

  async function handleCommand(line, conn, activeControllers) {
    const reply = (obj) => {
      try {
        if (!conn.destroyed && !conn.writableEnded) conn.write(`${JSON.stringify(obj)}\n`)
      } catch {}
    }
    let req
    try {
      req = JSON.parse(line)
    } catch {
      reply({ ok: false, code: 'BAD_JSON', message: 'invalid JSON payload' })
      return
    }
    const ac = new AbortController()
    activeControllers.add(ac)
    try {
      if (!req || typeof req !== 'object') {
        reply({ ok: false, code: 'INVALID_ARGS', message: 'request must be a JSON object' })
        return
      }
      switch (req.op) {
        case 'subscribe_events': {
          eventSubscribers.add(conn)
          reply({
            ok: true,
            type: 'ready',
            lastActiveSessionId,
          })
          break
        }
        case 'create_session': {
          const createReq = (typeof req.cwd === 'string' && req.cwd) ? { cwd: req.cwd } : {}
          const res = await ctx.sessionController.create(createReq)
          if (typeof req.title === 'string' && req.title.trim()) {
            try { await ctx.sessionController.rename({ sessionId: res.sessionId, title: req.title.trim() }) } catch {}
          }
          touchActiveSession(res.sessionId)
          reply({ ok: true, sessionId: res.sessionId, agentPreset: res.agentPreset ?? null })
          break
        }
        case 'list_sessions': {
          const res = await ctx.sessionController.list({}, ac.signal)
          reply({
            ok: true,
            items: (res?.items ?? []).map(i => ({
              sessionId: i.sessionId,
              title: i?.projections?.values?.title ?? i.title ?? null,
              running: Boolean(i.running),
              blank: Boolean(i.blank),
              cwd: i.cwd ?? null,
              updatedAt: typeof i.updatedAt === 'number' ? i.updatedAt : null,
            })),
          })
          break
        }
        case 'status': {
          const strictBindingActive = Boolean(authorizedSessionId && bindingExpiresAt && Date.now() <= bindingExpiresAt)
          reply({
            ok: true,
            allowAllSessions,
            authorizedSessionId,
            activeTaskId,
            bindingExpiresAt,
            bindingActive: allowAllSessions || strictBindingActive,
            lastActiveSessionId,
            activeWriterSessionId,
          })
          break
        }
        case 'get_model_state': {
          const targetSessionId = await resolveModelSessionId(req, ac.signal)
          reply({ ok: true, ...await readModelState(targetSessionId, ac.signal) })
          break
        }
        case 'get_session_state': {
          const targetSessionId = await resolveModelSessionId(req, ac.signal)
          const state = await ctx.sessionController.state({ sessionId: targetSessionId }, ac.signal)
          reply({
            ok: true,
            sessionId: targetSessionId,
            cursor: state.cursor ?? 0,
            active: Boolean(state.active),
            running: Boolean(state.running),
            queueCount: Array.isArray(state.queue) ? state.queue.length : 0,
            pendingInput: Array.isArray(state.pendingInput) ? state.pendingInput : [],
            assistantReply: serializeAssistantReply(targetSessionId),
          })
          break
        }
        case 'select_model': {
          if (typeof req.provider !== 'string' || !req.provider.trim()
            || typeof req.model !== 'string' || !req.model.trim()
            || (req.reasoningEffort !== undefined
              && (typeof req.reasoningEffort !== 'string' || !req.reasoningEffort.trim()))) {
            reply({ ok: false, code: 'INVALID_ARGS', message: 'provider, model and optional reasoningEffort must be non-empty strings' })
            return
          }
          const targetSessionId = await resolveModelSessionId(req, ac.signal)
          const catalog = await ctx.modelController.catalog()
          const selected = await applyModelSelection(targetSessionId, {
            provider: req.provider.trim(),
            model: req.model.trim(),
            ...(req.reasoningEffort === undefined ? {} : { reasoningEffort: req.reasoningEffort.trim() }),
          }, catalog)
          reply({ ok: true, sessionId: targetSessionId, selected, default: { ...catalog.default } })
          break
        }
        case 'restore_default_model': {
          const targetSessionId = await resolveModelSessionId(req, ac.signal)
          const catalog = await ctx.modelController.catalog()
          const selected = await applyModelSelection(targetSessionId, catalog.default, catalog)
          reply({ ok: true, sessionId: targetSessionId, selected, default: { ...catalog.default } })
          break
        }
        case 'bind_and_prompt': {
          if (typeof req.requestId !== 'string' || !req.requestId
            || typeof req.text !== 'string' || !req.text.trim()) {
            reply({ ok: false, code: 'INVALID_ARGS', message: 'requestId and non-empty text are required' })
            return
          }
          let targetSessionId = typeof req.sessionId === 'string' ? req.sessionId.trim() : ''
          if (!targetSessionId || targetSessionId === '*' || targetSessionId === 'auto') {
            if (!allowAllSessions) {
              reply({ ok: false, code: 'INVALID_ARGS', message: 'sessionId is required when allowAllSessions is false' })
              return
            }
            targetSessionId = await resolveAutoSessionId(ac.signal)
          }
          const prevAuthorized = authorizedSessionId
          const prevLastActive = lastActiveSessionId
          const prevLastTouchedAt = lastActiveTouchedAt
          const prevTaskId = activeTaskId
          const prevExpiresAt = bindingExpiresAt
          const nextExpiresAt = Date.now() + (Number.isFinite(req.ttlMs) && req.ttlMs >= 1000 ? Math.min(req.ttlMs, MAX_TTL_MS) : DEFAULT_TTL_MS)
          authorizedSessionId = targetSessionId
          touchActiveSession(targetSessionId)
          activeTaskId = typeof req.taskId === 'string' ? req.taskId : null
          bindingExpiresAt = nextExpiresAt
          // Live DSH SessionPromptRequest uses `mode` ('queue' | 'steer'); accept legacy `delivery` as hint.
          const deliveryHint = typeof req.mode === 'string' ? req.mode : req.delivery
          const mode = deliveryHint === 'steer' ? 'steer' : 'queue'
          let res
          try {
            res = await ctx.sessionController.prompt({
              sessionId: targetSessionId,
              requestId: req.requestId,
              mode,
              content: [{ type: 'text', text: req.text }],
            }, ac.signal)
          } catch (promptErr) {
            // Roll back binding state if prompt submission failed.
            authorizedSessionId = prevAuthorized
            lastActiveSessionId = prevLastActive
            lastActiveTouchedAt = prevLastTouchedAt
            activeTaskId = prevTaskId
            bindingExpiresAt = prevExpiresAt
            throw promptErr
          }
          reply({ ok: true, accepted: res.accepted, sessionId: targetSessionId, requestId: req.requestId, bindingExpiresAt })
          break
        }
        case 'cancel_session': {
          clearBinding()
          // Do NOT force-clear activeWriterSessionId here; let the in-flight tools/pre-execute finally block release it safely.
          const requestedSid = typeof req.sessionId === 'string' ? req.sessionId.trim() : ''
          const finalizeStreamingReplyOnCancel = (sid) => {
            const cur = assistantReplies.get(sid)
            if (cur && cur.streaming) {
              cur.streaming = false
              cur.updatedAt = Date.now()
            }
          }
          if (requestedSid && requestedSid !== '*' && requestedSid !== 'auto') {
            finalizeStreamingReplyOnCancel(requestedSid)
            const res = await ctx.sessionController.cancel({ sessionId: requestedSid })
            reply({ ok: true, accepted: res.accepted })
          } else {
            const resList = await ctx.sessionController.list({}, ac.signal)
            const runningIds = (resList?.items ?? []).filter(i => Boolean(i.running)).map(i => i.sessionId)
            const targets = runningIds.length > 0 ? runningIds : (lastActiveSessionId ? [lastActiveSessionId] : [])
            let anyAccepted = false
            for (const sid of targets) {
              finalizeStreamingReplyOnCancel(sid)
              try {
                const res = await ctx.sessionController.cancel({ sessionId: sid })
                if (res?.accepted) anyAccepted = true
              } catch {}
            }
            reply({ ok: true, accepted: anyAccepted || targets.length === 0 })
          }
          break
        }
        default:
          reply({ ok: false, code: 'UNKNOWN_OP' })
      }
    } catch (err) {
      reply({ ok: false, code: err?.code ?? 'BRIDGE_ERROR', message: String(err?.message ?? err) })
    } finally {
      activeControllers.delete(ac)
    }
  }

  const server = createServer((conn) => {
    sockets.add(conn)
    const activeControllers = new Set()
    let buf = ''
    let chain = Promise.resolve()
    conn.setEncoding('utf8')
    conn.on('error', () => {})
    conn.on('close', () => {
      sockets.delete(conn)
      eventSubscribers.delete(conn)
      for (const ac of activeControllers) {
        try { ac.abort() } catch {}
      }
      activeControllers.clear()
    })
    conn.on('data', (chunk) => {
      buf += chunk
      if (Buffer.byteLength(buf, 'utf8') > MAX_BUFFER_BYTES) {
        try {
          if (!conn.destroyed && !conn.writableEnded) {
            conn.write(`${JSON.stringify({ ok: false, code: 'PAYLOAD_TOO_LARGE', message: 'command line exceeds 1 MiB limit' })}\n`)
          }
        } catch {}
        conn.destroy()
        return
      }
      let nl
      while ((nl = buf.indexOf('\n')) !== -1) {
        const line = buf.slice(0, nl).trim()
        buf = buf.slice(nl + 1)
        if (!line) continue
        chain = chain
          .then(() => handleCommand(line, conn, activeControllers))
          .catch((err) => {
            try {
              if (!conn.destroyed && !conn.writableEnded) {
                conn.write(`${JSON.stringify({ ok: false, code: 'BRIDGE_ERROR', message: String(err?.message ?? err) })}\n`)
              }
            } catch {}
          })
      }
    })
  })

  server.on('error', (err) => {
    try { process.stderr.write(`[voicedesk-dsh-bridge] server error: ${String(err?.message ?? err)}\n`) } catch {}
  })

  // Create socket with owner-only permissions from the first instant (close umask TOCTOU window).
  const prevUmask = process.umask(0o177)
  try {
    server.listen(socketPath)
  } finally {
    process.umask(prevUmask)
  }
  try { chmodSync(socketPath, 0o600) } catch {}

  let disposed = false
  return () => {
    if (disposed) return
    disposed = true
    disposeListener()
    eventSubscribers.clear()
    for (const conn of sockets) {
      try { conn.destroy() } catch {}
    }
    sockets.clear()
    try { server.close() } catch {}
    try { unlinkSync(socketPath) } catch {}
  }
}
