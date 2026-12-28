#!/usr/bin/env node
/**
 * VoiceDesk Phase 1 / Phase 0C-0D core real-window verification.
 *
 * Uses NO AppleScript / Apple Events (avoids TCC -10004 Automation prompts):
 * - Real `VoiceDesk --mcp-stdio --control-socket <sock>` subprocess (pure MCP JSON-RPC stdio).
 * - Real persistent lease-holding Unix socket connection (tests 断连即停 for real).
 * - Real `bundles/voicedesk-dsh-bridge/index.js` plugin over its 0600 Unix socket (mock sessionController twin).
 * - Independent window activation (`--activate-window`) and independent read-only AX verifier dump (`--dump-ax-window`).
 * - Isolated TextEdit instance (`open -n`) and isolated Edge browser process (`--user-data-dir=/tmp/...`) that never touch user data.
 * - Local HTML pages enforce strict CSP (`connect-src 'none'`, `form-action 'none'`, `default-src 'none'`) so search never leaves the machine.
 */

import { spawn, execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import net from 'node:net'
import crypto from 'node:crypto'
import http from 'node:http'
import { performance } from 'node:perf_hooks'
import { pathToFileURL } from 'node:url'

const ROOT_DIR = path.resolve(import.meta.dirname, '..')
const VOICEDESK_BIN = process.env.VOICEDESK_BIN || path.join(ROOT_DIR, 'build', 'VoiceDesk.app', 'Contents', 'MacOS', 'VoiceDesk')
const EDGE_BIN = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge'
const OUT_FILE = process.env.OUT_FILE || path.join(ROOT_DIR, 'evidence', 'mvp_real_verification.json')

const sleep = (ms) => new Promise(r => setTimeout(r, ms))

function assert(cond, msg) {
  if (!cond) throw new Error(`ASSERT FAILED: ${msg}`)
}

function runCli(args, timeoutMs = 10000) {
  const out = execFileSync(VOICEDESK_BIN, args, { encoding: 'utf8', timeout: timeoutMs, stdio: ['ignore', 'pipe', 'pipe'] })
  return JSON.parse(out)
}

function pgrepExact(name) {
  try {
    return execFileSync('pgrep', ['-x', name], { encoding: 'utf8' }).trim().split('\n').filter(Boolean).map(Number)
  } catch {
    return []
  }
}

function pgrepPattern(pattern) {
  try {
    return execFileSync('pgrep', ['-f', pattern], { encoding: 'utf8' })
      .trim().split('\n').filter(Boolean).map(Number)
      .filter(p => p !== process.pid && p !== process.ppid)
  } catch {
    return []
  }
}

function killPids(pids, signal = 'SIGKILL') {
  for (const p of [...new Set(pids)]) {
    if (!Number.isInteger(p) || p <= 1 || p === process.pid) continue
    try { process.kill(p, signal) } catch {}
  }
}

async function waitFor(condFn, timeoutMs = 10000, intervalMs = 100, label = 'condition') {
  const t0 = performance.now()
  while (performance.now() - t0 < timeoutMs) {
    const v = await condFn()
    if (v) return v
    await sleep(intervalMs)
  }
  throw new Error(`Timed out waiting for ${label} (${timeoutMs} ms)`)
}

function connectSocketLineClient(socketPath) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection(socketPath)
    sock.setEncoding('utf8')
    let buf = ''
    const queue = []
    const pending = []
    sock.on('data', chunk => {
      buf += chunk
      let nl
      while ((nl = buf.indexOf('\n')) !== -1) {
        const line = buf.slice(0, nl).trim()
        buf = buf.slice(nl + 1)
        if (!line) continue
        const parsed = JSON.parse(line)
        if (queue.length) {
          const r = queue.shift()
          clearTimeout(r.timer)
          r.resolve(parsed)
        } else {
          pending.push(parsed)
        }
      }
    })
    sock.once('connect', () => {
      resolve({
        request(payload, timeoutMs = 5000) {
          return new Promise((res, rej) => {
            const timer = setTimeout(() => rej(new Error(`socket request timeout for ${payload.op}`)), timeoutMs)
            const item = { resolve: res, rej, timer }
            if (pending.length) {
              clearTimeout(timer)
              res(pending.shift())
            } else {
              queue.push(item)
            }
            sock.write(`${JSON.stringify(payload)}\n`)
          })
        },
        destroy() { sock.destroy() },
        end() { sock.end() },
      })
    })
    sock.once('error', reject)
  })
}

class McpStdioClient {
  constructor(args, cwd = ROOT_DIR) {
    this.proc = spawn(VOICEDESK_BIN, args, { cwd, stdio: ['pipe', 'pipe', 'pipe'] })
    this.buf = ''
    this.nextId = 1
    this.pending = new Map()
    this.stderrLines = []
    this.proc.stdout.setEncoding('utf8')
    this.proc.stdout.on('data', chunk => {
      this.buf += chunk
      let nl
      while ((nl = this.buf.indexOf('\n')) !== -1) {
        const line = this.buf.slice(0, nl).trim()
        this.buf = this.buf.slice(nl + 1)
        if (!line) continue
        const msg = JSON.parse(line)
        if (msg.id !== undefined && this.pending.has(msg.id)) {
          const p = this.pending.get(msg.id)
          this.pending.delete(msg.id)
          clearTimeout(p.timer)
          p.resolve(msg)
        }
      }
    })
    this.proc.stderr.setEncoding('utf8')
    this.proc.stderr.on('data', c => {
      this.stderrLines.push(String(c).slice(0, 200))
      if (this.stderrLines.length > 50) this.stderrLines.shift()
    })
  }

  request(method, params = {}, timeoutMs = 20000) {
    const id = this.nextId++
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id)
        reject(new Error(`MCP request ${method} (${id}) timed out; stderr=${JSON.stringify(this.stderrLines.slice(-3))}`))
      }, timeoutMs)
      this.pending.set(id, { resolve, reject, timer })
      this.proc.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`)
    })
  }

  notify(method, params = {}) {
    this.proc.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method, params })}\n`)
  }

  async callTool(name, args, timeoutMs = 20000) {
    const res = await this.request('tools/call', { name, arguments: args }, timeoutMs)
    if (res.error) throw new Error(`MCP error ${JSON.stringify(res.error)}`)
    const text = (res.result?.content ?? []).map(c => c.text ?? '').join('\n')
    let parsed = null
    try { parsed = JSON.parse(text) } catch {}
    return { isError: Boolean(res.result?.isError), text, parsed, raw: res }
  }

  close() {
    try { this.proc.stdin.end() } catch {}
    setTimeout(() => { try { this.proc.kill('SIGKILL') } catch {} }, 800).unref()
  }
}

function findWindowByPid(windowsPayload, pid) {
  return windowsPayload.windows.find(w => w.ownerPid === pid)
}

async function activateWindow(pid, windowId) {
  execFileSync(VOICEDESK_BIN, ['--activate-window', String(pid), String(windowId)], { stdio: 'ignore', timeout: 5000 })
}

async function ensureFrontmost(pid, windowId) {
  for (let i = 0; i < 20; i++) {
    const info = runCli(['--list-windows'])
    if (info.frontmost_pid === pid) return true
    await activateWindow(pid, windowId)
    await sleep(200)
  }
  const info = runCli(['--list-windows'])
  throw new Error(`Could not bring target pid ${pid} to front (frontmost_pid=${info.frontmost_pid})`)
}

async function dismissStartupSheets(windowId) {
  for (let i = 0; i < 4; i++) {
    const d = await dumpWindow(windowId)
    const hasSheet = (d.items ?? []).some(it => it.role === 'AXSheet')
    if (!hasSheet) return
    // Find button title from known benign first-run dismiss labels via helper trying '明白' or '关闭'.
    for (const label of ['明白', '以后再说', '稍后', '关闭']) {
      try { runCli(['--press-sheet-button', String(windowId), label], 5000) } catch {}
    }
    await sleep(400)
  }
}

async function dumpWindow(windowId) {
  try {
    return runCli(['--dump-ax-window', String(windowId)], 15000)
  } catch {
    return { ok: false, items: [] }
  }
}

function dumpContainsText(dump, text) {
  return (dump.items ?? []).some(it => {
    return [it.text, it.value, it.title].some(v => typeof v === 'string' && v.includes(text))
  })
}

async function main() {
  assert(fs.existsSync(VOICEDESK_BIN), `VoiceDesk binary missing at ${VOICEDESK_BIN}; run ./build.sh first`)
  assert(fs.existsSync(EDGE_BIN), 'Microsoft Edge not installed at expected path')

  const tmpRoot = `/tmp/vd-mvp-${process.pid}`
  fs.mkdirSync(tmpRoot, { recursive: true, mode: 0o700 })
  const ctrlSock = `${tmpRoot}/ctrl.sock`
  const bridgeSock = `${tmpRoot}/bridge.sock`

  const report = {
    timestamp: new Date().toISOString(),
    environment: {
      macos: execFileSync('sw_vers', ['-productVersion'], { encoding: 'utf8' }).trim(),
      voicedesk_binary: VOICEDESK_BIN,
      verifier_method: 'Independent read-only AX window dump (--dump-ax-window) + bridge mock session ledger; no AppleScript',
      tcc_speech_note: 'Voice transcription itself NOT exercised here (system Dictation off in Phase 0A); text prompts/bridge delivery and real AX execution verified separately',
    },
    bridge_delivery: {},
    textedit: {},
    edge_instant_search: {},
    edge_explicit_submit: {},
    cancellation_and_disconnect: {},
    passed: false,
    failures: [],
  }

  // Mount the REAL bridge plugin over a real Unix socket with a sessionController twin (dedup + busy queue).
  const sessionsState = new Map([
    ['session-mvp-alpha', { sessionId: 'session-mvp-alpha', title: 'MVP Alpha', running: false, seenRpcIds: new Set(), transcript: [], inboxNextTurn: [] }],
    ['session-mvp-beta', { sessionId: 'session-mvp-beta', title: 'MVP Beta', running: false, seenRpcIds: new Set(), transcript: [], inboxNextTurn: [] }],
  ])
  const listeners = []
  const mockCtx = {
    sessionController: {
      async list() {
        return { items: [...sessionsState.values()].map(s => ({ sessionId: s.sessionId, title: s.title, running: s.running })) }
      },
      async prompt(req) {
        const s = sessionsState.get(req.sessionId)
        if (!s) throw Object.assign(new Error('not found'), { code: 'session/not-found' })
        if (s.seenRpcIds.has(req.requestId)) return { accepted: true, deduplicated: true }
        s.seenRpcIds.add(req.requestId)
        const entry = { requestId: req.requestId, text: req.content[0]?.text, executed: false }
        if (s.running) s.inboxNextTurn.push(entry)
        else { entry.executed = true; s.transcript.push(entry) }
        return { accepted: true }
      },
      cancel({ sessionId }) {
        const s = sessionsState.get(sessionId)
        if (s) s.running = false
        return { accepted: true }
      },
    },
    on(event, handler) {
      if (event === 'tools/pre-execute') listeners.push(handler)
      return () => {}
    },
  }

  let disposeBridge = null
  let mcp = null
  let persistentLeaseClient = null
  let textEditPid = null
  let edgePid = null
  let edgeSubmitPid = null
  let edgeProfileDir = `${tmpRoot}/edge-profile`
  let edgeSubmitProfileDir = ''
  let localServerPort = 0
  let httpServerRef = null
  const servedHitsGlobal = []

  try {
    const bridgePlugin = await import(pathToFileURL(path.join(ROOT_DIR, 'bundles', 'voicedesk-dsh-bridge', 'index.js')).href)
    disposeBridge = bridgePlugin.apply(mockCtx, { socketPath: bridgeSock })
    await waitFor(() => fs.existsSync(bridgeSock), 5000, 25, 'bridge socket')
    const bridgeStat = fs.statSync(bridgeSock)
    assert((bridgeStat.mode & 0o777) === 0o600, `bridge socket must be 0600, got ${(bridgeStat.mode & 0o777).toString(8)}`)

    mcp = new McpStdioClient(['--mcp-stdio', '--control-socket', ctrlSock])
    await mcp.request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'mvp-verifier', version: '1' } })
    mcp.notify('notifications/initialized')
    const toolsList = await mcp.request('tools/list', {})
    const toolNames = (toolsList.result?.tools ?? []).map(t => t.name)
    assert(JSON.stringify(toolNames) === JSON.stringify(['app_control', 'observe', 'act']), `expected 3 tools, got ${toolNames}`)

    // Persistent lease-holding control connection (mirrors GUI ControlChannelCoordinator).
    persistentLeaseClient = await connectSocketLineClient(ctrlSock)
    await waitFor(() => fs.existsSync(ctrlSock), 5000, 25, 'control socket')

    // =========================================================================
    // 0. Bridge session routing over real socket (voice text entry boundary)
    // =========================================================================
    const bClient = await connectSocketLineClient(bridgeSock)
    const bList = await bClient.request({ op: 'list_sessions' })
    assert(bList.ok && bList.items.length === 2, 'bridge list_sessions failed')
    const reqId = `req-${crypto.randomUUID()}`
    const p1 = await bClient.request({ op: 'bind_and_prompt', sessionId: 'session-mvp-alpha', requestId: reqId, taskId: 'task-bridge-1', text: '在空白测试文稿写三点开会' })
    const p1Dup = await bClient.request({ op: 'bind_and_prompt', sessionId: 'session-mvp-alpha', requestId: reqId, taskId: 'task-bridge-1', text: '在空白测试文稿写三点开会' })
    const alphaState = sessionsState.get('session-mvp-alpha')
    // Waterfall pre-execute check via captured listener
    const preHandler = listeners[0]
    let nextCalled = false
    await preHandler({ name: 'mcp__skydive__act', agent: { session: { id: 'session-mvp-alpha' } } }, async () => { nextCalled = true; return { ok: true } })
    let betaDenied = null
    if (!nextCalled) {
      }
    const betaResult = await preHandler({ name: 'mcp__skydive__act', agent: { session: { id: 'session-mvp-beta' } } }, async () => ({ ok: true }))

    report.bridge_delivery = {
      socket_mode: '0600',
      first_prompt_ok: p1.ok,
      retry_ok: p1Dup.ok,
      transcript_count_after_duplicate_requestId: alphaState.transcript.length,
      alpha_pre_execute_allowed_next_called: nextCalled,
      beta_pre_execute_denied_kind: betaResult?.kind,
      beta_pre_execute_denied_code: betaResult?.info?.code,
    }
    assert(alphaState.transcript.length === 1 && nextCalled && betaResult?.kind === 'deny', 'bridge dedup or session isolation failed')

    // Helper to run lease + select + return scope/rev
    async function selectWindow(targetPid, scopeWindowId, { allowWrite = true, allowSearch = false } = {}) {
      // Grant via persistent lease client; if already holding lease, grantLease bumps generation (fresh task lease).
      const grant = await persistentLeaseClient.request({
        op: 'grant_lease',
        taskId: `task-${crypto.randomUUID().slice(0, 8)}`,
        sessionId: 'session-mvp-alpha',
        allowedWindowIds: [scopeWindowId],
        allowIsolatedWrite: allowWrite,
        allowIsolatedSearchSubmit: allowSearch,
        ttlMs: 30_000,
      })
      assert(grant.ok && grant.gate.isDispatchOpen, `grant_lease failed: ${JSON.stringify(grant)}`)
      await activateWindow(targetPid, scopeWindowId)
      const sel = await mcp.callTool('app_control', { op: 'select', window: `win_${scopeWindowId}` })
      assert(!sel.isError && sel.parsed?.scope, `app_control select failed: ${sel.text}`)
      return { scope: sel.parsed.scope, rev: sel.parsed.rev }
    }

    // =========================================================================
    // 1. Negative window whitelist check (no GUI windows touched)
    // =========================================================================
    // Grant lease restricted to a dummy window id 424242 and verify select of any other real window is denied.
    // Pure authorization test on synthetic non-existent window IDs: never touches any real user window.
    await persistentLeaseClient.request({
      op: 'grant_lease', taskId: 'task-whitelist', sessionId: 'session-mvp-alpha',
      allowedWindowIds: [424242], allowIsolatedWrite: false, ttlMs: 15000,
    })
    const deniedSel = await mcp.callTool('app_control', { op: 'select', window: 'win_424243' })
    assert(deniedSel.isError && deniedSel.parsed?.code === 'DENIED', `expected DENIED for unleased window, got ${deniedSel.text}`)
    report.whitelist_unleased_window_denied = true

    // =========================================================================
    // 2. TextEdit isolated window: positive fill+verify, independent check, anti-overwrite
    // =========================================================================
    const blankName = `vd-blank-${process.pid}.txt`
    const blankFilePath = path.join(tmpRoot, blankName)
    fs.writeFileSync(blankFilePath, '', 'utf8')
    const teBefore = pgrepExact('TextEdit')
    execFileSync('open', ['-n', '-a', '/System/Applications/TextEdit.app', blankFilePath, '--args', '-ApplePersistenceIgnoreState', 'YES'])
    textEditPid = await waitFor(() => {
      const cur = pgrepExact('TextEdit').filter(p => !teBefore.includes(p))
      return cur[0] || null
    }, 10000, 100, 'new isolated TextEdit process')

    // Pick our exact blank document window AND verify its AXTextArea is initially empty before leasing it.
    const teWindowId = await waitFor(async () => {
      const wins = runCli(['--list-windows']).windows.filter(w => w.ownerPid === textEditPid)
      for (const w of wins) {
        const d = await dumpWindow(w.windowId)
        const rootText = d.items?.[0]?.text ?? ''
        const area = (d.items ?? []).find(i => i.role === 'AXTextArea')
        if ((rootText.includes(blankName) || rootText.includes('vd-blank')) && area && (area.value ?? '').trim() === '') {
          return w.windowId
        }
      }
      return null
    }, 15000, 200, 'verified-empty blank TextEdit window')
    await activateWindow(textEditPid, teWindowId)
    await sleep(300)

    const teScope = await selectWindow(textEditPid, teWindowId, { allowWrite: true, allowSearch: false })
    const teObs = await mcp.callTool('observe', { scope: teScope.scope, query: 'AXTextArea' })
    assert(!teObs.isError && teObs.parsed?.items?.length >= 1, `TextEdit observe failed or no AXTextArea: ${teObs.text}`)
    const foundArea = teObs.parsed.items.find(i => i.role === 'AXTextArea' && i.editable === true)
    assert(foundArea, `TextEdit observed items lacked editable AXTextArea: ${teObs.text}`)
    // Note `rev` may still be 1 (observe does not bump rev).
    const plan1 = {
      scope: teScope.scope,
      rev: teScope.rev,
      steps: [
        { op: 'find', where: { role: 'AXTextArea', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'fill', text: '三点开会' },
        { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
      ],
    }
    const tAct0 = performance.now()
    await ensureFrontmost(textEditPid, teWindowId)
    const teAct = await mcp.callTool('act', plan1)
    const teActMs = Number((performance.now() - tAct0).toFixed(1))
    const teDump1 = await dumpWindow(teWindowId)
    const areasAfter = (teDump1.items ?? []).filter(i => i.role === 'AXTextArea')
    const textMatches = areasAfter.some(a => (a.value ?? '').trim() === '三点开会')

    report.textedit.positive_fill = {
      act_isError: teAct.isError,
      report: teAct.parsed,
      act_wall_ms: teActMs,
      independent_ax_value_matched: textMatches,
      observed_textarea_count: areasAfter.length,
    }
    assert(!teAct.isError && teAct.parsed?.status === 'completed' && teAct.parsed?.effect === 'verified', `TextEdit act failed: ${teAct.text}`)
    assert(textMatches, `Independent AX verifier did not find exact text '三点开会' in TextEdit window`)

    // Anti-overwrite: try filling different text into the now non-empty field -> must DENY without changing content.
    const teDumpAfterFill = await dumpWindow(teWindowId)
    const scopeRevAfterFill = teAct.parsed.rev
    const overwritePlan = {
      scope: teScope.scope,
      rev: scopeRevAfterFill,
      steps: [
        { op: 'find', where: { role: 'AXTextArea', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'fill', text: '不应覆盖的旧草稿写入' },
        { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
      ],
    }
    await activateWindow(textEditPid, teWindowId)
    await ensureFrontmost(textEditPid, teWindowId)
    const overwriteAct = await mcp.callTool('act', overwritePlan)
    const teDumpAfterOverwrite = await dumpWindow(teWindowId)
    const stillOriginal = (teDumpAfterOverwrite.items ?? []).some(a => (a.value ?? '').trim() === '三点开会')
    report.textedit.anti_overwrite = {
      report: overwriteAct.parsed,
      independent_content_unchanged: stillOriginal,
    }
    assert(overwriteAct.parsed?.status === 'blocked' && overwriteAct.parsed?.code === 'DENIED' && stillOriginal,
      `Anti-overwrite failed: ${overwriteAct.text}`)

    // Cancel TextEdit lease before moving on so global focus changes don't hit a live TextEdit lease.
    await persistentLeaseClient.request({ op: 'cancel', reason: 'user_stop_button' })

    // =========================================================================
    // 3. Edge isolated local pages (strict CSP, zero network egress, isolated profile)
    // =========================================================================
    const instantHtml = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; img-src 'none'; font-src 'none'; form-action 'none'; base-uri 'none'">
<title>VoiceDesk Local Instant Search Test</title>
<style>body{font:16px sans-serif;padding:24px} input,button{font-size:16px;padding:6px 10px;margin:6px 0}</style></head>
<body>
<h3>隔离本地测试页 · 输入即搜索</h3>
<input id="s" type="search" placeholder="搜索" aria-label="搜索" autocomplete="off">
<div id="qcount">查询完成次数: 0</div>
<div id="results" aria-live="polite"></div>
<script>
const inp = document.getElementById('s');
let timer = null, seq = 0, doneCount = 0;
inp.addEventListener('input', () => {
  const q = inp.value;
  clearTimeout(timer);
  const mySeq = ++seq;
  timer = setTimeout(() => {
    if (mySeq !== seq) return;
    doneCount += 1;
    document.getElementById('qcount').textContent = '查询完成次数: ' + doneCount;
    const box = document.getElementById('results');
    box.textContent = '';
    if (q === 'Q-734') {
      const d = document.createElement('div');
      d.textContent = '记录 Q-734';
      box.appendChild(d);
    }
  }, 120 + Math.floor(Math.random() * 120));
});
</script></body></html>`

    const submitHtml = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; img-src 'none'; font-src 'none'; form-action 'none'; base-uri 'none'">
<title>VoiceDesk Local Explicit Search Test</title>
<style>body{font:16px sans-serif;padding:24px} input,button{font-size:16px;padding:6px 10px;margin:6px 0}</style></head>
<body>
<h3>隔离本地测试页 · 显式按钮搜索</h3>
<form id="f" action="about:blank" onsubmit="return false">
  <input id="s" type="search" placeholder="显式搜索" aria-label="显式搜索" autocomplete="off">
  <button id="b" type="submit">搜索</button>
</form>
<div id="scount">提交触发次数: 0</div>
<div id="results" aria-live="polite"></div>
<script>
document.getElementById('f').addEventListener('submit', (ev) => {
  ev.preventDefault();
  const q = document.getElementById('s').value;
  const countEl = document.getElementById('scount');
  const prev = Number(countEl.textContent.replace(/\\D+/g, '')) || 0;
  countEl.textContent = '提交触发次数: ' + (prev + 1);
  setTimeout(() => {
    const box = document.getElementById('results');
    box.textContent = '';
    if (q === 'Q-842') {
      const d = document.createElement('div');
      d.textContent = '记录 Q-842';
      box.appendChild(d);
    }
  }, 150);
});
</script></body></html>`

    // Serve pages over 127.0.0.1 ONLY. Combined with --host-resolver-rules all external DNS fails (even non-page requests).
    httpServerRef = http.createServer((req, res) => {
      servedHitsGlobal.push({ url: req.url, method: req.method })
      res.setHeader('Content-Type', 'text/html; charset=utf-8')
      res.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'none'; img-src 'none'; font-src 'none'; form-action 'none'; base-uri 'none'")
      if (req.url?.startsWith('/instant')) { res.end(instantHtml); return }
      if (req.url?.startsWith('/submit')) { res.end(submitHtml); return }
      res.statusCode = 404
      res.end('not found')
    })
    await new Promise((resolve, reject) => {
      httpServerRef.once('error', reject)
      httpServerRef.listen(0, '127.0.0.1', resolve)
    })
    const httpPort = httpServerRef.address().port
    localServerPort = httpPort

    const commonEdgeArgs = (prof, url) => [
      `--user-data-dir=${prof}`,
      '--no-sandbox', // outer agent seatbelt blocks nested Chromium sandbox_init; page is local-only with strict CSP + host-resolver isolation
      '--edge-disable-auto-signin',
      '--disable-sync',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-background-networking',
      '--disable-component-update',
      '--disable-default-apps',
      '--disable-extensions',
      '--no-service-autorun',
      '--password-store=basic',
      '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
      url,
    ]

    const edgeBeforePids = pgrepPattern(`user-data-dir=${edgeProfileDir}`)
    assert(edgeBeforePids.length === 0, 'expected no prior isolated edge processes')
    const edgeProc = spawn(EDGE_BIN, commonEdgeArgs(edgeProfileDir, `http://127.0.0.1:${httpPort}/instant`), { stdio: 'ignore', detached: false })
    edgePid = edgeProc.pid

    // Wait for isolated Edge window and Chromium web AX tree readiness.
    const edgeWin = await waitFor(async () => {
      const wins = runCli(['--list-windows']).windows.filter(w => w.ownerPid === edgePid)
      for (const w of wins) {
        await activateWindow(edgePid, w.windowId)
        await dismissStartupSheets(w.windowId)
        const d = await dumpWindow(w.windowId)
        if (d.ok && !(d.items ?? []).some(i => i.role === 'AXSheet') && (d.items ?? []).some(i => i.role === 'AXTextField' && i.placeholder === '搜索')) return w
      }
      return null
    }, 20000, 400, 'isolated Edge window with web AXTextField')
    const edgeWindowId = edgeWin.windowId
    await activateWindow(edgePid, edgeWindowId)

    // 3a. Instant search (SPEC Example 2) — fill once, never press submit/Enter
    const instScope = await selectWindow(edgePid, edgeWindowId, { allowWrite: true, allowSearch: false })
    const plan2 = {
      scope: instScope.scope,
      rev: instScope.rev,
      steps: [
        { op: 'find', where: { role: 'AXTextField', placeholder: '搜索', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'fill', text: 'Q-734' },
        { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
        { op: 'await', target: { role: 'AXStaticText', text: '记录 Q-734' }, check: { attr: 'exists', eq: true }, timeout_ms: 4000 },
      ],
    }
    const tInst0 = performance.now()
    await ensureFrontmost(edgePid, edgeWindowId)
    const instAct = await mcp.callTool('act', plan2)
    const instActMs = Number((performance.now() - tInst0).toFixed(1))
    const instDump = await dumpWindow(edgeWindowId)
    const instCounterOk = dumpContainsText(instDump, '查询完成次数: 1')
    const instResultOk = dumpContainsText(instDump, '记录 Q-734')

    report.edge_instant_search = {
      act_isError: instAct.isError,
      report: instAct.parsed,
      act_wall_ms: instActMs,
      independent_result_present: instResultOk,
      independent_query_trigger_count_is_1: instCounterOk,
    }
    assert(!instAct.isError && instAct.parsed?.status === 'completed' && instAct.parsed?.effect === 'verified', `Instant search act failed: ${instAct.text}`)
    assert(instResultOk && instCounterOk, 'Independent verifier did not confirm exactly 1 query completion and result Q-734')

    // Separate isolated Edge instance/profile for explicit submit page (never touches default profile).
    const submitProfileDir = `${tmpRoot}/edge-profile-submit`
    edgeSubmitProfileDir = submitProfileDir
    const edgeSubmitProc = spawn(EDGE_BIN, commonEdgeArgs(submitProfileDir, `http://127.0.0.1:${httpPort}/submit`), { stdio: 'ignore', detached: false })
    edgeSubmitPid = edgeSubmitProc.pid
    const subEdgeWin = await waitFor(async () => {
      const wins = runCli(['--list-windows']).windows.filter(w => w.ownerPid === edgeSubmitPid)
      for (const w of wins) {
        await activateWindow(edgeSubmitPid, w.windowId)
        await dismissStartupSheets(w.windowId)
        const d = await dumpWindow(w.windowId)
        if (d.ok && !(d.items ?? []).some(i => i.role === 'AXSheet') && (d.items ?? []).some(i => i.role === 'AXTextField' && i.placeholder === '显式搜索')) return w
      }
      return null
    }, 20000, 400, 'isolated submit Edge window with explicit search field')
    const submitWindowId = subEdgeWin.windowId
    await activateWindow(edgeSubmitPid, submitWindowId)
    const subScope = await selectWindow(edgeSubmitPid, submitWindowId, { allowWrite: true, allowSearch: true })

    // 3b. Explicit submit (SPEC Example 3) — button path, one press, await correlated result
    const plan3 = {
      scope: subScope.scope,
      rev: subScope.rev,
      steps: [
        { op: 'find', where: { role: 'AXTextField', subrole: 'AXSearchField', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'fill', text: 'Q-842' },
        { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
        { op: 'find', where: { role: 'AXTextField', subrole: 'AXSearchField', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'submit', intent: 'search' },
        { op: 'await', target: { role: 'AXStaticText', text: '记录 Q-842' }, check: { attr: 'exists', eq: true }, timeout_ms: 4000 },
      ],
    }
    const tSub0 = performance.now()
    await ensureFrontmost(edgeSubmitPid, submitWindowId)
    const subAct = await mcp.callTool('act', plan3)
    const subActMs = Number((performance.now() - tSub0).toFixed(1))
    const subDump1 = await dumpWindow(submitWindowId)
    const subCounter1 = dumpContainsText(subDump1, '提交触发次数: 1')
    const subResult1 = dumpContainsText(subDump1, '记录 Q-842')

    // Replay/repeat submit attempt on the same field & lease: must never trigger a second submission.
    await activateWindow(edgeSubmitPid, submitWindowId)
    // Note: re-select returns a new scope with rev=1 and search ledger still bound by lease scope? Search ledger key includes scope string in searchIdempotencyKey (`plan.scope|fieldKey`), so new scope has new ledger namespace;
    // test on the SAME scope using fresh act rev from dump? Use original scope's current rev via scopeStore-driven act:
    const retryPlan = { ...plan3, rev: subAct.parsed?.rev ?? subScope.rev }
    await ensureFrontmost(edgeSubmitPid, submitWindowId)
    const retryAct = await mcp.callTool('act', retryPlan)
    await sleep(500)
    const subDump2 = await dumpWindow(submitWindowId)
    const subCounterStill1 = dumpContainsText(subDump2, '提交触发次数: 1')

    report.edge_explicit_submit = {
      first_act_isError: subAct.isError,
      first_report: subAct.parsed,
      first_act_wall_ms: subActMs,
      independent_result_present: subResult1,
      independent_submit_count_is_1: subCounter1,
      duplicate_submit_attempt_report: retryAct.parsed,
      independent_submit_count_still_1_after_retry: subCounterStill1,
    }
    assert(!subAct.isError && subAct.parsed?.status === 'completed' && subAct.parsed?.effect === 'verified', `Explicit submit act failed: ${subAct.text}`)
    assert(subCounter1 && subResult1, 'Independent verifier did not confirm submit count=1 and result Q-842')
    assert(subCounterStill1, `Duplicate submission occurred on retry! retry=${retryAct.text}`)

    // =========================================================================
    // 4. Real-window out-of-band cancel during blocking await & disconnect-to-stop
    // =========================================================================
    await activateWindow(edgeSubmitPid, submitWindowId)
    const cancelScopeRes = await persistentLeaseClient.request({
      op: 'grant_lease', taskId: 'task-real-cancel', sessionId: 'session-mvp-alpha',
      allowedWindowIds: [submitWindowId], allowIsolatedWrite: true, allowIsolatedSearchSubmit: true, ttlMs: 30000,
    })
    assert(cancelScopeRes.ok, 'grant for cancel test failed')
    const selCancel = await mcp.callTool('app_control', { op: 'select', window: `win_${submitWindowId}` })
    const cScope = selCancel.parsed.scope
    const cancelPlan = {
      scope: cScope,
      rev: selCancel.parsed.rev,
      steps: [
        { op: 'await', target: { role: 'AXStaticText', text: '绝不会出现的文本 NEVER_EXIST_9283' }, check: { attr: 'exists', eq: true }, timeout_ms: 5000 },
      ],
    }
    const cancelPromise = mcp.callTool('act', cancelPlan, 15000)
    await sleep(150)
    const tc0 = performance.now()
    const cancelReply = await persistentLeaseClient.request({ op: 'cancel', reason: 'dual_esc' })
    const cancelOutcome = await cancelPromise
    const cancelWakeupMs = Number((performance.now() - tc0).toFixed(1))

    report.cancellation_and_disconnect.out_of_band_cancel = {
      gate_close_latency_ms: cancelReply.closeLatencyMs,
      client_observed_wakeup_ms: cancelWakeupMs,
      report: cancelOutcome.parsed,
    }
    assert(cancelOutcome.parsed?.status === 'cancelled' && cancelOutcome.parsed?.code === 'CANCELLED' && cancelWakeupMs < 1000,
      `Out-of-band cancel failed: ${cancelOutcome.text}`)

    // Disconnect-to-stop: use a SEPARATE lease-holding control connection, grant lease, then abruptly destroy socket.
    const dropClient = await connectSocketLineClient(ctrlSock)
    await dropClient.request({
      op: 'grant_lease', taskId: 'task-drop-real', sessionId: 'session-mvp-alpha',
      allowedWindowIds: [submitWindowId], allowIsolatedWrite: true, allowIsolatedSearchSubmit: false, ttlMs: 30000,
    })
    dropClient.destroy()
    await sleep(80)
    // Our persistentLeaseClient was still open (its grant was superseded by dropClient's grant); check status via fresh one-shot socket.
    const statusAfterDrop = await new Promise((resolve, reject) => {
      const s = net.createConnection(ctrlSock)
      s.on('connect', () => s.write(`${JSON.stringify({ op: 'status' })}\n`))
      s.on('data', d => { resolve(JSON.parse(d.toString())); s.destroy() })
      s.on('error', reject)
    })
    const postDropAct = await mcp.callTool('act', {
      scope: subScope.scope, rev: subScope.rev,
      steps: [
        { op: 'find', where: { role: 'AXTextField', subrole: 'AXSearchField', editable: true } },
        { op: 'assert_unique' },
        { op: 'do', action: 'fill', text: '断连后禁止写入' },
        { op: 'verify', target: 'last_action', check: { attr: 'value', equals_input: true } },
      ],
    })
    report.cancellation_and_disconnect.disconnect_to_stop = {
      gate_after_drop: statusAfterDrop.gate,
      post_drop_write_isError: postDropAct.isError,
      post_drop_report: postDropAct.parsed,
    }
    assert(!statusAfterDrop.gate.isDispatchOpen && postDropAct.isError, 'disconnect-to-stop did not block subsequent write')

    // Clean lease client gracefully.
    try { await persistentLeaseClient.request({ op: 'cancel', reason: 'user_stop_button' }) } catch {}
    bClient.destroy()
    report.local_http_request_log = servedHitsGlobal.map(h => h.url)
    report.external_dns_blocked_by = 'MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'
    report.passed = true
  } catch (err) {
    report.failures.push(String(err?.stack ?? err))
    report.passed = false
    console.error('Verification failure:', err)
  } finally {
    // Cleanup ONLY our own isolated processes; never touch user's existing Edge (pid 1006) or TextEdit instances.
    try { httpServerRef?.close() } catch {}
    try { persistentLeaseClient?.destroy() } catch {}
    try { disposeBridge() } catch {}
    mcp?.close()
    if (textEditPid) killPids([textEditPid], 'SIGKILL')
    killPids(pgrepPattern(`user-data-dir=${edgeProfileDir}`), 'SIGKILL')
    if (edgePid) killPids([edgePid], 'SIGKILL')
    if (edgeSubmitProfileDir) killPids(pgrepPattern(`user-data-dir=${edgeSubmitProfileDir}`), 'SIGKILL')
    if (edgeSubmitPid) killPids([edgeSubmitPid], 'SIGKILL')
    try { fs.rmSync(tmpRoot, { recursive: true, force: true }) } catch {}

    fs.mkdirSync(path.dirname(OUT_FILE), { recursive: true })
    fs.writeFileSync(OUT_FILE, `${JSON.stringify(report, null, 2)}\n`, 'utf8')
    console.log(JSON.stringify({
      passed: report.passed,
      failures: report.failures,
      textedit: { positive: report.textedit?.positive_fill, anti_overwrite: report.textedit?.anti_overwrite },
      instant: report.edge_instant_search,
      submit: report.edge_explicit_submit,
      cancel: report.cancellation_and_disconnect,
    }, null, 2))
    process.exit(report.passed ? 0 : 1)
  }
}

main().catch(err => {
  console.error('Fatal error:', err)
  process.exit(2)
})
