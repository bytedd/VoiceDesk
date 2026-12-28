#!/usr/bin/env node
/**
 * Local-only offline ASR helper using DSH's bundled `sherpa-onnx-node` / `sherpa-onnx-darwin-arm64`.
 * Strictly zero network access. Usage:
 *   node tools/sherpa_transcribe.mjs --wav /tmp/input.wav --model-dir ~/.voicedesk/models/sherpa-onnx
 */

import fs from 'node:fs'
import path from 'node:path'
import { createRequire } from 'node:module'

function parseArgs(argv) {
  const out = {}
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--wav') out.wav = argv[++i]
    else if (argv[i] === '--model-dir') out.modelDir = argv[++i]
  }
  return out
}

function fail(code, detail) {
  process.stdout.write(JSON.stringify({ ok: false, code, detail }) + '\n')
  process.exit(1)
}

const args = parseArgs(process.argv.slice(2))
if (!args.wav || !args.modelDir) {
  fail('INVALID_ARGS', 'requires --wav and --model-dir')
}
if (!fs.existsSync(args.wav)) {
  fail('ASR_UNAVAILABLE', `wav file not found: ${args.wav}`)
}

const tokensPath = path.join(args.modelDir, 'tokens.txt')
const modelPath = fs.existsSync(path.join(args.modelDir, 'model.int8.onnx'))
  ? path.join(args.modelDir, 'model.int8.onnx')
  : path.join(args.modelDir, 'model.onnx')

if (!fs.existsSync(tokensPath) || !fs.existsSync(modelPath)) {
  fail('ASR_UNAVAILABLE', `missing model.onnx/tokens.txt in ${args.modelDir}`)
}

const dshNodeModules = '/Applications/DeepSeek Harness.app/Contents/Resources/app.asar.unpacked/dsh/node_modules'
const require = createRequire(import.meta.url)

let sherpa
try {
  sherpa = require(path.join(dshNodeModules, 'sherpa-onnx-node'))
} catch (err) {
  try {
    sherpa = require('sherpa-onnx-node')
  } catch (err2) {
    fail('ASR_UNAVAILABLE', `sherpa-onnx-node unavailable: ${err.message}`)
  }
}

try {
  const wave = sherpa.readWave(args.wav)
  const recognizer = new sherpa.OfflineRecognizer({
    featConfig: { sampleRate: 16000, featureDim: 80 },
    modelConfig: {
      senseVoice: {
        model: modelPath,
        language: 'zh',
        useInverseTextNormalization: 1,
      },
      tokens: tokensPath,
      numThreads: 2,
      provider: 'cpu',
      debug: 0,
    },
  })
  const stream = recognizer.createStream()
  stream.acceptWaveform({ sampleRate: wave.sampleRate, samples: wave.samples })
  recognizer.decode(stream)
  const result = recognizer.getResult(stream)
  process.stdout.write(JSON.stringify({ ok: true, text: (result?.text || '').trim() }) + '\n')
} catch (err) {
  fail('ASR_UNAVAILABLE', `sherpa offline decode failed: ${err.message}`)
}
