/**
 * @voicedesk/dsh-bridge — Host plugin for VoiceDesk ↔ DSH integration.
 *
 * 1. Exposes an owner-only (0600) Unix domain socket (default `$DSH_HOME/state/voicedesk/bridge.sock`)
 *    so the signed VoiceDesk Swift app can list sessions, submit finalized transcripts to a target
 *    or auto-resolved active `sessionId` with `requestId` deduplication via `ctx.sessionController.prompt()`,
 *    and cancel a running turn via `ctx.sessionController.cancel()` without faking keystrokes or clipboard.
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
export const inject = ['sessionController', 'tools']

const DEFAULT_TTL_MS = 120000
const MAX_TTL_MS = 600000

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
  let activeWriterSessionId = null
  let activeWriterCount = 0
  const MAX_BUFFER_BYTES = 1024 * 1024

  const clearBinding = () => {
    authorizedSessionId = null
    bindingExpiresAt = null
    activeTaskId = null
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

      lastActiveSessionId = callerSessionId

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

  const disposeListener = () => {
    if (typeof disposePreExecute === 'function') disposePreExecute()
    else if (disposePreExecute && typeof disposePreExecute.dispose === 'function') disposePreExecute.dispose()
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
    // Prefer an actively running session first, then the most recently used session, then the first available.
    const running = items.find(i => Boolean(i.running))
    if (running?.sessionId) return running.sessionId
    if (lastActiveSessionId && items.some(i => i.sessionId === lastActiveSessionId)) {
      return lastActiveSessionId
    }
    if (items.length > 0 && items[0]?.sessionId) return items[0].sessionId
    const created = await ctx.sessionController.create({})
    return created.sessionId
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
        case 'create_session': {
          const createReq = (typeof req.cwd === 'string' && req.cwd) ? { cwd: req.cwd } : {}
          const res = await ctx.sessionController.create(createReq)
          if (typeof req.title === 'string' && req.title.trim()) {
            try { await ctx.sessionController.rename({ sessionId: res.sessionId, title: req.title.trim() }) } catch {}
          }
          lastActiveSessionId = res.sessionId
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
          const prevTaskId = activeTaskId
          const prevExpiresAt = bindingExpiresAt
          const nextExpiresAt = Date.now() + (Number.isFinite(req.ttlMs) && req.ttlMs >= 1000 ? Math.min(req.ttlMs, MAX_TTL_MS) : DEFAULT_TTL_MS)
          authorizedSessionId = targetSessionId
          lastActiveSessionId = targetSessionId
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
          if (requestedSid && requestedSid !== '*' && requestedSid !== 'auto') {
            const res = await ctx.sessionController.cancel({ sessionId: requestedSid })
            reply({ ok: true, accepted: res.accepted })
          } else {
            const resList = await ctx.sessionController.list({}, ac.signal)
            const runningIds = (resList?.items ?? []).filter(i => Boolean(i.running)).map(i => i.sessionId)
            const targets = runningIds.length > 0 ? runningIds : (lastActiveSessionId ? [lastActiveSessionId] : [])
            let anyAccepted = false
            for (const sid of targets) {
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
    for (const conn of sockets) {
      try { conn.destroy() } catch {}
    }
    sockets.clear()
    try { server.close() } catch {}
    try { unlinkSync(socketPath) } catch {}
  }
}
