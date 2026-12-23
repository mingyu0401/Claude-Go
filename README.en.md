<p align="center">
  <a href="README.md">简体中文</a> · <b>English</b>
</p>

# Claude Go

> **This project is discontinued.** Reason: Claude Code CLI is already perfect. We recommend [Claude Code UI (CloudCLI)](https://github.com/siteboon/claudecodeui).
>
> ![CloudCLI](docs/assets/cloudcli.jpg)

Claude Go is an Android client for remotely working with **Claude Desktop** on your local network. It is a fork of [dsh-Go](https://github.com/ccch1mneyyy/dsh-go).

After installing [`claude-remote-plugin`](claude-remote-plugin/README.md) in Claude Desktop on your computer, your phone can:

- see every Claude task's live status, conversation, tool calls and turn progress in real time, with step titles matching the desktop;
- send prompts to a task, steer a running turn, or stop it; messaging a task that is not running wakes it again in its own workspace;
- create tasks from the phone: they are started natively by Claude Desktop and appear in its sidebar right away, with the permission mode, model and effort kept in sync with the desktop;
- answer Claude's question cards from the phone, and pick the model, effort and permission mode (Auto / Manual / Accept edits / Plan / Bypass permissions);
- view images referenced in transcripts, send pictures or files as attachments, and keep drafts saved automatically.

It also keeps the upstream dsh-Go local engine, remote hosts, phone control, plugin market, tavern and desktop pets; see the [user guide](docs/guide/README.md) (Chinese).

## Quick start

### Phone

Download an APK from [GitHub Releases](https://github.com/mingyu0401/Claude-Go/releases/latest) and install it (Android 8.0+; pick the arm64 build for most phones).

### Computer (Claude Desktop plugin)

Requires Node.js. Add this repository's `claude-remote-plugin` as a Claude Code plugin marketplace and install it for your user:

```bash
git clone https://github.com/mingyu0401/Claude-Go.git
claude plugin marketplace add "<repo-path>\claude-remote-plugin"
claude plugin install lan-remote@claude-remote -y
```

Replace `<repo-path>` with your checkout path. Then restart Claude Desktop (or run `/reload-plugins` in a session); the plugin pane shows the computer's address, a 6-digit pairing code and a QR code.

On the phone open 远程主机 → Claude Remote → 添加电脑 and scan the code or enter the pairing code. Phone and computer must be on the same LAN; no sign-in is needed and no traffic leaves the local network. See [claude-remote-plugin/README.md](claude-remote-plugin/README.md) for details and configuration.

If the computer is a third-party / proxy deployment (running the CLI alone reports `Not logged in`), add `claudeEnv` (gateway URL and credentials) to `~/.claude-remote/config.json`; see the plugin README.

## Build from source

The flow below targets Linux x86_64 (Bash, Python 3, Git, etc.; the toolchain script installs JDK 17, Flutter 3.47.7 and the Android SDK/NDK):

```bash
git clone https://github.com/mingyu0401/Claude-Go.git
cd Claude-Go

bash tooling/setup-toolchain.sh
source tooling/env.sh
bash runtime/build-runtime.sh arm64-v8a
DSH_BETA_TOKEN_FILE= bash tooling/build-apk.sh -f arm64 --no-companion
```

The output is `app/build/app/outputs/flutter-apk/app-arm64-release.apk`. Without `app/android/key.properties` the build uses a local debug signature and cannot replace an APK signed with a different key. For other options run `tooling/build-apk.sh --help` and see [CONTRIBUTING.md](CONTRIBUTING.md).

## Repository layout

| Path | Contents |
| --- | --- |
| `app/` | Flutter UI and the Android / iOS / HarmonyOS hosts |
| `claude-remote-plugin/` | Claude Desktop LAN bridge plugin (`server/bridge.js`) and hook |
| `packages/` | Pure Dart packages: `dsh_client`, `dsh_remote`, `dsh_tavern`, `dartssh2` |
| `runtime/`, `sdk/`, `examples/`, `market/` | Upstream dsh-Go runtime, plugin SDK, examples and plugin market catalog |
| `docs/`, `tooling/`, `services/`, `site/`, `infra/` | Docs and architecture map, build scripts, supporting services and site |

## How it compares

Compared with the also AGPL-3.0 open-source [Claude Code UI (CloudCLI)](https://github.com/siteboon/claudecodeui) (~15k stars):

| | Claude Go | Claude Code UI (CloudCLI) |
| --- | --- | --- |
| Form | Native Android app | Browser web UI (plus an optional desktop app and cloud service) |
| Works with | Sessions in Claude Desktop (via `claude-remote-plugin`) | Claude Code CLI sessions (also Cursor CLI and Codex) |
| Connection | Direct LAN link between phone and computer, pairing code / QR, no sign-in | Self-hosted service on your computer (npm / Docker) or CloudCLI Cloud, opened in a browser |
| Highlights | Tasks created natively in Claude Desktop, model / effort / permissions synced with the desktop, steering, stopping a turn, waking a task in its workspace, question cards | Web IDE: file tree, built-in terminal, Git panel, browser tools, plugin system |
| License | AGPL-3.0 | AGPL-3.0 |

## Notes

This software is provided “as is”, without warranty of accuracy or availability (see sections 15–17 of [LICENSE](LICENSE)). AI output, command execution and file edits can be wrong; verify important results and keep backups, and review previews before sharing links or exported content.

## License and credits

Open-sourced under [AGPL-3.0](LICENSE) (`sdk/` and `examples/` are MIT). Forked from [dsh-Go](https://github.com/ccch1mneyyy/dsh-go) by [ccch1mneyyy](https://github.com/ccch1mneyyy), built on [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness). When republishing based on this project, credit this repository and the upstream repository and retain the copyright, license and modification notices. The DSH Go name, marks and the Deepy / Whale girl characters are outside the AGPL grant; this fork uses `Claude Go` as its app name. See [ASSETS.md](ASSETS.md) for asset terms and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party components.

Claude Go is a community fork, not affiliated with or endorsed by DeepSeek or Anthropic; Claude, DeepSeek and their marks belong to their respective owners.
