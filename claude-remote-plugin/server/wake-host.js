'use strict'

// Claude Remote wake host: keeps the Claude Code engines the phone starts
// alive independently of the bridge. The bridge (and with it the Claude
// Desktop plugin) restarts whenever a plugin reloads or a window closes; an
// engine owned by the bridge would die with it mid-turn. This process is
// spawned detached, owns the engines, and answers the bridge over a loopback
// TCP line protocol.
//
//   { id, method, params }  ->  { id, ok, result } | { id, ok: false, error }
//
// Methods: list, status, wake, prompt, abort, stop.

const fs = require('fs')
const net = require('net')
const os = require('os')
const path = require('path')
const crypto = require('crypto')
const { spawn } = require('child_process')

const HOME = os.homedir()
const STATE_DIR = process.env.CLAUDE_REMOTE_STATE_DIR || path.join(HOME, '.claude-remote')
const PORT = Number(process.env.CLAUDE_REMOTE_WAKE_PORT) || 43120

if (process.argv.includes('--detach')) {
  const child = spawn(process.execPath, [__filename], {
    detached: true,
    stdio: ['ignore', 'ignore', 'ignore', fs.openSync(path.join(os.tmpdir(), 'claude-remote-wake-host.log'), 'a')],
    windowsHide: true,
    env: process.env,
  })
  child.unref()
  process.exit(0)
}

// ---------------------------------------------------------------- settings

function config() {
  try {
    return JSON.parse(fs.readFileSync(path.join(STATE_DIR, 'config.json'), 'utf8'))
  } catch {
    return {}
  }
}

function claudeEnv() {
  const parsed = config()
  if (parsed.claudeEnv && typeof parsed.claudeEnv === 'object') {
    const out = {}
    for (const [key, value] of Object.entries(parsed.claudeEnv)) {
      if (typeof key === 'string' && typeof value === 'string') out[key] = value
    }
    return out
  }
  return {}
}

function compareVersions(a, b) {
  const left = a.split(/[.-]/).map(part => Number(part) || 0)
  const right = b.split(/[.-]/).map(part => Number(part) || 0)
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const delta = (left[i] || 0) - (right[i] || 0)
    if (delta) return delta
  }
  return 0
}

let claudePath = ''
function claudeExecutable() {
  if (claudePath) return claudePath
  const candidates = []
  const parsed = config()
  if (typeof parsed.claudePath === 'string' && parsed.claudePath) candidates.push(parsed.claudePath)
  const local = process.env.LOCALAPPDATA || path.join(HOME, 'AppData', 'Local')
  const bundled = path.join(local, 'Claude-3p', 'claude-code')
  try {
    const versions = fs
      .readdirSync(bundled, { withFileTypes: true })
      .filter(entry => entry.isDirectory())
      .map(entry => entry.name)
      .sort(compareVersions)
      .reverse()
    for (const version of versions) {
      let hashes = []
      try {
        hashes = fs.readdirSync(path.join(bundled, version), { withFileTypes: true }).filter(e => e.isDirectory())
      } catch {
        continue
      }
      for (const hash of hashes) candidates.push(path.join(bundled, version, hash.name, 'claude.exe'))
    }
  } catch {}
  candidates.push(path.join(HOME, 'AppData', 'Roaming', 'npm', 'claude.cmd'))
  candidates.push('claude')
  for (const candidate of candidates) {
    if (candidate === 'claude') {
      claudePath = candidate
      return candidate
    }
    try {
      if (fs.statSync(candidate).isFile()) {
        claudePath = candidate
        return candidate
      }
    } catch {}
  }
  return ''
}

// ----------------------------------------------------------------- engines

const engines = new Map() // sessionId -> engine
// Why an engine that just ran went away (diagnostics; the last one per task).
const exited = new Map() // sessionId -> { code, error, at }
let seq = 0

function write(engine, message) {
  try {
    if (engine.child.exitCode === null && engine.child.stdin.writable) {
      engine.child.stdin.write(`${JSON.stringify(message)}\n`)
    }
  } catch {}
}

function sendPrompt(engine, text) {
  const payload = {
    type: 'user',
    message: { role: 'user', content: [{ type: 'text', text }] },
    parent_tool_use_id: null,
    session_id: engine.id,
  }
  const send = () => {
    engine.busy = true
    engine.currentTool = ''
    engine.lastSeen = Date.now()
    write(engine, payload)
  }
  if (engine.ready) send()
  else engine.queue.push(send)
}

function interrupt(engine) {
  write(engine, { type: 'control_request', request_id: `int-${++seq}`, request: { subtype: 'interrupt' } })
}

function flush(engine) {
  if (engine.ready) return
  engine.ready = true
  const queued = engine.queue.splice(0)
  for (const send of queued) send()
}

function onLine(engine, line) {
  let msg
  try {
    msg = JSON.parse(line)
  } catch {
    return
  }
  if (!msg || typeof msg !== 'object') return
  engine.lastSeen = Date.now()
  if (msg.type === 'control_response' || (msg.type === 'system' && msg.subtype === 'init')) {
    flush(engine)
    return
  }
  if (msg.type === 'assistant') {
    const content = msg.message?.content
    if (Array.isArray(content)) {
      for (const block of content) {
        if (block?.type === 'tool_use' && typeof block.name === 'string' && block.name) engine.currentTool = block.name
      }
    }
    return
  }
  if (msg.type === 'user') {
    engine.currentTool = ''
    return
  }
  if (msg.type === 'result') {
    engine.busy = false
    engine.currentTool = ''
    engine.lastSeen = Date.now()
  }
}

function status(engine) {
  return {
    sessionId: engine.id,
    pid: engine.child.pid,
    live: engine.child.exitCode === null,
    status: engine.busy ? 'working' : 'idle',
    currentTool: engine.currentTool || '',
    cwd: engine.cwd,
    model: engine.model || '',
    effort: engine.effort || '',
    lastSeen: engine.lastSeen,
    error: engine.error || '',
  }
}

/// Whether this task has a transcript yet. A task the phone starts fresh has
/// none: its engine begins the session itself (`--session-id`); a task that
/// already ran is picked up where it left off (`--resume`).
function hasTranscript(id) {
  const root = path.join(HOME, '.claude', 'projects')
  let projects = []
  try {
    projects = fs.readdirSync(root, { withFileTypes: true })
  } catch {
    return false
  }
  for (const project of projects) {
    if (!project.isDirectory()) continue
    try {
      if (fs.existsSync(path.join(root, project.name, `${id}.jsonl`))) return true
    } catch {}
  }
  return false
}

// The host runs inside a Claude Desktop session's environment (the plugin
// starts it), so the desktop's own host plumbing is in process.env: sockets,
// session ids and entrypoint stamps that belong to that window, not to a task
// this host runs. A detached engine gets a clean CLI environment instead.
const HOST_ONLY_ENV = [
  'CLAUDE_CODE_HOST_SESSION_ID',
  'CLAUDE_CODE_MESSAGING_SOCKET',
  'CLAUDE_CODE_MESSAGING_TOKEN',
  'CLAUDE_CODE_SESSION_ID',
  'CLAUDE_CODE_CHILD_SESSION',
  'CLAUDE_CODE_DIAGNOSTICS_FILE',
  'CLAUDE_PID',
  // The transcript is stamped with this: inherited, the desktop's own recovery
  // scan would take the task for one of its own and never offer to import it.
  'CLAUDE_CODE_ENTRYPOINT',
  'CLAUDE_CODE_ENTRYPOINT_ON_REQUESTS',
]

function engineEnv() {
  const env = { ...process.env, ...claudeEnv() }
  for (const key of HOST_ONLY_ENV) delete env[key]
  // Tells the lan-remote plugin loaded inside the engine that the bridge is
  // already driving this session through this host: it must not register the
  // session as a desktop window (the bridge would stop the engine as a takeover).
  env.CLAUDE_REMOTE_WAKE_ENGINE = '1'
  return env
}

function startEngine(params) {
  const id = String(params?.sessionId || '')
  if (!id) return { error: 'no-session' }
  const current = engines.get(id)
  if (current && current.child.exitCode === null) return { engine: current }
  const exe = claudeExecutable()
  if (!exe) return { error: 'claude-missing' }
  const args = ['--print', '--output-format', 'stream-json', '--input-format', 'stream-json', '--verbose']
  args.push(...(hasTranscript(id) ? ['--resume', id] : ['--session-id', id]))
  const model = String(params?.model || '')
  const effort = String(params?.effort || '')
  const permission = String(params?.permission || '')
  if (model) args.push('--model', model)
  if (effort) args.push('--effort', effort)
  if (permission) args.push('--permission-mode', permission)
  if (permission === 'bypassPermissions') args.push('--allow-dangerously-skip-permissions')
  let child
  try {
    child = spawn(exe, args, {
      cwd: params?.cwd || HOME,
      windowsHide: true,
      stdio: ['pipe', 'pipe', 'pipe'],
      env: engineEnv(),
    })
  } catch (err) {
    return { error: `wake-failed: ${err.message}` }
  }
  const engine = {
    id,
    child,
    ready: false,
    busy: false,
    queue: [],
    buffer: '',
    currentTool: '',
    cwd: params?.cwd || HOME,
    model,
    effort,
    lastSeen: Date.now(),
  }
  engines.set(id, engine)
  child.stdin.on('error', () => {})
  child.stdout.setEncoding('utf8')
  child.stdout.on('data', chunk => {
    engine.buffer += chunk
    let index
    while ((index = engine.buffer.indexOf('\n')) >= 0) {
      const line = engine.buffer.slice(0, index)
      engine.buffer = engine.buffer.slice(index + 1)
      if (line.trim()) onLine(engine, line)
    }
  })
  child.stderr.on('data', chunk => {
    engine.error = (engine.error + String(chunk)).slice(-1200)
  })
  child.on('error', err => {
    engine.error = String(err?.message || err)
  })
  child.on('exit', code => {
    if (engines.get(id) === engine) {
      engine.error = engine.error || `engine exited (${code})`
      exited.set(id, { code, error: engine.error.slice(-400), at: Date.now() })
      try {
        fs.appendFileSync(path.join(os.tmpdir(), 'claude-remote-wake-host.log'), `${new Date().toISOString()} engine ${id} exited (${code}): ${engine.error.slice(-400)}\n`)
      } catch {}
      engines.delete(id)
    }
  })
  write(engine, { type: 'control_request', request_id: `init-${++seq}`, request: { subtype: 'initialize', hooks: {} } })
  return { engine }
}

function stopEngine(id) {
  const engine = engines.get(id)
  if (!engine) return false
  try {
    fs.appendFileSync(path.join(os.tmpdir(), 'claude-remote-wake-host.log'), `${new Date().toISOString()} stopEngine ${id}\n`)
  } catch {}
  engines.delete(id)
  try {
    engine.child.kill()
  } catch {}
  return true
}

// --------------------------------------------------------------- the server

function handle(request) {
  const method = request.method
  const params = request.params || {}
  const id = String(params.sessionId || '')
  switch (method) {
    case 'list':
      return { engines: [...engines.values()].filter(e => e.child.exitCode === null).map(status) }
    case 'status': {
      const engine = engines.get(id)
      return {
        engine: engine && engine.child.exitCode === null ? status(engine) : null,
        exited: engine ? null : exited.get(id) || null,
      }
    }
    case 'wake': {
      const started = startEngine(params)
      if (started.error) return { error: started.error }
      return { engine: status(started.engine) }
    }
    case 'prompt': {
      const started = startEngine(params)
      if (started.error) return { error: started.error }
      sendPrompt(started.engine, String(params.text || ''))
      return { engine: status(started.engine) }
    }
    case 'abort': {
      const engine = engines.get(id)
      if (!engine || engine.child.exitCode !== null) return { error: 'not-live' }
      interrupt(engine)
      return { ok: true }
    }
    case 'stop':
      return { stopped: stopEngine(id) }
    default:
      return { error: 'unknown-method' }
  }
}

const server = net.createServer(socket => {
  socket.setEncoding('utf8')
  let buffer = ''
  socket.on('data', chunk => {
    buffer += chunk
    let index
    while ((index = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, index)
      buffer = buffer.slice(index + 1)
      if (!line.trim()) continue
      let request
      try {
        request = JSON.parse(line)
      } catch {
        continue
      }
      let result
      try {
        result = handle(request || {})
      } catch (err) {
        result = { error: `internal: ${err.message}` }
      }
      const reply = result && result.error ? { id: request.id, ok: false, error: result.error } : { id: request.id, ok: true, result: result || {} }
      try {
        socket.write(`${JSON.stringify(reply)}\n`)
      } catch {}
    }
  })
  socket.on('error', () => {})
})

server.on('error', err => {
  if (err.code === 'EADDRINUSE') {
    // Another wake host owns the engines: this one is not needed.
    process.exit(0)
  }
  throw err
})

// One host at a time: two bridges starting together both spawn one, and the
// loser would take the winner's port. The lock names the live host; a stale
// one (its process gone) is replaced. A holder on a different port is left
// alone: it serves another state dir.
const LOCK = path.join(STATE_DIR, 'wake-host.lock')
function lockHolder() {
  try {
    const raw = JSON.parse(fs.readFileSync(LOCK, 'utf8'))
    const pid = Number(raw?.pid) || 0
    if (!pid) return null
    process.kill(pid, 0)
    return raw
  } catch {
    return null
  }
}
try {
  fs.mkdirSync(STATE_DIR, { recursive: true })
  const holder = lockHolder()
  if (holder && Number(holder.port) === PORT) process.exit(0)
  fs.writeFileSync(LOCK, JSON.stringify({ pid: process.pid, port: PORT, at: Date.now() }))
} catch {}

server.listen(PORT, '127.0.0.1', () => {
  try {
    fs.mkdirSync(STATE_DIR, { recursive: true })
    fs.writeFileSync(path.join(STATE_DIR, 'wake-host.json'), JSON.stringify({ pid: process.pid, port: PORT, at: Date.now() }))
  } catch {}
})

// An engine idle for an hour is let go; one still working is never cut off.
setInterval(() => {
  for (const [id, engine] of engines) {
    if (!engine.busy && Date.now() - engine.lastSeen > 60 * 60 * 1000) stopEngine(id)
  }
}, 60000)

process.on('uncaughtException', err => {
  console.error('wake-host error:', err.stack || err.message)
})
