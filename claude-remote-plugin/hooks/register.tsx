import { atom, read, update } from 'claude-code'
import type { Register } from 'claude-code'

import type { RemoteInfo } from '../types'

// The plugin half of Claude Remote: it keeps one LAN bridge process alive on
// this computer, tells it which sessions are live, executes prompts and stops
// the phone sends, and shows the pairing details in a pane. The bridge owns the
// phone-facing protocol, pairing tokens and transcript reading (server/bridge.js).

const CONTROL = 'http://127.0.0.1:43118'
const PANE = 'claude-remote'
const info = atom({ plugin: 'lan-remote', key: 'info' } as const, {
  phase: 'starting',
  address: '',
  port: 43117,
  code: '',
  uri: '',
  qr: '',
  devices: [],
  live: 0,
  discovery: true,
} as RemoteInfo, { shape: 'info-1' })

type Engine = any

type Active = {
  sessionId: string
  cwd: string
  model: string
  registered: boolean
  stopped: boolean
  turnId: string
  timers: { cancel?: () => void }[]
  lastHealth: string
  post: (path: string, body?: unknown) => Promise<any>
  registerLive: () => Promise<void>
}

let active: Active | undefined

/// Command ids this session has already run, kept in the plugin store so a
/// plugin reload does not run a redelivered command twice (see the loop).
const delivered = new Set<string>()

async function request($: Engine, path: string, body?: unknown): Promise<any> {
  const res = await $.http.fetch(`${CONTROL}${path}`, body === undefined
    ? undefined
    : {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body),
      })
  const text = res.text || ''
  if (!res.ok) throw new Error(text || `HTTP ${res.status}`)
  return text ? JSON.parse(text) : {}
}

async function health($: Engine): Promise<any | null> {
  try {
    const value = await request($, '/health')
    return value?.service === 'claude-remote' ? value : null
  } catch {
    return null
  }
}

async function bridgeConfig($: Engine): Promise<{ nodePath: string; bridgePath: string }> {
  let nodePath = 'node'
  let bridgePath = `${$.plugin.root}/server/bridge.js`
  const home = await $.env.get('USERPROFILE')
  if (home) {
    try {
      const raw = await $.fs.read(`${home}\\.claude-remote\\config.json`)
      const parsed = JSON.parse(raw)
      if (typeof parsed.nodePath === 'string' && parsed.nodePath) nodePath = parsed.nodePath
      if (typeof parsed.bridgePath === 'string' && parsed.bridgePath) bridgePath = parsed.bridgePath
    } catch {
      // First run: the defaults start the bridge that ships with this plugin.
    }
  }
  return { nodePath, bridgePath }
}

async function ensureBridge($: Engine): Promise<any | null> {
  const current = await health($)
  if (current) return current
  const { nodePath, bridgePath } = await bridgeConfig($)
  try {
    await $.process.run([nodePath, bridgePath, '--detach'], { timeoutMs: 20000 })
  } catch {
    // A bridge that raced us into the port is fine: health() below decides.
  }
  for (let i = 0; i < 20; i++) {
    await $.clock.sleep(400)
    const started = await health($)
    if (started) return started
  }
  return null
}

function applyHealth(value: any): RemoteInfo {
  return {
    phase: 'ready',
    address: value?.host?.addresses?.[0]?.address || '127.0.0.1',
    port: value?.host?.port || 43117,
    code: value?.pairCode || '',
    uri: value?.pairUri || '',
    qr: value?.qrAscii || '',
    devices: Array.isArray(value?.devices) ? value.devices : [],
    live: Array.isArray(value?.live) ? value.live.length : 0,
    discovery: value?.discovery !== false,
  }
}

const failedInfo = (message: string): RemoteInfo => ({
  phase: 'error',
  error: message,
  address: '',
  port: 43117,
  code: '',
  uri: '',
  qr: '',
  devices: [],
  live: 0,
  discovery: true,
})

async function pushInfo($: Engine, value: any) {
  if (!active) return
  const nextInfo = applyHealth(value)
  const serialised = JSON.stringify(nextInfo)
  if (serialised === active.lastHealth) return
  active.lastHealth = serialised
  await update($, info, () => nextInfo)
  $.ui.invalidate('ui.render')
}

/// Submits a phone prompt as the person's own words. A submit made while a
/// turn runs is queued by the engine and may stay unresolved until that turn
/// ends; the command loop must not wait on it past a timeout (the words are in
/// the engine's queue by then, which is what the phone asked for).
async function submitPrompt($: Engine, text: string): Promise<void> {
  const submitted = Promise.resolve($.prompt.submit({ text, asUser: true }))
  submitted.catch(() => {})
  const timeout = new Promise<void>(resolve => setTimeout(resolve, 6000))
  await Promise.race([submitted, timeout])
}

/// 插话: the words join the running turn instead of waiting behind it.
/// Claude Code's own queue does exactly that — a human prompt submitted while
/// a turn runs is injected at the turn's next step (`queued_command`). The
/// plugin's `session.send` is for other sessions/agents (a bare session id
/// there is looked up as a teammate address and misses), so steering goes
/// through the submit path.
async function steerPrompt($: Engine, text: string): Promise<void> {
  await submitPrompt($, text)
}

/// A question for the person, asked on the phone. The card is drawn from the
/// transcript (`session.question` in the bridge); this posts it as pending and
/// waits for the answer the phone sends back. Null: no phone answered in time
/// (or none is watching), so the desktop window's own dialog stays the way in.
async function askPhone($: Engine, state: Active, e: any): Promise<string | null> {
  const input = e.input && typeof e.input === 'object' ? e.input : {}
  const questions = Array.isArray(input.questions) ? input.questions : []
  if (!questions.length) return null
  const result = await state.post('/live/ask', {
    sessionId: state.sessionId,
    callId: e.tool_use_id || '',
    questions,
  })
  if (!result || !result.asked) return null
  // While the person picks on the phone, the desktop window shows a status
  // line instead of an empty-looking turn.
  try {
    $.ui.status('Claude Remote · 这个问题在手机上回答')
  } catch {}
  const deadline = Date.now() + 5 * 60 * 1000
  while (Date.now() < deadline) {
    await $.clock.sleep(700)
    const answer = await state.post(`/live/answer?sessionId=${encodeURIComponent(state.sessionId)}&callId=${encodeURIComponent(e.tool_use_id || '')}`)
    if (!answer) continue
    if (typeof answer.result === 'string' && answer.result) {
      try {
        $.ui.status(undefined)
      } catch {}
      return answer.result
    }
    if (answer.cancelled) break
  }
  try {
    $.ui.status(undefined)
  } catch {}
  await state.post('/live/answer', { sessionId: state.sessionId, callId: e.tool_use_id || '', cancel: true })
  return null
}

/// 手机新建任务: asks the desktop app to start a session of its own in
/// [command.cwd] with the phone's words, through the same MCP tools its own
/// windows use (`ccd_session/start_session`, then the model, effort and
/// permission the phone picked). The desktop's list shows it immediately; the
/// bridge learns the CLI id from the desktop's own records.
async function createTask($: Engine, command: any): Promise<{ localId: string }> {
  const text = String(command.text || '').trim()
  if (!text) throw new Error('没有可发送的内容')
  const title = String(command.title || text).replace(/\s+/g, ' ').slice(0, 60)
  const cwd = typeof command.cwd === 'string' && command.cwd ? command.cwd : ''
  const call = async (server: string, tool: string, args: Record<string, unknown>) => {
    // Positional, as the engine's own client wrapper takes it.
    const result = await $.mcp.call(server, tool, args)
    if (result?.isError) {
      const text = Array.isArray(result.content)
        ? result.content.map((block: any) => (block && block.type === 'text' ? block.text : '')).join('\n')
        : ''
      throw new Error(text || `${tool} failed`)
    }
    return Array.isArray(result?.content)
      ? result.content.map((block: any) => (block && block.type === 'text' ? block.text : '')).join('\n')
      : ''
  }
  const started = await call('ccd_session', 'start_session', {
    initiation: 'user_asked',
    title,
    prompt: text,
    context: 'fresh',
    use_worktree: false,
    ...(cwd ? { cwd } : {}),
    ...(command.model ? { model: command.model } : {}),
  })
  // The result names the new session's id ("session_id: <id>" / task_id).
  const match = /(?:session_id|task_id)[:"\s]+([A-Za-z0-9_-]{6,})/.exec(started)
  if (!match) throw new Error(`start_session 没有返回会话 id：${started.slice(0, 120)}`)
  const id = match[1]
  // The picks that start_session does not take; each is optional, and a
  // refusal (a model the app will not switch, a mode that needs the person's
  // approval there) leaves the session on its own defaults.
  const apply = async (tool: string, args: Record<string, unknown>) => {
    try {
      await call('ccd_session_mgmt', tool, { session_id: id, ...args })
    } catch {}
  }
  if (command.effort) await apply('set_session_effort', { effort: command.effort })
  if (command.permission) await apply('set_session_permission_mode', { mode: command.permission })
  // start_session only takes a model no stronger than its own; a stronger pick
  // goes through the app's own switch (it may ask the person there).
  if (command.model) await apply('set_session_model', { model: command.model })
  return { localId: id }
}

async function markError($: Engine, message: string) {
  if (!active) return
  const failed = failedInfo(message)
  const serialised = JSON.stringify(failed)
  if (serialised === active.lastHealth) return
  active.lastHealth = serialised
  await update($, info, () => failed)
  $.ui.invalidate('ui.render')
}

export const register: Register = (on, options) => {
  void options

  on('session.start', async ($, e, next) => {
    const started = await next(e)
    if (e.agent_id) return started
    // A task the phone woke runs in the bridge's wake host engine, which the
    // bridge already drives directly (prompt, abort over its own protocol).
    // Registering it as a live session would make the bridge take it for a
    // desktop window taking over and stop the very engine it just started.
    if (await $.env.get('CLAUDE_REMOTE_WAKE_ENGINE')) return started

    const sessionId = e.session_id || (await $.session.id())
    const cwd = e.cwd || (await $.session.cwd())
    let model = e.model || ''
    if (!model) {
      try {
        model = await $.session.model()
      } catch {}
    }
    const transcriptPath = e.transcript_path || ''

    const state: Active = {
      sessionId,
      cwd,
      model,
      registered: false,
      stopped: false,
      turnId: '',
      timers: [],
      lastHealth: '',
      post: async (path, body) => {
        try {
          return await request($, path, body)
        } catch {
          return null
        }
      },
      registerLive: async () => {
        const result = await state.post('/live/register', {
          sessionId,
          cwd,
          model,
          transcriptPath,
          title: e.session_title || '',
          // What this plugin build can do for the phone: the bridge asks a
          // session that can start tasks through the desktop.
          capabilities: ['create', 'ask'],
        })
        if (result) state.registered = true
      },
    }
    active = state

    const deliveredKey = `delivered:${sessionId}`
    try {
      const saved = await $.store.get(deliveredKey)
      if (Array.isArray(saved)) for (const id of saved) if (typeof id === 'string') delivered.add(id)
    } catch {}

    try {
      await $.command.register({
        name: 'claude-remote',
        description: '查看 Claude Remote 的配对二维码与已连接设备',
      })
    } catch {}

    void (async () => {
      const started = await ensureBridge($)
      if (!started) {
        await markError($, '局域网桥接服务启动失败：请确认已安装 Node.js')
        return
      }
      await pushInfo($, started)
      await state.registerLive()
      try {
        const view = applyHealth(started)
        $.ui.status(`Claude Remote · ${view.address}:${view.port}`)
      } catch {}

      // Show the pairing pane once on first install so the code is easy to find.
      try {
        if (!(await $.store.get('paneShown'))) {
          await $.ui.open({ id: PANE, title: 'Claude Remote' })
          await $.store.set('paneShown', true)
        }
      } catch {}
    })()

    state.timers.push($.clock.every(3000, async () => {
      if (state.stopped) return
      const value = await health($)
      if (!value) {
        if (!state.registered) {
          const started = await ensureBridge($)
          if (started) {
            await pushInfo($, started)
            await state.registerLive()
          }
        }
        return
      }
      await pushInfo($, value)
      // A restarted bridge (or one that pruned us) has no live entry for this
      // session even though signing up succeeded before: register again.
      const liveIds = Array.isArray(value?.live) ? value.live : null
      if (!state.registered || (liveIds && !liveIds.includes(sessionId))) {
        await state.registerLive()
      }
    }))

    state.timers.push($.clock.every(5000, async () => {
      if (state.stopped || !state.registered) return
      const result = await state.post('/live/event', { type: 'heartbeat', sessionId, cwd, model })
      // The bridge went away and came back: register again on the health tick.
      if (!result) state.registered = false
    }))

    state.timers.push($.clock.every(900, async () => {
      if (state.stopped || !state.registered) return
      const result = await state.post(`/live/commands?sessionId=${encodeURIComponent(sessionId)}`)
      if (!result) {
        state.registered = false
        return
      }
      const list = Array.isArray(result?.commands) ? result.commands : []
      for (const command of list) {
        // The bridge hands a command over again when its answer never arrived
        // (this loop died mid-delivery, the window closed, the bridge
        // restarted). One already delivered in this session's lifetime is not
        // sent a second time; the transcript echo is the record.
        if (delivered.has(command.id)) {
          await state.post('/live/result', { sessionId, commandId: command.id, ok: true, error: '' })
          continue
        }
        let ok = true
        let error = ''
        let created: { localId: string } | null = null
        try {
          if (command.type === 'prompt' && typeof command.text === 'string') {
            await submitPrompt($, command.text)
          } else if (command.type === 'steer' && typeof command.text === 'string') {
            // 插话: delivered into the running turn instead of waiting for it.
            await steerPrompt($, command.text)
          } else if (command.type === 'create' && typeof command.text === 'string') {
            // 手机新建任务: the desktop's own new-session path, so its list
            // shows the task at once (the bridge then reads its CLI id).
            created = await createTask($, command)
          } else if (command.type === 'abort') {
            if (!state.turnId) throw new Error('没有正在运行的回合')
            await $.turn.abort({ turnId: state.turnId })
          } else {
            throw new Error(`未知指令 ${command.type}`)
          }
        } catch (err) {
          ok = false
          error = err instanceof Error ? err.message : String(err)
        }
        delivered.add(command.id)
        // The store keeps a bounded tail of what ran here.
        while (delivered.size > 64) {
          const first = delivered.values().next().value
          if (first === undefined) break
          delivered.delete(first)
        }
        try {
          await $.store.set(deliveredKey, [...delivered])
        } catch {}
        // A result that did not reach the bridge is retried once: the bridge
        // keeps the command until it hears back.
        const posted = await state.post('/live/result', { sessionId, commandId: command.id, ok, error, ...(created ? { created } : {}) })
        if (!posted) {
          await $.clock.sleep(400)
          await state.post('/live/result', { sessionId, commandId: command.id, ok, error, ...(created ? { created } : {}) })
        }
      }
    }))

    return started
  })

  on('turn.start', ($, e, next) => {
    if (active && e.agentId === undefined) {
      active.turnId = e.turnId
      void active.post('/live/event', {
        type: 'turn.start',
        sessionId: active.sessionId,
        turnId: e.turnId,
        cwd: active.cwd,
      })
    }
    return next(e)
  })

  on('turn.complete', ($, e, next) => {
    if (active && e.agentId === undefined) {
      active.turnId = ''
      void active.post('/live/event', {
        type: 'turn.complete',
        sessionId: active.sessionId,
        cwd: active.cwd,
      })
    }
    return next(e)
  })

  on('tool.call', async ($, e, next) => {
    const state = active
    const inTurn = Boolean(state?.turnId)
    if (state && inTurn) {
      void state.post('/live/event', {
        type: 'tool.start',
        sessionId: state.sessionId,
        cwd: state.cwd,
        tool: e.tool,
        toolUseId: e.tool_use_id,
      })
    }
    try {
      // A question for the person: the phone draws the card from the
      // transcript while the call has no result. Only a call the phone itself
      // parks is answered here; otherwise the desktop window's own dialog (or
      // the phone, by typing) stays the way in.
      if (e.tool === 'AskUserQuestion' && state) {
        const answered = await askPhone($, state, e)
        if (answered !== null) return { result: answered }
      }
      return await next(e)
    } finally {
      if (e.tool === 'AskUserQuestion' && state) {
        // The turn moves on either way: the phone's card goes with it.
        void state.post('/live/answer', { sessionId: state.sessionId, callId: e.tool_use_id || '', cancel: true })
      }
      if (state && inTurn) {
        void state.post('/live/event', {
          type: 'tool.end',
          sessionId: state.sessionId,
          cwd: state.cwd,
          tool: e.tool,
          toolUseId: e.tool_use_id,
        })
      }
    }
  })

  on('session.end', ($, e, next) => {
    const state = active
    if (state && !state.stopped) {
      state.stopped = true
      for (const timer of state.timers) timer?.cancel?.()
      void state.post('/live/event', { type: 'session.end', sessionId: state.sessionId })
      try {
        $.ui.status(undefined)
      } catch {}
    }
    return next(e)
  })

  on('command.run', { command: 'claude-remote' }, async $ => {
    await $.ui.open({ id: PANE, title: 'Claude Remote' })
    const value = await health($)
    if (value && active) {
      active.lastHealth = ''
      await pushInfo($, value)
    }
    const view = value ? applyHealth(value) : await read($, info)
    return {
      text: view.phase === 'ready'
        ? `Claude Remote 已开启：${view.address}:${view.port}，配对码 ${view.code}`
        : `Claude Remote 尚未就绪${view.error ? `：${view.error}` : ''}`,
    }
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text } = $.ui.resolve(e)
    const view = await read($, info)
    if (view.phase === 'starting') {
      return (
        <Box flexDirection="column">
          <Text weight="semibold">Claude Remote</Text>
          <Text dimColor>正在启动局域网桥接服务…</Text>
        </Box>
      )
    }
    if (view.phase === 'error') {
      return (
        <Box flexDirection="column">
          <Text weight="semibold">Claude Remote</Text>
          <Text color="red">{view.error || '桥接服务不可用'}</Text>
          <Text dimColor>安装 Node.js 后重新打开此面板。</Text>
        </Box>
      )
    }
    return (
      <Box flexDirection="column">
        <Text weight="semibold">Claude Remote · 局域网模式</Text>
        <Text>电脑地址：{view.address}:{view.port}</Text>
        <Text>配对码：<Text weight="bold">{view.code}</Text></Text>
        <Text dimColor>在 Claude Go 的“远程主机 → Claude Remote”里扫码或输入配对码。</Text>
        {view.qr ? <Text mono>{view.qr}</Text> : null}
        <Text dimColor>已配对设备 {view.devices.length} 台 · 在线任务 {view.live} 个</Text>
        {view.devices.slice(0, 5).map(device => (
          <Text dimColor key={device.id}>· {device.name}</Text>
        ))}
      </Box>
    )
  })
}
