export type RemoteDevice = { id: string; name: string; pairedAt: number; lastSeen: number }

export type RemoteInfo = {
  phase: 'starting' | 'ready' | 'error'
  error?: string
  address: string
  port: number
  code: string
  uri: string
  qr: string
  devices: RemoteDevice[]
  live: number
  discovery: boolean
}

declare module 'claude-code' {
  interface PluginState {
    'lan-remote': { info: Shaped<RemoteInfo> }
  }
}
