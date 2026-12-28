/**
 * @voicedesk/dsh-bridge — Host plugin draft for Appendix C1/C2.
 *
 * 1. Exposes an owner-only (0600) Unix domain socket `$DSH_HOME/state/voicedesk/bridge.sock`
 *    so the signed VoiceDesk Swift app can list sessions, submit finalized transcripts to an
 *    explicitly bound `sessionId` with `requestId` deduplication via `ctx.sessionController.prompt()`,
 *    and cancel a running turn via `ctx.sessionController.cancel()` without faking keystrokes or clipboard.
 * 2. Registers a `tools/pre-execute` waterfall listener (`ctx.on('tools/pre-execute', ...)`) that checks
 *    `exec.agent?.session.id` whenever any `mcp__skydive__*` tool is called, rejecting cross-session
 *    calls before they ever reach the shared stdio MCP server.
 */

import { createServer } from 'node:net'
import { chmodSync, mkdirSync, unlinkSync } from 'node:fs'
import { dirname } from 'node:path'

export const name = 'voicedesk-dsh-bridge'
export const inject = ['sessionController', 'tools']

export function apply(ctx, config = {}) {
  const socketPath = config.socketPath
  let authorizedSessionId = null

  // Enforce session-to-MCP isolation before shared stdio dispatch (Appendix A1.2 & C1).
  const disposePreExecute = ctx.on('tools/pre-execute', async (exec, next) => {
    if (typeof exec.name === 'string' && exec.name.startsWith('mcp__skydive__')) {
      const callerSessionId = exec.agent?.session?.id
      if (!callerSessionId || (authorizedSessionId !== null && callerSessionId !== authorizedSessionId)) {
        return {
          kind: 'deny',
          reason: `skydive tool denied: session "${callerSessionId ?? 'unknown'}" does not hold the active VoiceDesk task binding`,
          info: { name: 'VoiceDeskAuthError', code: 'DENIED' },
        }
      }
    }
    return next()
  })

  if (!socketPath) {
    return () => {
      disposePreExecute()
    }
  }

  mkdirSync(dirname(socketPath), { recursive: true, mode: 0o700 })
  try { unlinkSync(socketPath) } catch {}

  const server = createServer((conn) => {
    let buf = ''
    conn.setEncoding('utf8')
    conn.on('data', (chunk) => {
      buf += chunk
      let nl
      while ((nl = buf.indexOf('\n')) !== -1) {
        const line = buf.slice(0, nl).trim()
        buf = buf.slice(nl + 1)
        if (!line) continue
        void handleCommand(line, conn)
      }
    })
  })

  async function handleCommand(line, conn) {
    const reply = (obj) => {
      if (!conn.destroyed) conn.write(`${JSON.stringify(obj)}\n`)
    }
    let req
    try {
      req = JSON.parse(line)
    } catch {
      reply({ ok: false, code: 'BAD_JSON' })
      return
    }
    const ac = new AbortController()
    try {
      switch (req.op) {
        case 'list_sessions': {
          const res = await ctx.sessionController.list({}, ac.signal)
          reply({ ok: true, items: res.items.map(i => ({ sessionId: i.sessionId, title: i.title, running: i.running })) })
          break
        }
        case 'bind_and_prompt': {
          if (!req.sessionId || !req.requestId || typeof req.text !== 'string' || !req.text.trim()) {
            reply({ ok: false, code: 'INVALID_ARGS' })
            return
          }
          authorizedSessionId = req.sessionId
          const res = await ctx.sessionController.prompt({
            sessionId: req.sessionId,
            requestId: req.requestId,
            content: [{ type: 'text', text: req.text }],
            delivery: req.delivery ?? 'queue',
          }, ac.signal)
          reply({ ok: true, accepted: res.accepted, sessionId: req.sessionId, requestId: req.requestId })
          break
        }
        case 'cancel_session': {
          authorizedSessionId = null
          const res = ctx.sessionController.cancel({ sessionId: req.sessionId })
          reply({ ok: true, accepted: res.accepted })
          break
        }
        default:
          reply({ ok: false, code: 'UNKNOWN_OP' })
      }
    } catch (err) {
      reply({ ok: false, code: err?.code ?? 'BRIDGE_ERROR', message: String(err?.message ?? err) })
    }
  }

  server.listen(socketPath, () => {
    try { chmodSync(socketPath, 0o600) } catch {}
  })

  return () => {
    disposePreExecute()
    server.close()
    try { unlinkSync(socketPath) } catch {}
  }
}
