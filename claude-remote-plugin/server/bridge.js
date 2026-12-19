'use strict'

// Claude Remote bridge: a LAN-only host that exposes Claude Desktop sessions to
// the Claude Go phone app. The plugin half (hooks/register.tsx) registers live
// sessions over a loopback HTTP control port and executes commands the phone
// sends. Conversations themselves are read from Claude Code's transcript files,
// so sessions that are no longer live still appear as history.

const fs = require('fs')
const http = require('http')
const net = require('net')
const os = require('os')
const path = require('path')
const crypto = require('crypto')
const { spawn } = require('child_process')

const VERSION = '0.1.0'
// Overridable so a test instance can run beside the real one.
const TCP_PORT = Number(process.env.CLAUDE_REMOTE_TCP_PORT) || 43117
const CONTROL_PORT = Number(process.env.CLAUDE_REMOTE_CONTROL_PORT) || 43118
const UDP_PORT = Number(process.env.CLAUDE_REMOTE_UDP_PORT) || 43119
const HOME = os.homedir()
const STATE_DIR = process.env.CLAUDE_REMOTE_STATE_DIR || path.join(HOME, '.claude-remote')
const STATE_FILE = path.join(STATE_DIR, 'state.json')
const UPLOADS_DIR = path.join(STATE_DIR, 'uploads')
const PROJECTS_DIR = path.join(HOME, '.claude', 'projects')
// One JSON line may carry an uploaded image or file as base64 (a phone photo
// re-encoded at 2560px is a few MB).
const MAX_LINE_BYTES = 64 * 1024 * 1024
const MAX_UPLOAD_BYTES = 24 * 1024 * 1024
const LIVE_TIMEOUT_MS = 20000
const PAIR_WINDOW_MS = 5 * 60 * 1000
const PAIR_MAX_TRIES = 8

if (process.argv.includes('--detach')) {
  const { spawn } = require('child_process')
  spawn(process.execPath, [__filename], {
    detached: true,
    stdio: 'ignore',
    windowsHide: true,
  }).unref()
  process.exit(0)
}

fs.mkdirSync(STATE_DIR, { recursive: true })

function readState() {
  try {
    const raw = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'))
    if (raw && typeof raw === 'object') return raw
  } catch {}
  return {}
}

const state = readState()
state.hostId = state.hostId || crypto.randomBytes(8).toString('hex')
state.hostName = state.hostName || os.hostname()
state.devices = Array.isArray(state.devices) ? state.devices : []
state.discovery = state.discovery !== false
// The phone's own filing of the computer's tasks: pins live here; archive
// state follows the desktop app's records, with the phone's pick kept as an
// override stamped in archivedAt until the desktop's own state changes later.
state.archived = Array.isArray(state.archived) ? state.archived : []
state.archivedAt = state.archivedAt && typeof state.archivedAt === 'object' ? state.archivedAt : {}
state.pinned = Array.isArray(state.pinned) ? state.pinned : []
state.titles = state.titles && typeof state.titles === 'object' ? state.titles : {}
state.sessionSettings = state.sessionSettings && typeof state.sessionSettings === 'object' ? state.sessionSettings : {}

function saveState() {
  try {
    fs.writeFileSync(STATE_FILE, JSON.stringify(state, null, 2))
  } catch (err) {
    console.error('state save failed:', err.message)
  }
}

saveState()

let pairCode = randomCode()
const pairTries = new Map() // ip -> {count, since}

function randomCode() {
  return String(crypto.randomInt(0, 1000000)).padStart(6, '0')
}

const hashToken = token => crypto.createHash('sha256').update(token).digest('hex')

function lanAddresses() {
  const out = []
  for (const [name, list] of Object.entries(os.networkInterfaces())) {
    for (const item of list || []) {
      if (item.family === 'IPv4' && !item.internal && /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(item.address)) {
        const virtual = /vmware|vethernet|hyper-v|virtualbox|loopback|wsl/i.test(name)
        const hotspot = /本地连接|local area connection/i.test(name)
        const lan = /^192\.168\./.test(item.address) && !/^192\.168\.(119|225|192)\./.test(item.address)
        out.push({ name, address: item.address, score: (hotspot ? 4 : 0) + (virtual ? 0 : 2) + (lan ? 1 : 0) })
      }
    }
  }
  out.sort((a, b) => b.score - a.score)
  return out.map(({ name, address }) => ({ name, address }))
}

function primaryAddress() {
  return lanAddresses()[0]?.address || '127.0.0.1'
}

function pairUri(code) {
  const addresses = lanAddresses().map(item => item.address)
  const host = addresses[0] || '127.0.0.1'
  const rest = addresses.slice(1).join(',')
  const extra = rest ? `&addresses=${encodeURIComponent(rest)}` : ''
  return `clauderemote://pair?host=${encodeURIComponent(host)}&port=${TCP_PORT}&code=${encodeURIComponent(code)}&name=${encodeURIComponent(state.hostName)}${extra}`
}

// ---------------------------------------------------------------- transcripts

const sessions = new Map() // id -> session record
let sessionsDirty = true

function emptySession(id, file) {
  return {
    id,
    file,
    offset: 0,
    carry: '',
    cwd: '',
    project: '',
    title: '',
    model: '',
    permission: '',
    permissionAt: 0,
    question: null,
    version: '',
    gitBranch: '',
    createdAt: 0,
    updatedAt: 0,
    messages: [],
    updatedSeqs: new Set(),
    lastUsage: null,
    lastUserText: '',
    metaParsedAt: 0,
  }
}

function textOfContent(content) {
  if (typeof content === 'string') return content
  if (!Array.isArray(content)) return ''
  const parts = []
  for (const block of content) {
    if (!block || typeof block !== 'object') continue
    if (block.type === 'text' && typeof block.text === 'string') parts.push(block.text)
  }
  return parts.join('\n')
}

function cleanUserText(text) {
  if (!text) return ''
  let out = text
  // Injected context arrives inside XML-ish tags; keep only what the person typed.
  out = out.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '')
  out = out.replace(/<command-name>[\s\S]*?<\/command-name>/g, '')
  out = out.replace(/<command-message>[\s\S]*?<\/command-message>/g, '')
  out = out.replace(/<command-args>([\s\S]*?)<\/command-args>/g, '$1')
  out = out.replace(/<local-command-stdout>[\s\S]*?<\/local-command-stdout>/g, '')
  out = out.replace(/\[Request interrupted[^\]]*\]/g, '')
  return out.trim()
}

function summariseInput(input) {
  if (input == null) return ''
  try {
    const text = JSON.stringify(input)
    if (text.length <= 2400) return text
    // Long inputs (file bodies, diffs) are clipped field by field, not cut
    // mid-JSON: the phone reads the call's description and file name from it.
    const clip = (value, key) => {
      if (typeof value === 'string') {
        // Edit strings keep enough of both sides for the phone's line counts.
        const limit = key === 'old_string' || key === 'new_string' ? 4000 : key === 'description' || key === 'file_path' || key === 'command' ? 600 : 240
        return value.length > limit ? `${value.slice(0, limit)}…` : value
      }
      if (Array.isArray(value)) return value.slice(0, 20).map(item => clip(item, key))
      if (value && typeof value === 'object') {
        const out = {}
        for (const [k, v] of Object.entries(value)) out[k] = clip(v, k)
        return out
      }
      return value
    }
    return JSON.stringify(clip(input, ''))
  } catch {
    return ''
  }
}

function pushMessage(session, message) {
  message.seq = session.messages.length + 1
  session.messages.push(message)
  return message
}

/// Lines the prompt uses to hand Claude the files the phone uploaded
/// (`[附件：C:\...\x.png]`). The phone shows the picture itself, so they are not
/// part of the bubble's words.
const ATTACHMENT_NOTE = /^\[附件：(.*)\]$/

/// A user message's text without the lines that only hand files to Claude,
/// plus the pictures those lines name: an image path becomes a picture the
/// phone can draw.
function splitAttachments(text) {
  const kept = []
  const images = []
  for (const line of String(text || '').split('\n')) {
    const trimmed = line.trim()
    const note = ATTACHMENT_NOTE.exec(trimmed)
    const mention = trimmed.startsWith('@') ? trimmed.slice(1).trim() : ''
    const filePath = note ? note[1].trim() : mention
    const mediaType = filePath ? MEDIA_TYPES[path.extname(filePath).toLowerCase()] : ''
    if (mediaType && (note || /^[A-Za-z]:[\\/]|^\//.test(mention))) {
      images.push({ media: filePath, mediaType })
      continue
    }
    if (note) continue
    kept.push(line)
  }
  return { text: kept.join('\n').trim(), images }
}

/// An image block in a transcript, as the phone can draw it: the bridge saves
/// the bytes next to the task's uploads and answers `media` (a path the media
/// endpoint serves). A URL block keeps its URL.
function imageFromBlock(sessionId, block) {
  const source = block?.source
  if (!source || typeof source !== 'object') return null
  if (source.type === 'base64' && typeof source.data === 'string' && source.data) {
    const mediaType = String(source.media_type || 'image/png')
    const ext = mediaType === 'image/jpeg' ? '.jpg' : mediaType === 'image/webp' ? '.webp' : mediaType === 'image/gif' ? '.gif' : '.png'
    const dir = path.join(UPLOADS_DIR, String(sessionId).replace(/[^\w-]/g, ''))
    fs.mkdirSync(dir, { recursive: true })
    const data = Buffer.from(source.data, 'base64')
    // Named by content: the same picture read again (every restart re-reads
    // the transcripts) reuses its file instead of writing another copy.
    const digest = crypto.createHash('sha256').update(data).digest('hex').slice(0, 24)
    const target = path.join(dir, `t-${digest}${ext}`)
    try {
      if (!fs.existsSync(target)) fs.writeFileSync(target, data)
      return { media: target, mediaType }
    } catch {
      return null
    }
  }
  if (typeof source.url === 'string' && source.url) return { media: '', url: source.url, mediaType: String(source.media_type || 'image/png') }
  return null
}

function ingestLine(session, line) {
  let row
  try {
    row = JSON.parse(line)
  } catch {
    return
  }
  if (!row || typeof row !== 'object') return
  const at = row.timestamp ? Date.parse(row.timestamp) || Date.now() : Date.now()
  if (row.cwd && !session.cwd) session.cwd = row.cwd
  if (row.version && !session.version) session.version = row.version
  if (row.gitBranch && !session.gitBranch) session.gitBranch = row.gitBranch
  if (row.type === 'summary' && row.summary) {
    session.title = String(row.summary)
    return
  }
  // Machine-written companions (a picture's size note, injected context) are
  // not the person's words: the phone would show them as a bubble of their own.
  if (row.isMeta === true) return
  // 插话: words delivered into a running turn are written as a queued_command
  // attachment, not a user message. They are the person's words all the same;
  // without them the phone's pending bubble never hears its echo.
  if (row.type === 'attachment' && row.attachment?.type === 'queued_command') {
    const origin = row.attachment.origin?.kind
    if (origin === 'human' && typeof row.attachment.prompt === 'string' && !row.attachment.prompt.trimStart().startsWith('<')) {
      const split = splitAttachments(cleanUserText(row.attachment.prompt))
      const images = []
      for (const image of split.images) images.push(image)
      if (split.text || images.length) {
        if (!session.title && split.text) session.title = split.text.slice(0, 90)
        if (split.text) session.lastUserText = split.text
        pushMessage(session, { role: 'user', text: split.text, at, images })
      }
    }
    return
  }
  if (row.type === 'user') {
    // Each prompt row records the permission mode it ran under (auto, default,
    // acceptEdits, plan, bypassPermissions); the last one is the task's mode.
    if (typeof row.permissionMode === 'string' && row.permissionMode) {
      session.permission = row.permissionMode
      session.permissionAt = at
    }
    const content = row.message?.content
    let text = ''
    let hasToolResult = false
    const images = []
    if (typeof content === 'string') {
      text = cleanUserText(content)
    } else if (Array.isArray(content)) {
      for (const block of content) {
        if (!block || typeof block !== 'object') continue
        if (block.type === 'tool_result') {
          hasToolResult = true
          const id = block.tool_use_id
          const raw = textOfContent(block.content) || (typeof block.content === 'string' ? block.content : '')
          const resultText = raw.length > 4000 ? `${raw.slice(0, 4000)}…` : raw
          const resultImages = []
          if (Array.isArray(block.content)) {
            for (const inner of block.content) {
              if (inner?.type === 'image') {
                const image = imageFromBlock(session.id, inner)
                if (image) resultImages.push(image)
              }
            }
          }
          for (let i = session.messages.length - 1; i >= 0; i--) {
            const msg = session.messages[i]
            if (msg.role === 'tool' && msg.toolUseId === id) {
              // A result with no text (an image, an empty command) still means
              // the call finished; say so instead of leaving it "running".
              msg.result = resultText || (resultImages.length ? '（图片）' : '（无文本输出）')
              if (resultImages.length) msg.images = resultImages
              msg.isError = block.is_error === true
              // The phone already holds this message: say it changed.
              ;(session.updatedSeqs ||= new Set()).add(msg.seq)
              break
            }
          }
          // A question the person answered (here or on the phone) is settled.
          if (session.question && session.question.callId === id) session.question = null
        } else if (block.type === 'text') {
          text += (text ? '\n' : '') + block.text
        } else if (block.type === 'image') {
          const image = imageFromBlock(session.id, block)
          if (image) images.push(image)
        }
      }
      text = cleanUserText(text)
    }
    if (text || images.length) {
      // The files a phone message named are its pictures too, so both ends
      // show the image instead of a line of paths.
      const split = splitAttachments(text)
      for (const image of split.images) {
        if (!images.some(existing => existing.media === image.media)) images.push(image)
      }
      const shown = split.text
      if (!session.title && shown) session.title = shown.slice(0, 90)
      if (shown) session.lastUserText = shown
      pushMessage(session, { role: 'user', text: shown, at, images })
    } else if (hasToolResult) {
      // Result attached to its tool message above.
    }
    return
  }
  if (row.type === 'assistant') {
    const content = row.message?.content
    if (row.message?.model) session.model = row.message.model
    const usage = row.message?.usage
    const counted = usage
      ? {
          input: Number(usage.input_tokens) || 0,
          cacheRead: Number(usage.cache_read_input_tokens) || 0,
          cacheWrite: Number(usage.cache_creation_input_tokens) || 0,
        }
      : null
    // Every assistant row carries the context size, thinking and tool_use
    // rows too: the next text row may be a long way off (or never come after
    // a compaction), and the phone's context meter reads this.
    if (counted) session.lastUsage = counted
    if (!Array.isArray(content)) return
    for (const block of content) {
      if (!block || typeof block !== 'object') continue
      if (block.type === 'text' && typeof block.text === 'string' && block.text.trim()) {
        pushMessage(session, { role: 'assistant', text: block.text, at, model: row.message?.model || '', usage: counted })
      } else if (block.type === 'tool_use') {
        // AskUserQuestion parks the turn until the person picks an option; the
        // phone draws the same question card while the call has no result.
        if (block.name === 'AskUserQuestion' && block.id) {
          session.question = { callId: block.id, input: block.input || {}, at }
        }
        pushMessage(session, {
          role: 'tool',
          tool: block.name || 'tool',
          toolUseId: block.id,
          input: summariseInput(block.input),
          at,
        })
      }
    }
    return
  }
  if (row.type === 'system' && row.subtype === 'compact_boundary') {
    pushMessage(session, { role: 'system', text: '会话已压缩', at })
  }
}

function readNewLines(session) {
  let stat
  try {
    stat = fs.statSync(session.file)
  } catch {
    return false
  }
  if (stat.size === session.offset) {
    session.updatedAt = stat.mtimeMs
    return false
  }
  if (stat.size < session.offset) {
    session.offset = 0
    session.carry = ''
    session.messages = []
    session.updatedSeqs.clear()
    session.lastUsage = null
  }
  const length = stat.size - session.offset
  const buffer = Buffer.alloc(length)
  let fd
  try {
    fd = fs.openSync(session.file, 'r')
    fs.readSync(fd, buffer, 0, length, session.offset)
  } finally {
    if (fd !== undefined) fs.closeSync(fd)
  }
  session.offset = stat.size
  session.updatedAt = stat.mtimeMs
  const text = session.carry + buffer.toString('utf8')
  const lines = text.split('\n')
  session.carry = lines.pop() || ''
  const before = session.messages.length
  for (const line of lines) {
    if (line.trim()) ingestLine(session, line)
  }
  return session.messages.length !== before
}

function loadSession(file) {
  const id = path.basename(file, '.jsonl')
  let session = sessions.get(id)
  if (!session) {
    session = emptySession(id, file)
    sessions.set(id, session)
  }
  session.file = file
  readNewLines(session)
  if (!session.project && session.cwd) {
    session.project = path.basename(session.cwd) || session.cwd
  }
  if (!session.title && session.lastUserText) session.title = session.lastUserText.slice(0, 90)
  return session
}

function discoverSessionFiles() {
  const files = []
  let projects = []
  try {
    projects = fs.readdirSync(PROJECTS_DIR, { withFileTypes: true })
  } catch {
    return files
  }
  for (const project of projects) {
    if (!project.isDirectory()) continue
    const dir = path.join(PROJECTS_DIR, project.name)
    let entries = []
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true })
    } catch {
      continue
    }
    for (const entry of entries) {
      if (entry.isFile() && entry.name.endsWith('.jsonl')) {
        files.push(path.join(dir, entry.name))
      }
    }
  }
  return files
}

function refreshSessions() {
  for (const file of discoverSessionFiles()) {
    loadSession(file)
  }
  sessionsDirty = true
}

function sessionSummary(session) {
  const live = liveOf(session.id)
  const last = session.messages[session.messages.length - 1]
  let preview = ''
  if (last) {
    preview = (last.text || last.input || '').replace(/\s+/g, ' ').slice(0, 140)
    if (last.role === 'tool') preview = `${last.tool} ${preview}`.trim()
  }
  const status = live ? live.status : 'offline'
  const usage = contextUsage(session.id)
  return {
    id: session.id,
    title: state.titles[session.id] || live?.title || session.title || session.project || session.id,
    project: session.project || '',
    cwd: session.cwd || live?.cwd || '',
    model: sessionModel(session),
    effort: sessionEffort(session),
    version: session.version || '',
    gitBranch: session.gitBranch || '',
    status,
    live: Boolean(live),
    waking: waking.has(session.id),
    currentTool: live?.currentTool || '',
    updatedAt: Math.round(Math.max(session.updatedAt || 0, live?.lastSeen || 0)),
    createdAt: session.createdAt || 0,
    messageCount: session.messages.length,
    preview,
    lastRole: last?.role || '',
    turnId: live?.turnId || '',
    archived: sessionArchived(session),
    pinned: state.pinned.includes(session.id),
    permission: sessionPermission(session),
    question: session.question && !session.question.answeredAt
      ? {          callId: session.question.callId,
          at: session.question.at,          // Answered on the phone by the plugin: the plugin is waiting on it
          // right now. Otherwise the phone may still answer (as the person's
          // next message) when the task is live and no tool result exists.
          // A question can be answered on the phone whenever the task is live
          // (the desktop window's dialog, or the engine's turn) and the call
          // has no result yet. The plugin's own wait (questionWaits) is one
          // path; the other hands the answer to the task as its next message.
          askable:
            questionWaits.has(`${session.id}|${session.question.callId}`) ||
            (Boolean(liveOf(session.id)) && !session.messages.some(message => message.role === 'tool' && message.toolUseId === session.question.callId && message.result)),
          questions: Array.isArray(session.question.input?.questions) ? session.question.input.questions : [],
        }
      : null,
    contextTokens: usage.tokens,
    contextWindow: usage.window,
  }
}

/// Claude Desktop keeps a small JSON record for each task under
/// `%LOCALAPPDATA%\Claude-3p\claude-code-sessions\<account>\<store>\local_*.json`;
/// its `permissionMode` is what the desktop's own mode menu shows for the task.
const DESKTOP_SESSIONS_DIR = path.join(
  process.env.LOCALAPPDATA || path.join(HOME, 'AppData', 'Local'),
  'Claude-3p',
  'claude-code-sessions',
)
const desktopFileCache = new Map() // path -> { mtimeMs, id, mode, archived, model, effort, focusAt }
const desktopModeSeen = new Map() // session id -> { mode, at } (when the desktop mode last changed)
const desktopArchiveSeen = new Map() // session id -> { archived, at } (when the desktop archive state last changed)
const desktopModelSeen = new Map() // session id -> { model, at }
const desktopEffortSeen = new Map() // session id -> { effort, at }
let desktopRecordsCache = { at: 0, records: new Map() }

function desktopRecords() {
  const now = Date.now()
  if (now - desktopRecordsCache.at < 1500) return desktopRecordsCache.records
  const paths = []
  const walk = dir => {
    let entries
    try { entries = fs.readdirSync(dir, { withFileTypes: true }) } catch { return }
    for (const entry of entries) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) walk(full)
      else if (entry.isFile() && entry.name.startsWith('local_') && entry.name.endsWith('.json')) paths.push(full)
    }
  }
  walk(DESKTOP_SESSIONS_DIR)
  const livePaths = new Set(paths)
  for (const file of [...desktopFileCache.keys()]) if (!livePaths.has(file)) desktopFileCache.delete(file)
  const records = new Map()
  for (const file of paths) {
    let stat
    try { stat = fs.statSync(file) } catch { continue }
    let cached = desktopFileCache.get(file)
    if (!cached || cached.mtimeMs !== stat.mtimeMs) {
      try {
        const raw = JSON.parse(fs.readFileSync(file, 'utf8'))
        cached = {
          mtimeMs: stat.mtimeMs,
          id: typeof raw?.cliSessionId === 'string' ? raw.cliSessionId : '',
          mode: typeof raw?.permissionMode === 'string' ? raw.permissionMode : '',
          archived: raw?.isArchived === true,
          model: typeof raw?.model === 'string' ? raw.model : '',
          effort: typeof raw?.effort === 'string' ? raw.effort : '',
          focusAt: Number(raw?.lastFocusedAt) || 0,
          title: typeof raw?.title === 'string' ? raw.title : '',
          createdAt: Number(raw?.createdAt) || 0,
          sessionId: typeof raw?.sessionId === 'string' ? raw.sessionId : '',
          cwd: typeof raw?.cwd === 'string' ? raw.cwd : '',
        }
      } catch {
        cached = { mtimeMs: stat.mtimeMs, id: '', mode: '', archived: false, model: '', effort: '', focusAt: 0, title: '', createdAt: 0, sessionId: '', cwd: '' }
      }
      desktopFileCache.set(file, cached)
    }
    if (!cached.id) continue
    const prior = records.get(cached.id)
    if (!prior || cached.mtimeMs > prior.mtimeMs) records.set(cached.id, cached)
  }
  for (const [id, record] of records) {
    const last = desktopModeSeen.get(id)
    if (!last || last.mode !== record.mode) desktopModeSeen.set(id, { mode: record.mode, at: record.mtimeMs })
    const lastArchive = desktopArchiveSeen.get(id)
    if (!lastArchive || lastArchive.archived !== record.archived) {
      desktopArchiveSeen.set(id, { archived: record.archived, at: record.mtimeMs })
    }
    const lastModel = desktopModelSeen.get(id)
    if (!lastModel || lastModel.model !== record.model) desktopModelSeen.set(id, { model: record.model, at: record.mtimeMs })
    const lastEffort = desktopEffortSeen.get(id)
    if (!lastEffort || lastEffort.effort !== record.effort) desktopEffortSeen.set(id, { effort: record.effort, at: record.mtimeMs })
  }
  for (const id of [...desktopModeSeen.keys()]) if (!records.has(id)) desktopModeSeen.delete(id)
  for (const id of [...desktopArchiveSeen.keys()]) if (!records.has(id)) desktopArchiveSeen.delete(id)
  for (const id of [...desktopModelSeen.keys()]) if (!records.has(id)) desktopModelSeen.delete(id)
  for (const id of [...desktopEffortSeen.keys()]) if (!records.has(id)) desktopEffortSeen.delete(id)
  desktopRecordsCache = { at: now, records }
  return records
}

/// Whether this task is filed away. Tasks the desktop app knows follow its own
/// archive state; a pick made on the phone wins until the desktop's state
/// changes later. A task that exists only on the phone (no record in the
/// desktop app) is kept in the archive, so the drawer's main list is exactly
/// the computer's list.
function sessionArchived(session) {
  desktopRecords()
  const desktop = desktopArchiveSeen.get(session.id)
  if (!desktopRecordsCache.records.has(session.id) && !liveSessions.has(session.id) && !waking.has(session.id)) {
    return true
  }
  const phoneAt = Number(state.archivedAt[session.id]) || 0
  if (desktop && phoneAt <= desktop.at) return desktop.archived
  return state.archived.includes(session.id)
}

function inComputerList(session) {
  desktopRecords()
  return (
    desktopRecordsCache.records.has(session.id) ||
    liveSessions.has(session.id) ||
    waking.has(session.id) ||
    sessionExtras(session.id).phone === true
  )
}

/// The permission mode the computer has for this task. A task running on the
/// computer follows the desktop's record; a pick saved from the phone applies
/// the next wake and stays shown until the computer's own mode is newer.
function sessionPermission(session) {
  desktopRecords()
  const extras = sessionExtras(session.id)
  const desktop = desktopModeSeen.get(session.id)
  // Running on the computer right now: the window's own mode is the truth.
  // Otherwise a pick made on the phone (with a time) wins over what the
  // transcript last recorded, so the pill shows what the next wake will use.
  if (liveOf(session.id)) {
    return desktop?.mode || extras.permission || session.permission || 'default'
  }
  let mode = 'default'
  let at = 0
  const offer = (value, when) => {
    if (!value) return
    const time = Number(when) || 0
    if (time >= at) {
      mode = value
      at = time
    }
  }
  offer(extras.permission, extras.permissionAt)
  if (desktop) offer(desktop.mode, desktop.at)
  offer(session.permission, session.permissionAt)
  return mode
}

/// The model this task runs with: the whole model id the desktop app records
/// for it (e.g. `mythos-magpie-1505138152[1m]`), a pick saved from the phone,
/// and only then the response-side id the transcript carries.
function sessionModel(session) {
  desktopRecords()
  const extras = sessionExtras(session.id)
  const desktop = desktopModelSeen.get(session.id)
  let model = ''
  let at = 0
  const offer = (value, when) => {
    if (!value) return
    const time = Number(when) || 0
    if (time >= at) {
      model = value
      at = time
    }
  }
  offer(extras.model, extras.modelAt)
  if (desktop) offer(desktop.model, desktop.at)
  return model || extras.model || desktop?.model || session.model || ''
}

/// The reasoning effort this task runs with (`low`, `high`, `max`, ...).
function sessionEffort(session) {
  desktopRecords()
  const extras = sessionExtras(session.id)
  const desktop = desktopEffortSeen.get(session.id)
  let effort = ''
  let at = 0
  const offer = (value, when) => {
    if (!value) return
    const time = Number(when) || 0
    if (time >= at) {
      effort = value
      at = time
    }
  }
  offer(extras.effort, extras.effortAt)
  if (desktop) offer(desktop.effort, desktop.at)
  return effort || extras.effort || desktop?.effort || ''
}

/// The permission mode the desktop's window is running a task in right now
/// (the plugin registers it), or null when it has not said.
function desktopLivePermission(sessionId) {
  const live = liveSessions.get(sessionId)
  return live && typeof live.permission === 'string' && live.permission ? live.permission : null
}

/// Per-session settings the phone picked (a model, a permission mode). They
/// survive restarts because waking a task uses them.
function sessionExtras(id) {
  const map = state.sessionSettings && typeof state.sessionSettings === 'object' ? state.sessionSettings : {}
  return map[id] || {}
}

function setSessionExtra(id, patch) {
  const map = state.sessionSettings && typeof state.sessionSettings === 'object' ? { ...state.sessionSettings } : {}
  map[id] = { ...(map[id] || {}), ...patch }
  state.sessionSettings = map
  saveState()
}

/// What the model has in context: the last assistant turn's prompt tokens over
/// the window Claude Code compacts at.
function contextUsage(id) {
  const session = sessions.get(id)
  const window = contextWindow()
  if (!session) return { tokens: 0, window }
  const latest = session.lastUsage
  if (latest) return { tokens: latest.input + latest.cacheRead + latest.cacheWrite, window }
  if (!session.messages.length) return { tokens: 0, window }
  for (let i = session.messages.length - 1; i >= 0; i--) {
    const usage = session.messages[i].usage
    if (usage) return { tokens: usage.input + usage.cacheRead + usage.cacheWrite, window }
  }
  return { tokens: 0, window }
}

let cachedWindow = 0
function contextWindow() {
  if (cachedWindow) return cachedWindow
  let value = 0
  try {
    const settings = JSON.parse(fs.readFileSync(path.join(HOME, '.claude', 'settings.json'), 'utf8'))
    value = Number(settings?.env?.CLAUDE_CODE_MAX_CONTEXT_TOKENS) || 0
    if (!value && settings?.modelSettings && typeof settings.modelSettings === 'object') {
      for (const entry of Object.values(settings.modelSettings)) {
        const size = Number(entry?.autoCompactWindow) || 0
        if (size > value) value = size
      }
    }
  } catch {}
  cachedWindow = value || 200000
  return cachedWindow
}

/// The models a task can run with: what this computer's gateway serves
/// (`/v1/models` — a magpie proxy lists its routing groups and workbuddy tiers
/// there), then any model the transcripts show that the gateway no longer
/// names, so a task already on one can keep it.
async function modelCatalog() {
  const used = new Map()
  for (const session of sessions.values()) {
    for (let i = session.messages.length - 1; i >= 0; i--) {
      const model = session.messages[i].model
      if (!model) continue
      used.set(model, (used.get(model) || 0) + 1)
      break
    }
  }
  const models = []
  const seen = new Set()
  for (const model of await gatewayModels()) {
    models.push({ id: model.id, label: model.label, levels: model.levels || [], sessions: used.get(model.id) || 0 })
    seen.add(model.id)
  }
  for (const [id, count] of used) {
    if (seen.has(id)) continue
    models.push({ id, label: '', levels: [], sessions: count })
    seen.add(id)
  }
  // The default a new task inherits on this computer: the model and effort of
  // the desktop's most recently focused task (magpie's own gateway names),
  // falling back to the model in the user's Claude settings on a plain install.
  let preferred = ''
  let preferredEffort = ''
  let latest = null
  for (const record of desktopRecords().values()) {
    if (!record.model) continue
    if (!latest || (record.focusAt || record.mtimeMs) > (latest.focusAt || latest.mtimeMs)) latest = record
  }
  if (latest) {
    preferred = latest.model
    preferredEffort = latest.effort || ''
    if (!seen.has(preferred)) {
      // The desktop app may keep Claude Code's `[1m]` selector on the id while
      // the gateway lists the plain id.
      const base = preferred.replace(/\[1m\]$/, '')
      if (seen.has(base)) preferred = base
    }
  }
  if (!preferred) {
    try {
      const settings = JSON.parse(fs.readFileSync(path.join(HOME, '.claude', 'settings.json'), 'utf8'))
      preferred = typeof settings?.model === 'string' ? settings.model : ''
    } catch {}
  }
  if (!preferred) preferred = models[0]?.id || ''
  if (preferred && !seen.has(preferred)) models.unshift({ id: preferred, label: '', levels: [], sessions: 0 })
  if (!preferredEffort) {
    const entry = models.find(model => model.id === preferred)
    preferredEffort = entry?.levels?.length ? entry.levels[entry.levels.length - 1] : ''
  }
  return { models, preferred, effort: preferredEffort, window: contextWindow() }
}

/// What the local gateway says it serves, read once and kept for a moment so a
/// picker opening does not wait on it. A machine without one (a plain Claude
/// install) simply has the transcripts' models.
let gatewayCache = { at: 0, models: [] }
let gatewayReading = null

async function gatewayModels() {
  if (gatewayCache.at && Date.now() - gatewayCache.at < 30000) return gatewayCache.models
  const base = gatewayBaseUrl()
  if (!base) return gatewayCache.models
  // One read at a time: a second picker opening joins the read in flight.
  if (gatewayReading) return gatewayReading
  gatewayReading = readGatewayModels(base)
  try {
    return await gatewayReading
  } finally {
    gatewayReading = null
  }
}

function readGatewayModels(base) {
  return new Promise(resolve => {
    const done = models => {
      if (models) gatewayCache = { at: Date.now(), models }
      resolve(models || gatewayCache.models)
    }
    const headers = {}
    const token = claudeEnv().ANTHROPIC_AUTH_TOKEN || claudeEnv().ANTHROPIC_API_KEY
    if (token) headers.Authorization = `Bearer ${token}`
    const request = http.get(`${base.replace(/\/$/, '')}/v1/models`, { timeout: 4000, headers }, res => {
      let body = ''
      res.setEncoding('utf8')
      res.on('data', chunk => {
        body += chunk
        if (body.length > 4 * 1024 * 1024) res.destroy()
      })
      res.on('end', () => {
        const parsed = safeJson(body)
        const models = []
        for (const raw of Array.isArray(parsed?.data) ? parsed.data : []) {
          if (typeof raw?.id !== 'string' || !raw.id) continue
          // `magpie_label` carries the vendor's own wording ("ds4.1f 400K ·
          // routing group"); `display_name` is its short form.
          const label = String(raw.magpie_label || raw.display_name || '').trim()
          const levels = Array.isArray(raw.reasoning_levels)
            ? raw.reasoning_levels.filter(level => typeof level === 'string' && level)
            : Array.isArray(raw.supported_reasoning_levels)
              ? raw.supported_reasoning_levels.map(entry => entry?.effort).filter(level => typeof level === 'string' && level)
              : []
          models.push({ id: raw.id, label, levels })
        }
        // A gateway with no models is still a real answer: it says so.
        done(models.length ? models : null)
      })
    })
    // A gateway that is not there is retried on the next call, never cached
    // as "no models".
    request.on('error', () => done(null))
    request.on('timeout', () => {
      request.destroy()
      done(null)
    })
  })
}

function safeJson(text) {
  try {
    return JSON.parse(text)
  } catch {
    return null
  }
}

/// The gateway a task's model ids resolve through. Claude Desktop's own
/// sessions reach the loopback proxy it starts; `~/.claude-remote/config.json`'s
/// `gatewayUrl` names another.
function gatewayBaseUrl() {
  try {
    const raw = fs.readFileSync(path.join(STATE_DIR, 'config.json'), 'utf8')
    const parsed = JSON.parse(raw)
    if (typeof parsed.gatewayUrl === 'string' && parsed.gatewayUrl) return parsed.gatewayUrl
  } catch {}
  return 'http://127.0.0.1:3425'
}

function listSessionSummaries() {
  const out = []
  for (const session of sessions.values()) {
    if (session.messages.length === 0 && !liveSessions.has(session.id) && !waking.has(session.id)) continue
    if (!inComputerList(session)) continue
    out.push(sessionSummary(session))
  }
  out.sort((a, b) => Number(b.pinned) - Number(a.pinned) || b.updatedAt - a.updatedAt)
  return out.slice(0, 200)
}

// ----------------------------------------------------------------- live state

const liveSessions = new Map() // sessionId -> {status, currentTool, turnId, lastSeen, cwd, model, title}
const commands = new Map() // sessionId -> [{id, type, text, at}]
// Tasks the phone asked to wake: the computer's CLI is starting them again, so
// the drawer shows them coming up rather than dead.
const waking = new Set()
// The plugin's answer to the last command it took, per session (diagnostics).
const commandResults = new Map()
let commandSeq = 0
// Questions the plugin handed to the phone (callId -> { result, cancelled, at }),
// and the ones it is still waiting on.
const questionAnswers = new Map()
const questionWaits = new Set() // `${sessionId}|${callId}`
// What a `create` command the phone sent to the desktop came back with, by
// command id (its result is read once and then dropped).
const createResults = new Map() // commandId -> { ok, error, created }
const createWaiting = new Set() // command ids a create is waiting on
// Sessions whose desktop refused a create recently (not the person's own turn
// there, or the classifier): not asked again for a while.
const refusedAt = new Map() // sessionId -> at
function touchLive(sessionId, patch) {
  const previous = liveSessions.get(sessionId) || {
    status: 'idle',
    currentTool: '',
    turnId: '',
    cwd: '',
    model: '',
    title: '',
    permission: '',
  }
  const next = { ...previous, ...patch, lastSeen: Date.now() }
  liveSessions.set(sessionId, next)
  const changed =
    previous.status !== next.status ||
    previous.currentTool !== next.currentTool ||
    previous.turnId !== next.turnId ||
    previous.title !== next.title ||
    previous.model !== next.model ||
    previous.cwd !== next.cwd ||
    previous.permission !== next.permission ||
    JSON.stringify(previous.capabilities || []) !== JSON.stringify(next.capabilities || [])
  if (changed) {
    sessionsDirty = true
    broadcast({ event: 'session.status', data: { sessionId, ...next } })
  }
  return next
}

function pruneLive() {
  const now = Date.now()
  for (const [id, live] of liveSessions) {
    if (now - live.lastSeen > LIVE_TIMEOUT_MS) {
      liveSessions.delete(id)
      sessionsDirty = true
      broadcast({ event: 'session.status', data: { sessionId: id, status: 'offline', live: false } })
    }
  }
}

/// Claude Code's own live-session registry (`~/.claude/sessions/<pid>.json`):
/// every running CLI (Claude Desktop's or one this bridge started) has one.
/// It says which tasks are live even before a plugin hook has checked in.
const CLAUDE_LIVE_DIR = path.join(HOME, '.claude', 'sessions')
let liveRegistryCache = { at: 0, map: new Map() }

function processAlive(pid) {
  try {
    process.kill(pid, 0)
    return true
  } catch (err) {
    return Boolean(err && err.code === 'EPERM')
  }
}

function liveRegistry() {
  const now = Date.now()
  if (now - liveRegistryCache.at < 800) return liveRegistryCache.map
  const map = new Map()
  let entries = []
  try { entries = fs.readdirSync(CLAUDE_LIVE_DIR, { withFileTypes: true }) } catch {}
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith('.json')) continue
    try {
      const raw = JSON.parse(fs.readFileSync(path.join(CLAUDE_LIVE_DIR, entry.name), 'utf8'))
      const id = typeof raw?.sessionId === 'string' ? raw.sessionId : ''
      const pid = Number(raw?.pid) || 0
      if (!id || !pid || !processAlive(pid)) continue
      map.set(id, {
        pid,
        status: raw.status === 'busy' ? 'working' : 'idle',
        cwd: typeof raw.cwd === 'string' ? raw.cwd : '',
        name: typeof raw.name === 'string' ? raw.name : '',
        updatedAt: Number(raw.updatedAt) || Number(raw.statusUpdatedAt) || now,
      })
    } catch {}
  }
  liveRegistryCache = { at: now, map }
  return map
}

/// What the bridge knows about a task being live: the plugin's registration
/// first, then an engine the wake host runs for it, then the CLI's own registry.
function liveOf(sessionId) {
  const engine = wakeHostEngines.get(sessionId)
  // An engine still finishing the phone's turn (the desktop window opened the
  // task meanwhile) is what is actually working: say so until the turn ends.
  if (engine && engine.live && engine.status === 'working') {
    return {
      status: 'working',
      currentTool: engine.currentTool || '',
      turnId: '',
      cwd: engine.cwd,
      model: engine.model || '',
      title: '',
      lastSeen: engine.lastSeen || Date.now(),
    }
  }
  const plugin = liveSessions.get(sessionId)
  if (plugin) return plugin
  if (engine && engine.live) {
    return {
      status: 'idle',
      currentTool: engine.currentTool || '',
      turnId: '',
      cwd: engine.cwd,
      model: engine.model || '',
      title: '',
      lastSeen: engine.lastSeen || Date.now(),
    }
  }
  const registry = liveRegistry().get(sessionId)
  if (registry) {
    return {
      status: registry.status,
      currentTool: '',
      turnId: '',
      cwd: registry.cwd,
      model: '',
      title: registry.name,
      lastSeen: registry.updatedAt,
    }
  }
  return null
}

/// Whether the wake host runs an engine for [sessionId], or null.
function ownEngine(sessionId) {
  const engine = wakeHostEngines.get(sessionId)
  return engine && engine.live ? engine : null
}

/// Whether some other Claude Code process (Claude Desktop's window, a terminal)
/// is running this task. Two engines on one transcript both append to it, and
/// neither sees the other's turns in its own window: the phone's words then
/// never show up on the computer.
function externalLive(sessionId) {
  const registry = liveRegistry().get(sessionId)
  if (!registry) return false
  const engine = wakeHostEngines.get(sessionId)
  return !(engine && engine.live && engine.pid === registry.pid)
}

function stopEngine(engine) {
  if (!engine) return
  wakeHostEngines.delete(engine.sessionId || engine.id)
  waking.delete(engine.sessionId || engine.id)
  void wakeHostRequest('stop', { sessionId: engine.sessionId || engine.id }).catch(() => {})
}

/// The desktop window has taken a task over from the phone's engine: stop the
/// engine — but an engine in the middle of a turn finishes that turn first.
/// Killing it mid-turn (what opening the task in the desktop window does) cut
/// the reply off: the transcript got an "interrupted tool call" and the phone
/// never saw an answer. Once the turn is over (engine idle or gone) the engine
/// is stopped as before; a long-running turn is never cut off by a timeout.
const retireLater = new Set() // sessionIds whose engine should stop once idle
function retireEngine(id) {
  const engine = ownEngine(id)
  if (!engine) return
  if (engine.status === 'working') {
    retireLater.add(id)
    return
  }
  retireLater.delete(id)
  stopEngine(engine)
}

function sweepRetiredEngines() {
  for (const id of [...retireLater]) {
    const engine = ownEngine(id)
    if (!engine) {
      retireLater.delete(id)
      continue
    }
    if (engine.status === 'working') continue
    retireLater.delete(id)
    stopEngine(engine)
  }
}

/// A task the phone starts while Claude Desktop is open: the desktop's own
/// new-session path (the plugin asks its `start_session` tool) creates the task
/// in its list at once, with the model, effort and permission the phone picked.
/// Resolves once the desktop's record names the new task's CLI id (its live
/// registration then carries it to the phone).
async function createViaDesktop(text, cwd, model, effort, permission) {
  // Sessions whose plugin build can start tasks through the desktop, the
  // phone's workspace first and idle before busy. The desktop lets a session
  // start another only when its current turn is the person's own words there
  // (and the auto-mode classifier may refuse), so each is tried in turn and
  // the first that answers settles it; a refusal is remembered for a while.
  const capable = [...liveSessions.entries()].filter(([, live]) => Array.isArray(live.capabilities) && live.capabilities.includes('create'))
  const sameCwd = ([, live]) => Boolean(cwd) && (live.cwd || '').toLowerCase() === cwd.toLowerCase()
  const idle = ([, live]) => live.status !== 'working'
  const fresh = ([id]) => (refusedAt.get(id) || 0) < Date.now() - 5 * 60 * 1000
  const ordered = [
    ...capable.filter(entry => sameCwd(entry) && idle(entry) && fresh(entry)),
    ...capable.filter(entry => !sameCwd(entry) && idle(entry) && fresh(entry)),
    ...capable.filter(entry => sameCwd(entry) && !idle(entry) && fresh(entry)),
    ...capable.filter(entry => !sameCwd(entry) && !idle(entry) && fresh(entry)),
  ]
  if (!ordered.length) return { error: 'no-desktop' }
  let lastError = 'no-desktop'
  for (const [target] of ordered) {
    const result = await createOnDesktop(target, text, cwd, model, effort, permission, 8000)
    if (result.sessionId) {
      refusedAt.delete(target)
      return result
    }
    lastError = result.error || lastError
    if (result.error === 'create-timeout') break
    refusedAt.set(target, Date.now())
  }
  return { error: lastError }
}

async function createOnDesktop(target, text, cwd, model, effort, permission, waitMs) {
  const known = new Set(desktopRecords().keys())
  const commandId = enqueueCommand(target, { type: 'create', text, cwd, model, effort, permission })
  createWaiting.add(commandId)
  // The desktop starts the session in its own time: any answer — success or
  // the reason it failed — ends the wait.
  const deadline = Date.now() + waitMs
  while (Date.now() < deadline) {
    await new Promise(resolve => setTimeout(resolve, 250))
    const result = createResults.get(commandId)
    if (!result) continue
    createResults.delete(commandId)
    if (!result.ok) return { error: `create-failed: ${result.error || 'unknown'}` }
    const created = result.created && typeof result.created.localId === 'string' ? result.created.localId : ''
    const record = desktopRecordFor(created, known)
    if (record) return { sessionId: record.id, viaDesktop: true }
    if (created) return { sessionId: created, viaDesktop: true }
    return { error: 'create-failed: no-session-id' }
  }
  createWaiting.delete(commandId)
  cancelCommand(target, commandId)
  return { error: 'create-timeout' }
}

/// The desktop record of a session the desktop just started: its local id (as
/// start_session named it) or the record that appeared since [known].
function desktopRecordFor(localId, known) {
  desktopRecordsCache = { at: 0, records: new Map() }
  desktopFileCache.clear()
  const records = desktopRecords()
  if (localId) {
    for (const record of records.values()) {
      if (record.sessionId === localId || record.id === localId) return record
    }
  }
  for (const record of records.values()) {
    if (!known.has(record.id)) return record
  }
  return null
}

function enqueueCommand(sessionId, command) {
  const list = commands.get(sessionId) || []
  const id = `${Date.now().toString(36)}-${++commandSeq}`
  list.push({ ...command, id, at: Date.now(), takenAt: 0 })
  commands.set(sessionId, list)
  saveCommands()
  return id
}

/// Handed-over commands outlive a bridge restart: the plugin reload that
/// restarts the bridge can otherwise swallow a phone prompt nobody answers.
function saveCommands() {
  const saved = {}
  for (const [sessionId, list] of commands) {
    const kept = list.filter(command => Date.now() - command.at < 10 * 60 * 1000)
    if (kept.length) saved[sessionId] = kept
  }
  state.commands = saved
  saveState()
}

function restoreCommands() {
  const saved = state.commands && typeof state.commands === 'object' ? state.commands : {}
  for (const [sessionId, list] of Object.entries(saved)) {
    if (!Array.isArray(list)) continue
    const kept = list
      .filter(command => command && typeof command.id === 'string' && Date.now() - Number(command.at) < 10 * 60 * 1000)
      .map(command => ({ ...command, takenAt: 0 }))
    if (kept.length) commands.set(sessionId, kept)
  }
}

/// Hands the plugin the commands it has not taken yet. Taken commands stay in
/// the queue until their result arrives, so one that the plugin took but never
/// ran (its loop died mid-delivery, the window closed) is handed over again
/// instead of being lost; the plugin drops a redelivery it has already
/// delivered (the transcript echo is its record).
function takeCommands(sessionId) {
  const list = commands.get(sessionId)
  if (!list || !list.length) return []
  const now = Date.now()
  const out = []
  for (const command of list) {
    // A command the plugin took and never answered, for a while: hand it over
    // again (the next delivery is the same id, so the phone's bubble stays).
    if (command.takenAt && now - command.takenAt < 20000) continue
    command.takenAt = now
    out.push(command)
  }
  return out
}

function commandAnswered(sessionId, commandId) {
  const list = commands.get(sessionId)
  if (!list) return
  const index = list.findIndex(command => command.id === commandId)
  if (index < 0) return
  list.splice(index, 1)
  if (!list.length) commands.delete(sessionId)
  saveCommands()
}

function cancelCommand(sessionId, commandId) {
  const list = commands.get(sessionId)
  if (!list) return false
  const index = list.findIndex(command => command.id === commandId)
  if (index < 0) return false
  list.splice(index, 1)
  if (!list.length) commands.delete(sessionId)
  saveCommands()
  return true
}

/// Saves one phone attachment under ~/.claude-remote/uploads and answers its
/// path, which the prompt names so Claude can read it with its Read tool.
function saveUpload(sessionId, file) {
  const data = typeof file?.data === 'string' ? Buffer.from(file.data, 'base64') : Buffer.alloc(0)
  if (!data.length || data.length > MAX_UPLOAD_BYTES) return ''
  const name = String(file?.name || 'file')
    .replace(/[\\/:*?"<>|\u0000-\u001f]/g, '_')
    .slice(-80) || 'file'
  const dir = path.join(UPLOADS_DIR, String(sessionId).replace(/[^\w-]/g, ''))
  fs.mkdirSync(dir, { recursive: true })
  const target = path.join(dir, `${Date.now().toString(36)}-${crypto.randomBytes(3).toString('hex')}-${name}`)
  fs.writeFileSync(target, data)
  return target
}

const MEDIA_TYPES = { '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.gif': 'image/gif' }

/// Where a path the transcript refers to actually lives: an upload this bridge
/// saved, a file under the session's workspace, or an absolute path on this
/// computer. Null when it is none of those or has gone away.
function resolveMediaPath(sessionId, raw) {
  const value = String(raw || '').trim()
  if (!value) return null
  const candidates = []
  if (path.isAbsolute(value)) candidates.push(value)
  const uploads = path.join(UPLOADS_DIR, String(sessionId).replace(/[^\w-]/g, ''))
  candidates.push(path.join(uploads, path.basename(value)))
  const session = sessions.get(sessionId)
  if (session?.cwd) candidates.push(path.resolve(session.cwd, value))
  for (const candidate of candidates) {
    try {
      const stat = fs.statSync(candidate)
      if (stat.isFile() && stat.size <= MAX_UPLOAD_BYTES) return candidate
    } catch {}
  }
  return null
}

// ------------------------------------------------------------------- devices

function devicesPublic() {
  return state.devices.map(d => ({ id: d.id, name: d.name, pairedAt: d.pairedAt, lastSeen: d.lastSeen }))
}

function findDeviceByToken(token) {
  if (!token || typeof token !== 'string') return null
  const digest = hashToken(token)
  return state.devices.find(d => d.hash === digest) || null
}

function pairDevice(code, deviceName, ip) {
  const now = Date.now()
  const entry = pairTries.get(ip) || { count: 0, since: now }
  if (now - entry.since > PAIR_WINDOW_MS) {
    entry.count = 0
    entry.since = now
  }
  entry.count += 1
  pairTries.set(ip, entry)
  if (entry.count > PAIR_MAX_TRIES) return { error: 'too-many-attempts' }
  if (!code || code !== pairCode) return { error: 'wrong-code' }
  const token = crypto.randomBytes(24).toString('hex')
  const device = {
    id: crypto.randomBytes(6).toString('hex'),
    name: (deviceName || '手机').toString().slice(0, 60),
    hash: hashToken(token),
    pairedAt: now,
    lastSeen: now,
  }
  state.devices.push(device)
  saveState()
  return { token, device: { id: device.id, name: device.name } }
}

// --------------------------------------------------------------------- server

const clients = new Set()

function broadcast(message) {
  const line = `${JSON.stringify(message)}\n`
  for (const socket of clients) {
    if (socket.writable) socket.write(line)
  }
}

function send(socket, message) {
  if (socket.writable) socket.write(`${JSON.stringify(message)}\n`)
}

function isPrivateIp(ip) {
  if (!ip) return false
  const clean = ip.replace(/^::ffff:/, '')
  return (
    clean === '127.0.0.1' ||
    clean === '::1' ||
    /^10\./.test(clean) ||
    /^192\.168\./.test(clean) ||
    /^172\.(1[6-9]|2\d|3[01])\./.test(clean) ||
    /^169\.254\./.test(clean)
  )
}

function methods(socket, client) {
  return {
    hello(params) {
      const device = findDeviceByToken(params?.token)
      if (!device) return { error: 'unauthorized' }
      device.lastSeen = Date.now()
      saveState()
      client.device = device
      send(socket, { event: 'hello', data: { host: hostInfo(), device: { id: device.id, name: device.name } } })
      return { host: hostInfo(), device: { id: device.id, name: device.name } }
    },
    pair(params) {
      const result = pairDevice(params?.code, params?.deviceName, client.ip)
      if (result.error) return { error: result.error }
      client.device = { id: result.device.id, name: result.device.name }
      send(socket, { event: 'paired', data: { host: hostInfo(), device: result.device } })
      return { token: result.token, host: hostInfo(), device: result.device }
    },
    'sessions.list'() {
      refreshSessionsIfStale()
      return { sessions: listSessionSummaries(), now: Date.now() }
    },
    'session.get'(params) {
      const id = String(params?.sessionId || '')
      let session = sessions.get(id)
      if (session) readNewLines(session)
      if (!session) return { error: 'no-session' }
      const all = session.messages
      const from = Number(params?.from) || 0
      const limit = Math.min(Math.max(Number(params?.limit) || 300, 20), 1000)
      let slice
      let truncated = false
      if (from > 0) {
        const start = all.findIndex(m => m.seq >= from)
        slice = all.slice(start < 0 ? all.length : start, start < 0 ? all.length : start + limit)
      } else {
        slice = all.slice(-limit)
        truncated = all.length > slice.length
      }
      return {
        session: sessionSummary(session),
        messages: slice,
        nextSeq: all.length ? all[all.length - 1].seq : 0,
        truncated,
      }
    },
    'session.create': async params => {
      const text = String(params?.text || '').trim()
      if (!text) return { error: 'empty' }
      const files = Array.isArray(params?.files) ? params.files : []
      const cwd = String(params?.cwd || '')
      const paths = files.map(file => saveUpload('new', file)).filter(Boolean)
      const notes = paths.map(filePath => `[附件：${filePath}]`).join('\n')
      const body = notes ? `${text}\n\n${notes}` : text
      const model = String(params?.model || '')
      const permission = String(params?.permission || '')
      const effort = String(params?.effort || '')
      // With Claude Desktop open, the task is started by the desktop itself
      // (its own start_session), so the computer's list shows it at once and
      // its model / effort / permission are the ones the phone picked.
      const viaDesktop = await createViaDesktop(body, cwd, model, effort, permission)
      if (viaDesktop.sessionId) return viaDesktop
      // The desktop could not (no window for this workspace, a refusal): a
      // plain CLI task, recorded in the desktop's list by hand.
      return createSession(body, cwd, model, permission, effort)
    },
    'session.prompt': async params => {
      const id = String(params?.sessionId || '')
      const files = Array.isArray(params?.files) ? params.files : []
      let text = String(params?.text || '').trim()
      const paths = files.map(file => saveUpload(id, file)).filter(Boolean)
      if (paths.length) {
        // Each upload is named for Claude to read with its Read tool; the phone
        // draws the picture itself (see splitAttachments), so the note never
        // reaches the bubble as text.
        const notes = paths.map(filePath => `[附件：${filePath}]`).join('\n')
        text = text ? `${text}\n\n${notes}` : notes
      }
      if (!text) return { error: 'empty' }
      const mode = ['now', 'steer', 'queue', 'interrupt'].includes(params?.mode) ? params.mode : 'now'
      // A turn already running in the bridge's own engine keeps the message:
      // handing it to the desktop session at the same time would put two
      // engines on one transcript.
      const running = ownEngine(id)
      if (running && running.status === 'working') {
        if (mode === 'interrupt') wakeSessionInterrupt(id)
        try {
          await wakeHostRequest('prompt', {
            sessionId: id,
            text,
            cwd: running.cwd,
            model: running.model,
            effort: running.effort,
            permission: sessionPermission(sessions.get(id)),
          })
          return { queued: true, commandId: '', waking: false }
        } catch (err) {
          return { error: `wake-failed: ${err.message}` }
        }
      }
      // A task running in Claude Desktop is handed the words through the
      // plugin's command queue, so they land in the window the person is
      // watching. A bridge engine of our own for the same task is stood down:
      // two engines on one transcript desync the computer's window.
      if (externalLive(id)) {
        retireEngine(id)
        let commandId
        if (mode === 'interrupt') {
          enqueueCommand(id, { type: 'abort' })
          commandId = enqueueCommand(id, { type: 'prompt', text, interrupt: true })
        } else {
          commandId = enqueueCommand(id, { type: mode === 'steer' ? 'steer' : 'prompt', text })
        }
        return { queued: true, commandId }
      }      const live = liveSessions.get(id)
      if (live) {
        const engine = ownEngine(id)
        if (engine && engine.status !== 'working') retireEngine(id)
        let commandId
        if (mode === 'interrupt') {
          enqueueCommand(id, { type: 'abort' })
          commandId = enqueueCommand(id, { type: 'prompt', text, interrupt: true })
        } else {
          commandId = enqueueCommand(id, { type: mode === 'steer' ? 'steer' : 'prompt', text })
        }
        return { queued: true, commandId }
      }
      const engine = ownEngine(id)
      if (engine) {
        if (mode === 'interrupt') wakeSessionInterrupt(id)
        try {
          await wakeHostRequest('prompt', {
            sessionId: id,
            text,
            cwd: engine.cwd,
            model: engine.model,
            effort: engine.effort,
            permission: sessionPermission(sessions.get(id)),
          })
          return { queued: true, commandId: '', waking: false }
        } catch (err) {
          return { error: `wake-failed: ${err.message}` }
        }
      }
      // The task is not loaded on this computer: start its engine in its own
      // workspace and hand it this prompt.
      const session = sessions.get(id)
      if (!session) return { error: 'no-session' }
      const wakeError = await wakeSessionPrompt(session, text)
      if (wakeError) return { error: wakeError }
      waking.add(id)
      return { queued: true, commandId: '', waking: true }
    },
    'session.wake': async params => {
      const id = String(params?.sessionId || '')
      // A task the phone just started has no transcript to read yet: wake it
      // by its working directory instead of failing with no-session.
      const session = sessions.get(id) || (params?.cwd ? emptySession(id, '') : null)
      if (!session) return { error: 'no-session' }
      if (!session.cwd && params?.cwd) session.cwd = String(params.cwd)
      if (liveSessions.has(id) || externalLive(id)) return { live: true, waking: false }
      if (ownEngine(id)) return { live: true, waking: false }
      const started = await startWakeEngine(session)
      if (started.error) return { error: started.error }
      return { live: true, waking: true }
    },
    'session.answer': async params => {
      // The phone picked options on a question the plugin parked for it: the
      // result goes back in the shape Claude Code writes itself, and the
      // plugin hands it to the tool call that is waiting.
      const id = String(params?.sessionId || '')
      const callId = String(params?.callId || '')
      const key = `${id}|${callId}`
      const questions = Array.isArray(params?.questions) ? params.questions : []
      const lines = []
      for (const entry of questions) {
        if (!entry || typeof entry !== 'object') continue
        const question = String(entry.question || '')
        const picked = Array.isArray(entry.selected) ? entry.selected.map(String).filter(Boolean) : []
        const custom = typeof entry.custom === 'string' ? entry.custom.trim() : ''
        const answer = [...picked, ...(custom ? [custom] : [])].join(', ')
        if (question) lines.push(`"${question}"="${answer}"`)
      }
      if (!lines.length) return { error: 'empty' }
      const session = sessions.get(id)
      if (!session) return { error: 'no-session' }      // One answer per question: a second tap (the card may still be on screen
      // while the first answer travels) must not send the words twice.
      if (session.question && session.question.callId === callId && session.question.answeredAt) {
        return { ok: true, duplicate: true }
      }
      if (session.question && session.question.callId === callId) session.question.answeredAt = Date.now()
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      if (questionWaits.has(key)) {
        const result = `Your questions have been answered: ${lines.join(', ')}. You can now continue with these answers in mind.`
        questionAnswers.set(key, { result, cancelled: false, at: Date.now() })
        return { ok: true }
      }
      // No plugin is waiting (the desktop window drew its own dialog, or an
      // older plugin is loaded): the answer goes in as the person's next
      // message — Claude Code settles a pending question with that message.
      const text = `回答提问：${lines.map(line => line.replace(/^"|"$/g, '')).join('；')}`
      if (externalLive(id)) {
        const commandId = enqueueCommand(id, { type: 'prompt', text })
        return { ok: true, commandId }
      }
      if (liveSessions.has(id)) {
        const commandId = enqueueCommand(id, { type: 'prompt', text })
        return { ok: true, commandId }
      }
      if (ownEngine(id)) {
        try {
          await wakeHostRequest('prompt', { sessionId: id, text, cwd: session.cwd, model: sessionModel(session), effort: sessionEffort(session), permission: sessionPermission(session) })
          return { ok: true }
        } catch (err) {
          return { error: `wake-failed: ${err.message}` }
        }
      }
      return { error: 'not-live' }
    },
    'session.cancel'(params) {
      const id = String(params?.sessionId || '')
      const commandId = String(params?.commandId || '')
      return { cancelled: cancelCommand(id, commandId) }
    },
    'session.abort'(params) {
      const id = String(params?.sessionId || '')
      const engine = ownEngine(id)
      if (engine && engine.status === 'working') {
        wakeSessionInterrupt(id)
        return { queued: true, commandId: '' }
      }
      if (!liveSessions.has(id) && engine) {
        wakeSessionInterrupt(id)
        return { queued: true, commandId: '' }
      }
      const live = liveSessions.get(id)
      if (!live) return { error: 'not-live' }
      const commandId = enqueueCommand(id, { type: 'abort' })
      return { queued: true, commandId }
    },
    // ---- the phone's filing of this computer's tasks ----
    'session.archive'(params) {
      const id = String(params?.sessionId || '')
      const wanted = params?.archived !== false
      const set = new Set(state.archived)
      if (wanted) set.add(id)
      else set.delete(id)
      state.archived = [...set]
      state.archivedAt[id] = Date.now()
      saveState()
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      return { archived: wanted }
    },
    'session.pin'(params) {
      const id = String(params?.sessionId || '')
      const wanted = params?.pinned !== false
      const set = new Set(state.pinned)
      if (wanted) set.add(id)
      else set.delete(id)
      state.pinned = [...set]
      saveState()
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      return { pinned: wanted }
    },
    'session.rename'(params) {
      const id = String(params?.sessionId || '')
      const title = String(params?.title || '').trim().slice(0, 120)
      if (!id) return { error: 'no-session' }
      if (title) state.titles[id] = title
      else delete state.titles[id]
      saveState()
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      return { title }
    },
    'session.delete'(params) {
      const id = String(params?.sessionId || '')
      const session = sessions.get(id)
      if (!session) return { error: 'no-session' }
      if (liveSessions.has(id) || ownEngine(id)) return { error: 'session-active' }
      try {
        fs.unlinkSync(session.file)
      } catch (err) {
        return { error: `delete-failed: ${err.message}` }
      }
      sessions.delete(id)
      state.archived = state.archived.filter(value => value !== id)
      delete state.archivedAt[id]
      state.pinned = state.pinned.filter(value => value !== id)
      delete state.titles[id]
      if (state.sessionSettings) delete state.sessionSettings[id]
      saveState()
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      return { deleted: true }
    },
    // ---- what the computer is running, and how ----
    'models.list'() {
      refreshSessionsIfStale()
      return modelCatalog()
    },
    'session.settings'(params) {
      const id = String(params?.sessionId || '')
      if (!id) return { error: 'no-session' }
      const patch = {}
      const now = Date.now()
      if (typeof params?.model === 'string' && params.model) {
        patch.model = params.model
        patch.modelAt = now
      }
      if (typeof params?.effort === 'string' && params.effort) {
        patch.effort = params.effort
        patch.effortAt = now
      }
      if (typeof params?.permission === 'string' && params.permission) {
        patch.permission = params.permission
        patch.permissionAt = now
      }
      setSessionExtra(id, patch)
      const live = liveSessions.get(id)
      if (live && patch.model) touchLive(id, { model: patch.model })
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      // Whether the task is running on the computer right now: the phone says
      // so only then that a mode pick waits for the next wake.
      return { ...sessionExtras(id), live: Boolean(liveOf(id)) }
    },
    // ---- a picture the transcript refers to ----
    'media.read'(params) {
      const id = String(params?.sessionId || '')
      const target = resolveMediaPath(id, params?.path)
      if (!target) return { error: 'media-missing' }
      try {
        const data = fs.readFileSync(target)
        if (data.length > MAX_UPLOAD_BYTES) return { error: 'media-too-large' }
        return {
          mediaType: MEDIA_TYPES[path.extname(target).toLowerCase()] || 'application/octet-stream',
          data: data.toString('base64'),
        }
      } catch (err) {
        return { error: `media-failed: ${err.message}` }
      }
    },
    'device.forget'(params) {
      const id = String(params?.deviceId || '')
      state.devices = state.devices.filter(d => d.id !== id)
      saveState()
      broadcast({ event: 'devices.changed', data: { devices: devicesPublic() } })
      return { ok: true }
    },
  }
}

// ------------------------------------------------------------------- waking

// The bridge runs inside a Claude Desktop session's environment (the plugin
// starts it): its host sockets, session ids and entrypoint stamps belong to
// that window. A CLI this bridge starts gets a clean one instead, so its
// transcript is an ordinary CLI transcript the desktop can list or import.
const HOST_ONLY_ENV = [
  'CLAUDE_CODE_HOST_SESSION_ID',
  'CLAUDE_CODE_MESSAGING_SOCKET',
  'CLAUDE_CODE_MESSAGING_TOKEN',
  'CLAUDE_CODE_SESSION_ID',
  'CLAUDE_CODE_CHILD_SESSION',
  'CLAUDE_CODE_DIAGNOSTICS_FILE',
  'CLAUDE_PID',
  'CLAUDE_CODE_ENTRYPOINT',
  'CLAUDE_CODE_ENTRYPOINT_ON_REQUESTS',
]

function cliEnv() {
  const env = { ...process.env, ...claudeEnv() }
  for (const key of HOST_ONLY_ENV) delete env[key]
  return env
}

/// Starts a task that does not exist yet: the phone's 新对话 names a working
/// directory and a first message, and the CLI writes the transcript under it
/// with an id the phone can open right away.
function createSession(text, cwd, model, permission, effort) {
  const exe = claudeExecutable()
  if (!exe) return { error: 'claude-missing' }
  const id = crypto.randomUUID()
  const dir = cwd && fs.existsSync(cwd) ? cwd : HOME
  const args = ['-p', text, '--session-id', id]
  if (model) args.push('--model', model)
  if (effort) args.push('--effort', effort)
  if (permission) args.push('--permission-mode', permission)
  try {
    const child = spawn(exe, args, {
      cwd: dir,
      windowsHide: true,
      detached: true,
      stdio: 'ignore',
      env: cliEnv(),
    })
    child.on('error', () => {})
    child.unref()
  } catch (err) {
    return { error: `wake-failed: ${err.message}` }
  }
  const now = Date.now()
  setSessionExtra(id, {
    phone: true,
    ...(model ? { model, modelAt: now } : {}),
    ...(effort ? { effort, effortAt: now } : {}),
    ...(permission ? { permission, permissionAt: now } : {}),
  })
  waking.add(id)
  sessionsDirty = true
  broadcast({ event: 'session.status', data: { sessionId: id, status: 'working', waking: true } })
  // The desktop app only lists tasks it has a record for; a task the phone
  // starts in a workspace the desktop already knows is adopted into its list,
  // so both ends show the same task.
  if (dir !== HOME) adoptDesktopRecord(id, dir, text, model, effort, permission)
  return { sessionId: id }
}

/// Writes the record Claude Desktop keeps for each task, for a task the phone
/// started (the CLI's own transcript is not enough for the desktop's list).
function adoptDesktopRecord(id, cwd, text, model, effort, permission) {
  try {
    desktopRecords()
    // Only a workspace the desktop already works in: adopting into a folder it
    // never opened would put a task in a workspace that does not exist there.
    let known = false
    for (const record of desktopRecordsCache.records.values()) {
      if (record.cwd && record.cwd.toLowerCase() === cwd.toLowerCase()) {
        known = true
        break
      }
    }
    if (!known) return
    const paths = []
    const walk = dir => {
      let entries
      try { entries = fs.readdirSync(dir, { withFileTypes: true }) } catch { return }
      for (const entry of entries) {
        const full = path.join(dir, entry.name)
        if (entry.isDirectory()) walk(full)
        else if (entry.isFile() && entry.name.startsWith('local_') && entry.name.endsWith('.json')) paths.push(full)
      }
    }
    walk(DESKTOP_SESSIONS_DIR)
    if (!paths.length) return
    // Same store as the workspace's newest record (the desktop's own layout).
    let templatePath = null
    let templateAt = 0
    for (const file of paths) {
      try {
        const raw = JSON.parse(fs.readFileSync(file, 'utf8'))
        if (raw?.cwd && raw.cwd.toLowerCase() === cwd.toLowerCase() && (Number(raw.lastActivityAt) || 0) > templateAt) {
          templateAt = Number(raw.lastActivityAt) || 0
          templatePath = file
        }
      } catch {}
    }
    if (!templatePath) return
    const template = JSON.parse(fs.readFileSync(templatePath, 'utf8'))
    const now = Date.now()
    const record = {
      ...template,
      sessionId: `local_${crypto.randomUUID()}`,
      cliSessionId: id,
      cwd,
      originCwd: cwd,
      createdAt: now,
      lastFocusedAt: 0,
      lastActivityAt: now,
      lastTurnEdgeAt: 0,
      title: String(text || '').replace(/\s+/g, ' ').trim().slice(0, 60) || '新任务',
      titleSource: 'auto',
      isArchived: false,
      completedTurns: 0,
      postTurnSummary: undefined,
      postTurnSummaryFor: undefined,
      turnWrapUp: undefined,
      lastAssistantUuid: undefined,
      latestUserFrameAt: now,
      ...(model ? { model } : {}),
      ...(effort ? { effort } : {}),
      ...(permission ? { permissionMode: permission } : {}),
    }
    const target = path.join(path.dirname(templatePath), `${record.sessionId}.json`)
    fs.writeFileSync(target, JSON.stringify(record))
    desktopRecordsCache = { at: 0, records: new Map() }
    desktopFileCache.clear()
  } catch {}
}

// Tasks the phone wakes run in a separate host process (wake-host.js): the
// bridge is restarted by every plugin reload, and an engine it owned would die
// mid-turn with it. The host keeps them alive; the bridge asks it over a
// loopback line protocol and mirrors its engines into live state.
const WAKE_HOST_PORT = Number(process.env.CLAUDE_REMOTE_WAKE_PORT) || 43120
let wakeHostChild = null
let wakeHostConnecting = null

function wakeHostRequest(method, params, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    const socket = net.connect(WAKE_HOST_PORT, '127.0.0.1')
    let settled = false
    const done = (value, error) => {
      if (settled) return
      settled = true
      try { socket.destroy() } catch {}
      if (error) reject(error)
      else resolve(value)
    }
    const timer = setTimeout(() => done(null, new Error('wake-host-timeout')), timeoutMs)
    let buffer = ''
    socket.setEncoding('utf8')
    socket.on('connect', () => {
      socket.write(`${JSON.stringify({ id: 1, method, params })}\n`)
    })
    socket.on('data', chunk => {
      buffer += chunk
      const index = buffer.indexOf('\n')
      if (index < 0) return
      clearTimeout(timer)
      let reply
      try { reply = JSON.parse(buffer.slice(0, index)) } catch { return done(null, new Error('wake-host-bad-reply')) }
      if (reply.ok === false) return done(null, new Error(reply.error || 'wake-host-error'))
      done(reply.result || {})
    })
    socket.on('error', () => { clearTimeout(timer); done(null, new Error('wake-host-unreachable')) })
  })
}

function ensureWakeHost() {
  if (wakeHostConnecting) return wakeHostConnecting
  wakeHostConnecting = (async () => {
    try {
      await wakeHostRequest('list', {}, 2500)
      return true
    } catch {}
    // The host that once answered is gone: a new one may be started now (the
    // "already spawned once" memo is only for the start-up race, not for ever).
    wakeHostOnce = null
    // One host at a time, whatever started it: a bridge restarted while the
    // host is still coming up must not spawn a second one (the newcomer would
    // find the port taken and stand aside, losing the race either way).
    let spawned = false
    try {
      spawned = await ensureWakeHostOnce()
    } catch {}
    for (let i = 0; i < 40; i++) {
      await new Promise(resolve => setTimeout(resolve, 250))
      try {
        await wakeHostRequest('list', {}, 2000)
        return true
      } catch {}
    }
    return false
  })()
  wakeHostConnecting.finally(() => { wakeHostConnecting = null })
  return wakeHostConnecting
}

let wakeHostOnce = null
function ensureWakeHostOnce() {
  if (wakeHostOnce) return wakeHostOnce
  wakeHostOnce = new Promise(resolve => {
    try {
      const child = spawn(process.execPath, [path.join(__dirname, 'wake-host.js'), '--detach'], {
        detached: true,
        stdio: 'ignore',
        windowsHide: true,
        env: { ...process.env, CLAUDE_REMOTE_STATE_DIR: STATE_DIR },
      })
      child.on('error', () => resolve(false))
      child.unref()
      wakeHostChild = child
      resolve(true)
    } catch {
      resolve(false)
    }
  })
  return wakeHostOnce
}

function wakeHostEngine(sessionId) {
  const engine = wakeHostEngines.get(sessionId)
  return engine && engine.live ? engine : null
}

async function startWakeEngine(session) {
  const hostUp = await ensureWakeHost()
  if (!hostUp) return { error: 'wake-host-unavailable' }
  const current = wakeHostEngine(session.id)
  if (current) return { engine: current }
  try {
    const result = await wakeHostRequest('wake', {
      sessionId: session.id,
      cwd: session.cwd || HOME,
      model: sessionModel(session),
      effort: sessionEffort(session),
      permission: sessionPermission(session),
    })
    if (result.engine) wakeHostEngines.set(session.id, result.engine)
    setSessionExtra(session.id, { phone: true })
    sessionsDirty = true
    broadcast({ event: 'session.status', data: { sessionId: session.id, status: 'idle', live: true, waking: waking.has(session.id), currentTool: '' } })
    return { engine: result.engine || { id: session.id, live: true, status: 'idle' } }
  } catch (err) {
    return { error: `wake-failed: ${err.message}` }
  }
}

async function wakeSessionPrompt(session, text) {
  const hostUp = await ensureWakeHost()
  if (!hostUp) return 'wake-host-unavailable'
  try {
    const result = await wakeHostRequest('prompt', {
      sessionId: session.id,
      text,
      cwd: session.cwd || HOME,
      model: sessionModel(session),
      effort: sessionEffort(session),
      permission: sessionPermission(session),
    })
    if (result.engine) wakeHostEngines.set(session.id, result.engine)
    setSessionExtra(session.id, { phone: true })
    sessionsDirty = true
    return ''
  } catch (err) {
    return `wake-failed: ${err.message}`
  }
}

function wakeSessionInterrupt(sessionId) {
  void wakeHostRequest('abort', { sessionId }).catch(() => {})
}

// Engines the host reports, mirrored into live state (see liveOf).
const wakeHostEngines = new Map() // sessionId -> { live, status, currentTool, cwd, model, effort, lastSeen }

function announceLiveStatus(sessionId) {
  const live = liveOf(sessionId)
  broadcast({
    event: 'session.status',
    data: {
      sessionId,
      status: live ? live.status : 'offline',
      live: Boolean(live),
      currentTool: live?.currentTool ?? '',
      waking: waking.has(sessionId),
    },
  })
  sessionsDirty = true
}

async function refreshWakeHostEngines() {
  try {
    const result = await wakeHostRequest('list', {}, 3000)
    const seen = new Set()
    for (const engine of result.engines || []) {
      if (!engine || !engine.sessionId) continue
      seen.add(engine.sessionId)
      const previous = wakeHostEngines.get(engine.sessionId)
      wakeHostEngines.set(engine.sessionId, engine)
      if (
        !previous ||
        previous.live !== engine.live ||
        previous.status !== engine.status ||
        (previous.currentTool || '') !== (engine.currentTool || '')
      ) {
        // Phone drawer's busy dot follows these changes without waiting for its
        // next list poll.
        announceLiveStatus(engine.sessionId)
      }
      if (!engine.live) continue
      const record = sessions.get(engine.sessionId)
      if (record) {
        const before = record.messages.length
        const changed = readNewLines(record)
        if (changed && record.messages.length > before) {
          broadcast({ event: 'session.message', data: { sessionId: engine.sessionId, messages: record.messages.slice(before) } })
        }
        if (record.updatedSeqs?.size) {
          const updated = [...record.updatedSeqs].map(seq => record.messages.find(m => m.seq === seq)).filter(Boolean)
          record.updatedSeqs.clear()
          if (updated.length) broadcast({ event: 'session.message', data: { sessionId: engine.sessionId, messages: updated } })
        }
      }
    }
    for (const id of [...wakeHostEngines.keys()]) {
      if (!seen.has(id)) {
        wakeHostEngines.delete(id)
        announceLiveStatus(id)
      }
    }
  } catch {}
}


/// Environment for the CLI that wakes a task. Claude Desktop starts its own
/// sessions with a provider base URL and key that a bare `claude` run does not
/// have (a 3p/proxy deployment); `~/.claude-remote/config.json`'s `claudeEnv`
/// supplies them, so a woken task reaches the same model the app does.
function claudeEnv() {
  try {
    const raw = fs.readFileSync(path.join(STATE_DIR, 'config.json'), 'utf8')
    const parsed = JSON.parse(raw)
    if (parsed.claudeEnv && typeof parsed.claudeEnv === 'object') {
      const out = {}
      for (const [key, value] of Object.entries(parsed.claudeEnv)) {
        if (typeof key === 'string' && typeof value === 'string') out[key] = value
      }
      return out
    }
  } catch {}
  return {}
}

let claudePath = ''
/// The Claude Code command line this computer runs tasks with. Claude Desktop
/// ships its own copy (`%LOCALAPPDATA%\Claude-3p\claude-code\<version>\<hash>\
/// claude.exe`), which is the one that shares this machine's transcripts and
/// sign-in; `~/.claude-remote/config.json` may name another.
function claudeExecutable() {
  if (claudePath) return claudePath
  const candidates = []
  try {
    const raw = fs.readFileSync(path.join(STATE_DIR, 'config.json'), 'utf8')
    const parsed = JSON.parse(raw)
    if (typeof parsed.claudePath === 'string' && parsed.claudePath) candidates.push(parsed.claudePath)
  } catch {}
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

function compareVersions(a, b) {
  const left = a.split(/[.-]/).map(part => Number(part) || 0)
  const right = b.split(/[.-]/).map(part => Number(part) || 0)
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const delta = (left[i] || 0) - (right[i] || 0)
    if (delta) return delta
  }
  return 0
}

function hostInfo() {
  return {
    id: state.hostId,
    name: state.hostName,
    platform: `${os.platform()} ${os.release()}`,
    version: VERSION,
    addresses: lanAddresses(),
    port: TCP_PORT,
  }
}

let lastRefresh = 0
function refreshSessionsIfStale() {
  const now = Date.now()
  if (sessionsDirty || now - lastRefresh > 4000) {
    refreshSessions()
    lastRefresh = now
    sessionsDirty = false
  }
}

const tcpServer = net.createServer(socket => {
  const ip = socket.remoteAddress || ''
  if (!isPrivateIp(ip)) {
    socket.destroy()
    return
  }
  socket.setEncoding('utf8')
  socket.setNoDelay(true)
  const client = { socket, ip, device: null, buffer: '' }
  clients.add(socket)
  socket.on('data', async chunk => {
    client.buffer += chunk
    if (client.buffer.length > MAX_LINE_BYTES) {
      socket.destroy()
      return
    }
    let index
    while ((index = client.buffer.indexOf('\n')) >= 0) {
      const line = client.buffer.slice(0, index)
      client.buffer = client.buffer.slice(index + 1)
      if (!line.trim()) continue
      let request
      try {
        request = JSON.parse(line)
      } catch {
        continue
      }
      if (!request || typeof request !== 'object') continue
      const method = methods(socket, client)[request.method]
      if (!method) {
        send(socket, { id: request.id, ok: false, error: 'unknown-method' })
        continue
      }
      // Every method but pair/hello answers devices only.
      if (request.method !== 'pair' && request.method !== 'hello' && !client.device) {
        send(socket, { id: request.id, ok: false, error: 'unauthorized' })
        continue
      }
      let result
      try {
        // A method may answer later (the gateway catalogue is read over the
        // network); everything else answers at once.
        result = await method(request.params || {})
      } catch (err) {
        result = { error: `internal: ${err.message}` }
      }
      if (result && result.error) send(socket, { id: request.id, ok: false, error: result.error })
      else send(socket, { id: request.id, ok: true, result: result || {} })
    }
  })
  socket.on('error', () => {})
  socket.on('close', () => clients.delete(socket))
})

tcpServer.listen(TCP_PORT, '0.0.0.0', () => {
  console.log(`claude-remote: tcp ${TCP_PORT}, control ${CONTROL_PORT}, code ${pairCode}`)
})
// A second bridge (one per Claude Desktop window: every session loads the
// plugin) must not take the first one's ports down with it: it stands aside.
tcpServer.on('error', err => {
  if (err.code !== 'EADDRINUSE') throw err
  console.error(`claude-remote: tcp ${TCP_PORT} is in use; this bridge stands aside`)
  setTimeout(() => process.exit(0), 3000)
})

const udp = require('dgram').createSocket('udp4')
udp.on('message', (message, remote) => {
  if (!isPrivateIp(remote.address)) return
  let request
  try {
    request = JSON.parse(message.toString('utf8'))
  } catch {
    return
  }
  if (!request || request.service !== 'claude-remote' || request.method !== 'discover') return
  if (state.discovery === false) return
  const reply = Buffer.from(
    JSON.stringify({
      service: 'claude-remote',
      version: VERSION,
      host: hostInfo(),
      pair: true,
    }),
  )
  udp.send(reply, remote.port, remote.address)
})
udp.bind(UDP_PORT, () => {
  try {
    udp.setBroadcast(true)
  } catch {}
})

function readBody(req) {
  return new Promise((resolve, reject) => {
    let body = ''
    req.on('data', chunk => {
      body += chunk
      if (body.length > 1024 * 1024) {
        reject(new Error('body too large'))
        req.destroy()
      }
    })
    req.on('end', () => resolve(body))
    req.on('error', reject)
  })
}

function json(res, status, value) {
  const body = JSON.stringify(value)
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(body),
  })
  res.end(body)
}

let qrModule
async function qrAscii(text) {
  try {
    if (qrModule === undefined) {
      qrModule = require('qrcode')
    }
    return await qrModule.toString(text, { type: 'utf8', small: true, errorCorrectionLevel: 'M' })
  } catch {
    return null
  }
}

const control = http.createServer(async (req, res) => {
  const ip = req.socket.remoteAddress || ''
  if (!isPrivateIp(ip)) {
    res.writeHead(403)
    res.end()
    return
  }
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`)
  try {
    if (req.method === 'GET' && url.pathname === '/health') {
      const uri = pairUri(pairCode)
      return json(res, 200, {
        service: 'claude-remote',
        version: VERSION,
        host: hostInfo(),
        pairCode,
        pairUri: uri,
        qrAscii: await qrAscii(uri),
        devices: devicesPublic(),
        live: [...liveSessions.keys()],
        discovery: state.discovery !== false,
      })
    }
    if (req.method === 'GET' && url.pathname === '/devices') {
      return json(res, 200, { devices: devicesPublic() })
    }
    if (req.method === 'GET' && url.pathname === '/live/last-result') {
      const id = url.searchParams.get('sessionId') || ''
      return json(res, 200, { result: commandResults.get(id) || null })
    }
    if (req.method === 'GET' && url.pathname === '/sessions') {
      refreshSessionsIfStale()
      return json(res, 200, { sessions: listSessionSummaries() })
    }
    if (req.method === 'POST' && url.pathname === '/live/register') {
      const body = JSON.parse((await readBody(req)) || '{}')
      const id = String(body.sessionId || '')
      if (!id) return json(res, 400, { error: 'missing sessionId' })
      if (body.transcriptPath && !sessions.has(id)) {
        const record = emptySession(id, body.transcriptPath)
        if (body.cwd) {
          record.cwd = body.cwd
          record.project = path.basename(body.cwd)
        }
        if (body.title) record.title = body.title
        sessions.set(id, record)
        readNewLines(record)
      }
      touchLive(id, {
        cwd: body.cwd || '',
        model: body.model || '',
        title: body.title || '',
        status: 'idle',
        currentTool: '',
        capabilities: Array.isArray(body.capabilities) ? body.capabilities.filter(item => typeof item === 'string') : [],
      })
      // The desktop app took this task over: a wake engine of ours would only
      // write the same transcript behind its back.
      retireEngine(id)
      return json(res, 200, { ok: true, pairCode, pairUri: pairUri(pairCode) })
    }
    if (req.method === 'POST' && url.pathname === '/live/event') {
      const body = JSON.parse((await readBody(req)) || '{}')
      const id = String(body.sessionId || '')
      if (!id) return json(res, 400, { error: 'missing sessionId' })
      const patch = { cwd: body.cwd }
      if (body.status) patch.status = body.status
      if (body.type === 'tool.start') {
        patch.status = 'working'
        patch.currentTool = body.tool || ''
      } else if (body.type === 'tool.end') {
        patch.currentTool = ''
      } else if (body.type === 'turn.start') {
        patch.status = 'working'
        patch.currentTool = ''
        patch.turnId = body.turnId || ''
      } else if (body.type === 'turn.complete') {
        patch.status = 'idle'
        patch.currentTool = ''
        patch.turnId = ''
      } else if (body.type === 'session.end') {
        liveSessions.delete(id)
        broadcast({ event: 'session.status', data: { sessionId: id, status: 'offline', live: false } })
        return json(res, 200, { ok: true })
      }
      if (body.title) patch.title = body.title
      if (body.model) patch.model = body.model
      if (typeof body.permission === 'string' && body.permission) patch.permission = body.permission
      touchLive(id, patch)
      if (body.type === 'prompt') {
        return json(res, 200, { ok: true })
      }
      return json(res, 200, { ok: true })
    }
    if (req.method === 'GET' && url.pathname === '/live/commands') {
      const id = url.searchParams.get('sessionId') || ''
      if (!id) return json(res, 400, { error: 'missing sessionId' })
      touchLive(id, { status: liveSessions.get(id)?.status || 'idle' })
      return json(res, 200, { commands: takeCommands(id) })
    }
    if (req.method === 'POST' && url.pathname === '/live/ask') {
      // The plugin parks an AskUserQuestion for the phone: it is waiting on
      // the card the phone draws (and answers) from the transcript.
      const body = JSON.parse((await readBody(req)) || '{}')
      const id = String(body.sessionId || '')
      const callId = String(body.callId || '')
      if (!id) return json(res, 400, { error: 'missing sessionId' })
      questionWaits.add(`${id}|${callId}`)
      questionAnswers.delete(`${id}|${callId}`)
      touchLive(id, { question: true })
      sessionsDirty = true
      broadcast({ event: 'session.status', data: { sessionId: id, question: true } })
      return json(res, 200, { asked: true })
    }
    if (req.method === 'GET' && url.pathname === '/live/answer') {
      const id = url.searchParams.get('sessionId') || ''
      const callId = url.searchParams.get('callId') || ''
      const key = `${id}|${callId}`
      if (!questionWaits.has(key)) return json(res, 200, { result: '', cancelled: true })
      const answer = questionAnswers.get(key)
      if (!answer) return json(res, 200, { result: '', cancelled: false })
      questionAnswers.delete(key)
      questionWaits.delete(key)
      sessionsDirty = true
      broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
      return json(res, 200, { result: answer.result || '', cancelled: answer.cancelled === true })
    }
    if (req.method === 'POST' && url.pathname === '/live/answer') {
      const body = JSON.parse((await readBody(req)) || '{}')
      const id = String(body.sessionId || '')
      const callId = String(body.callId || '')
      const key = `${id}|${callId}`
      if (body.cancel === true) {
        questionWaits.delete(key)
        sessionsDirty = true
        broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
        return json(res, 200, { ok: true })
      }
      questionAnswers.set(key, {
        result: typeof body.result === 'string' ? body.result : '',
        cancelled: false,
        at: Date.now(),
      })
      return json(res, 200, { ok: true })
    }
    if (req.method === 'POST' && url.pathname === '/live/result') {      const body = JSON.parse((await readBody(req)) || '{}')
      if (body.sessionId) {
        const result = {
          commandId: body.commandId,
          ok: body.ok !== false,
          error: typeof body.error === 'string' ? body.error : '',
          at: Date.now(),
          created: body.created && typeof body.created === 'object' ? body.created : null,
        }
        commandResults.set(body.sessionId, result)
        // A create command's answer, whatever it is: the wait on session.create
        // ends here (a failure carries the reason).
        if (body.commandId && createWaiting.has(String(body.commandId))) {
          createWaiting.delete(String(body.commandId))
          createResults.set(String(body.commandId), { ok: result.ok, error: result.error, created: body.created })
        }
        if (body.commandId) commandAnswered(body.sessionId, body.commandId)
        touchLive(body.sessionId, {})
        // The phone shows a queued prompt until its echo; a command that
        // failed must come back to the composer instead of waiting forever.
        broadcast({ event: 'command.result', data: { sessionId: body.sessionId, ...result } })
      }
      return json(res, 200, { ok: true })
    }
    if (req.method === 'POST' && url.pathname === '/rotate-code') {
      pairCode = randomCode()
      return json(res, 200, { pairCode, pairUri: pairUri(pairCode) })
    }
    if (req.method === 'POST' && url.pathname === '/discovery') {
      const body = JSON.parse((await readBody(req)) || '{}')
      state.discovery = body.enabled !== false
      saveState()
      return json(res, 200, { discovery: state.discovery })
    }
    json(res, 404, { error: 'not-found' })
  } catch (err) {
    json(res, 500, { error: err.message })
  }
})

control.listen(CONTROL_PORT, '127.0.0.1')
control.on('error', err => {
  if (err.code !== 'EADDRINUSE') throw err
  console.error(`claude-remote: control ${CONTROL_PORT} is in use; this bridge stands aside`)
  setTimeout(() => process.exit(0), 3000)
})

// ---------------------------------------------------------------- background

setInterval(() => {
  pruneLive()
  // A question the person answers on the phone lands in its own answer queue;
  // one the phone never answers must not keep the plugin waiting forever.
  for (const key of [...questionWaits]) {
    const answer = questionAnswers.get(key)
    if (answer) {
      if (Date.now() - answer.at > 10 * 60 * 1000) {
        questionAnswers.delete(key)
        questionWaits.delete(key)
      }
      continue
    }
  }
  for (const [sessionId, list] of [...commands]) {
    const stale = list.filter(command => Date.now() - command.at > 60000)
    if (!stale.length) continue
    for (const command of stale) commandAnswered(sessionId, command.id)
    for (const command of stale) {
      broadcast({
        event: 'command.result',
        data: { sessionId, commandId: command.id, ok: false, error: 'timeout', at: Date.now() },
      })
    }
  }
  // The wake host's engines (and what they are doing) mirrored into live
  // state, with their transcripts tailed the same way. The host is (re)started
  // here too: it is a separate process, so a bridge restart need not lose it,
  // and a host that went away comes back with the next tick.
  void ensureWakeHost()
  void refreshWakeHostEngines()
  sweepRetiredEngines()
  // Tail the transcripts of live sessions so the phone sees new turns stream in.
  for (const [id, live] of liveSessions) {
    const session = sessions.get(id)
    if (!session) continue
    const before = session.messages.length
    const changed = readNewLines(session)
    if (changed && session.messages.length > before) {
      broadcast({
        event: 'session.message',
        data: { sessionId: id, messages: session.messages.slice(before) },
      })
    }
    if (session.updatedSeqs?.size) {
      // Tool results attach to the call's own message: send it again, the
      // phone merges by seq.
      const updated = [...session.updatedSeqs]
        .map(seq => session.messages.find(m => m.seq === seq))
        .filter(Boolean)
      session.updatedSeqs.clear()
      if (updated.length) broadcast({ event: 'session.message', data: { sessionId: id, messages: updated } })
    }
    if (session.messages.length) {
      const last = session.messages[session.messages.length - 1]
      if (last.role === 'assistant' && live.status === 'working' && Date.now() - last.at > 2500) {
        // The model answered in full but the turn event has not landed yet.
      }
    }
  }
  if (sessionsDirty) {
    broadcast({ event: 'sessions.changed', data: { at: Date.now() } })
    sessionsDirty = false
  }
}, 1000)

setInterval(() => {
  // Persist device lastSeen occasionally.
  saveState()
}, 60000)

refreshSessions()
lastRefresh = Date.now()
sessionsDirty = false
restoreCommands()

process.on('uncaughtException', err => {
  console.error('claude-remote bridge error:', err.stack || err.message)
})
