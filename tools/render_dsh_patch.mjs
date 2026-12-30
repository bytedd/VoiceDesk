#!/usr/bin/env node
/**
 * Render a concrete DSH Cordis patch for VoiceDesk (Skydive Lite V2.2 / Contract v0.5).
 *
 * Replaces template placeholders with a verified local executable path and writes ONLY
 * to a repo-local (or explicit --out) YAML file. Never writes into ~/.dsh profiles.
 */

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { deepStrictEqual } from 'node:assert/strict'
import { fileURLToPath } from 'node:url'

const scriptDir = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(scriptDir, '..')
const bridgePackageDir = path.join(repoRoot, 'bundles', 'voicedesk-dsh-bridge')

function expandHome(p) {
  if (p === '~') return os.homedir()
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2))
  return p
}

function fail(msg) {
  process.stderr.write(`render_dsh_patch: error: ${msg}\n`)
  process.exit(1)
}

const USAGE = `Usage: node tools/render_dsh_patch.mjs [options]
  --binary <absPath>          Signed VoiceDesk binary (default: <repo>/build/VoiceDesk.app/Contents/MacOS/VoiceDesk)
  --control-socket <path>     VoiceDesk control socket (default: ~/.dsh/state/voicedesk/control.sock)
  --bridge-socket <path>      Bridge plugin socketPath (default: ~/.dsh/state/voicedesk/bridge.sock)
  --stage <p1|p2|p3>          Skydive Lite capability stage (default: p3)
  --ptc-schema / --no-ptc-schema  Pass --ptc-schema to MCP server (default: enabled)
  --enable-visual-inspect / --no-visual-inspect  Enable inspect_region local OCR tool (default: enabled for p3)
  --tool-loading <eager|on-demand>  MCP toolLoading mode (default: eager)
  --out <path>                Output YAML path (default: <repo>/build/voicedesk-dsh.patch.yml)
`

function parseArgs(argv) {
  const opts = {
    binary: path.join(repoRoot, 'build', 'VoiceDesk.app', 'Contents', 'MacOS', 'VoiceDesk'),
    controlSocket: path.join(os.homedir(), '.dsh', 'state', 'voicedesk', 'control.sock'),
    bridgeSocket: path.join(os.homedir(), '.dsh', 'state', 'voicedesk', 'bridge.sock'),
    stage: 'p3',
    ptcSchema: true,
    visualInspect: true,
    toolLoading: 'eager',
    out: path.join(repoRoot, 'build', 'voicedesk-dsh.patch.yml'),
  }

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === '--help' || arg === '-h') {
      process.stdout.write(USAGE)
      process.exit(0)
    }
    if (arg === '--ptc-schema') { opts.ptcSchema = true; continue }
    if (arg === '--no-ptc-schema') { opts.ptcSchema = false; continue }
    if (arg === '--enable-visual-inspect') { opts.visualInspect = true; continue }
    if (arg === '--no-visual-inspect') { opts.visualInspect = false; continue }

    const eq = arg.indexOf('=')
    const key = eq === -1 ? arg : arg.slice(0, eq)
    const inlineVal = eq === -1 ? undefined : arg.slice(eq + 1)
    const takeValue = () => {
      const val = inlineVal !== undefined ? inlineVal : argv[++i]
      if (val === undefined || (inlineVal === undefined && val.startsWith('--'))) {
        fail(`missing value for ${key}`)
      }
      return val
    }

    switch (key) {
      case '--binary':
        opts.binary = path.resolve(expandHome(takeValue()))
        break
      case '--control-socket':
        opts.controlSocket = path.resolve(expandHome(takeValue()))
        break
      case '--bridge-socket':
        opts.bridgeSocket = path.resolve(expandHome(takeValue()))
        break
      case '--stage':
        opts.stage = takeValue().toLowerCase()
        if (!['p1', 'p2', 'p3'].includes(opts.stage)) {
          fail(`--stage must be "p1", "p2", or "p3", got "${opts.stage}"`)
        }
        opts.visualInspect = opts.stage === 'p3'
        break
      case '--tool-loading':
        opts.toolLoading = takeValue()
        if (opts.toolLoading !== 'eager' && opts.toolLoading !== 'on-demand') {
          fail(`--tool-loading must be "eager" or "on-demand", got "${opts.toolLoading}"`)
        }
        break
      case '--out':
        opts.out = path.resolve(expandHome(takeValue()))
        break
      default:
        fail(`unknown argument "${arg}"\n${USAGE}`)
    }
  }
  return opts
}

function parseEmittedYaml(text) {
  const rows = []
  for (const raw of text.split('\n')) {
    if (!raw.trim() || raw.trimStart().startsWith('#')) continue
    const indent = raw.length - raw.trimStart().length
    const content = raw.slice(indent)
    if (content.startsWith('- ') || content === '-') {
      rows.push({ indent, text: '-' })
      const rest = content.slice(1).trim()
      if (rest) rows.push({ indent: indent + 2, text: rest })
    } else {
      rows.push({ indent, text: content })
    }
  }

  function scalar(s) {
    if (s.startsWith('"') || s.startsWith('[')) return JSON.parse(s)
    if (s === 'true') return true
    if (s === 'false') return false
    return s
  }

  function parseNode(pos, indent) {
    if (pos >= rows.length || rows[pos].indent !== indent) {
      throw new Error(`unexpected indentation at row ${pos}`)
    }
    if (rows[pos].text === '-') {
      const arr = []
      while (pos < rows.length && rows[pos].indent === indent && rows[pos].text === '-') {
        const nextIndent = rows[pos + 1]?.indent
        if (nextIndent === undefined || nextIndent <= indent) throw new Error('empty sequence item')
        const [value, next] = parseNode(pos + 1, nextIndent)
        arr.push(value)
        pos = next
      }
      return [arr, pos]
    }
    const obj = {}
    while (pos < rows.length && rows[pos].indent === indent && rows[pos].text !== '-') {
      const idx = rows[pos].text.indexOf(':')
      if (idx === -1) throw new Error(`expected key: value at "${rows[pos].text}"`)
      const key = rows[pos].text.slice(0, idx)
      const valText = rows[pos].text.slice(idx + 1).trim()
      pos++
      if (valText) {
        obj[key] = scalar(valText)
      } else {
        const nextIndent = rows[pos]?.indent
        if (nextIndent === undefined || nextIndent <= indent) throw new Error(`missing nested value for ${key}`)
        const [child, next] = parseNode(pos, nextIndent)
        obj[key] = child
        pos = next
      }
    }
    return [obj, pos]
  }

  const [result, end] = parseNode(0, rows[0].indent)
  if (end !== rows.length) throw new Error('trailing unparsed YAML rows')
  return result
}

const opts = parseArgs(process.argv.slice(2))

const protectedHomes = [path.resolve(os.homedir(), '.dsh')]
if (process.env.DSH_HOME) protectedHomes.push(path.resolve(process.env.DSH_HOME))
for (const homeDir of protectedHomes) {
  const rel = path.relative(homeDir, opts.out)
  if (rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel))) {
    fail(`refusing to write into DSH profile directory ${homeDir}: ${opts.out}`)
  }
}

try {
  fs.accessSync(opts.binary, fs.constants.X_OK)
  if (!fs.statSync(opts.binary).isFile()) throw new Error('not a regular file')
} catch {
  fail(`VoiceDesk binary not found or not executable: ${opts.binary}\n请先运行 ./build.sh 构建并签名 VoiceDesk.app，或用 --binary 指定已签名可执行文件绝对路径。`)
}

const mcpArgs = ['--mcp-stdio', `--stage=${opts.stage}`, '--control-socket', opts.controlSocket]
if (opts.ptcSchema) mcpArgs.push('--ptc-schema')
if (opts.visualInspect) mcpArgs.push('--enable-visual-inspect')
if (mcpArgs.includes('--enable-sim-scope')) fail('internal error: --enable-sim-scope is forbidden')

const q = (s) => JSON.stringify(s)
const yaml = [
  '# Generated by tools/render_dsh_patch.mjs (Skydive Lite V2.2 · Contract v0.5). Do not edit by hand.',
  '# Default allows ALL DSH sessions (no session binding).',
  '# This file is NOT installed automatically and is never written to ~/.dsh profiles.',
  '# To resolve the local bridge package, load it via plugin_manager or profile bundle config:',
  `#   package path: ${bridgePackageDir}`,
  '# Then apply this patch file to the intended DSH profile/bundle.',
  '- insert:',
  '    - id: voicedesk-host-bridge',
  `      name: ${q('@voicedesk/dsh-bridge')}`,
  '      config:',
  `        socketPath: ${q(opts.bridgeSocket)}`,
  '        allowAllSessions: true',
  '    - id: auxiliary-model-voicedesk-voice',
  `      name: ${q('@deepseek-ai/dsh-auxiliary-model/slot')}`,
  '    - id: skydive-local-mcp',
  `      name: ${q('@deepseek-ai/dsh-mcp-client')}`,
  '      config:',
  '        serverName: skydive',
  '        transport: stdio',
  `        command: ${q(opts.binary)}`,
  `        args: [${mcpArgs.map(q).join(', ')}]`,
  `        toolLoading: ${opts.toolLoading}`,
  '',
].join('\n')

if (yaml.includes('<REPLACE_')) fail('unreplaced placeholder remains in generated YAML')

const expected = [
  {
    id: 'voicedesk-host-bridge',
    name: '@voicedesk/dsh-bridge',
    config: { socketPath: opts.bridgeSocket, allowAllSessions: true },
  },
  {
    id: 'auxiliary-model-voicedesk-voice',
    name: '@deepseek-ai/dsh-auxiliary-model/slot',
  },
  {
    id: 'skydive-local-mcp',
    name: '@deepseek-ai/dsh-mcp-client',
    config: {
      serverName: 'skydive',
      transport: 'stdio',
      command: opts.binary,
      args: mcpArgs,
      toolLoading: opts.toolLoading,
    },
  },
]
try {
  deepStrictEqual(parseEmittedYaml(yaml), [{ insert: expected }])
} catch (err) {
  fail(`generated YAML failed self-parse validation: ${err.message}`)
}

fs.mkdirSync(path.dirname(opts.out), { recursive: true })
fs.writeFileSync(opts.out, yaml, 'utf8')

process.stdout.write(`Generated DSH patch: ${opts.out}\n\n${yaml}`)
process.stdout.write(`\nLoad local bridge package via plugin_manager or profile config: ${bridgePackageDir}\n`)
