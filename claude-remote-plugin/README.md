# Claude Remote

Claude Remote 是 Claude Desktop 的局域网远程插件。它在电脑上运行一个只监听局域网的桥接服务，把 Claude Desktop 的会话实时状态、对话内容和工具调用提供给 Claude Go 手机端；手机可以查看每个任务并直接发送提示词继续开发。

## 安装

在本机终端里把本目录加为插件市场并安装到用户级，之后每个 Claude 会话都会加载它：

```bash
claude plugin marketplace add "C:\ClaudePLAY\Claude Go\src\claude-remote-plugin"
claude plugin install lan-remote@claude-remote -y
```

装好后重启 Claude Desktop（或在会话里执行 `/reload-plugins`），插件面板会显示电脑地址、6 位配对码和二维码。更新插件代码后无需重装：它是从本目录直接读取的。

## 使用

1. 在 Claude Desktop 中启用本插件（插件面板会显示电脑地址、6 位配对码和二维码）。
2. 在手机 Claude Go 里打开「远程主机 → Claude Remote → 添加电脑」，扫码或输入配对码。
3. 配对后即可实时查看任务状态；任务在电脑上运行时还能在手机上继续对话或停止回合。
4. 任务没在电脑上运行时，手机发消息会让电脑重新启动它（在它自己的工作区里接着跑），不需要先在电脑上打开。

## 唤醒未运行的任务

手机发消息时，桥接用本机的 Claude Code 命令行把该任务续起来（`claude -p <消息> --resume <任务 id>`，工作目录是该任务自己的工作区，并带上手机选的模型与权限模式）。可执行文件默认用 Claude Desktop 自带的那一份；要指别处、或这台机器是第三方/代理部署（命令行单独跑会报 `Not logged in`），在 `~/.claude-remote/config.json` 里补：

```json
{
  "claudePath": "C:\\path\\to\\claude.exe",
  "claudeEnv": { "ANTHROPIC_BASE_URL": "http://127.0.0.1:PORT", "ANTHROPIC_AUTH_TOKEN": "…" }
}
```

`claudeEnv` 原样进子进程环境，用来补齐桌面端才有的服务地址与凭据。改完重启桥接（关掉 `node` 里那个 `bridge.js`，插件下次会自动拉起）。

## 手机上能做的

- 顶栏右侧：模型胶囊，列出这台电脑实际跑过的模型，选完即写入该任务。
- 发送框上方：权限 pill，Claude Code 的四种模式（每次询问 / 自动接受编辑 / 只做计划 / 完全权限）。
- 发送框内右侧：上下文占用环，按该任务最后一次请求的 token 与压缩窗口算。
- 侧滑抽屉长按任务：置顶、重命名、移到文件夹、分享（复制为文本）、多选、归档、永久删除。归档与置顶由桥接保存在 `~/.claude-remote/state.json`（Claude Code 本身没有这两项）。
- 图片：手机发来的图片在两端都显示为图像；电脑端转录里的图片块，手机也能看到。

## 要求

- 手机与电脑在同一局域网。
- 电脑已安装 Node.js（桥接服务由插件自动拉起）。
- 无需登录，不使用公网中转；配对令牌只保存在本机与手机的安全存储中。

## 端口

- TCP 43117：手机与电脑之间的会话协议。
- UDP 43119：局域网自动发现。
- 127.0.0.1:43118：仅本机使用的插件控制端口。
