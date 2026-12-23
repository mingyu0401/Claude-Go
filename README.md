<p align="center">
  <b>简体中文</b> · <a href="README.en.md">English</a>
</p>

# Claude Go

> **本项目已停止更新。** 原因：Claude Code CLI 已经做得太完美了。推荐使用 [Claude Code UI（CloudCLI）](https://github.com/siteboon/claudecodeui)。
>
> ![CloudCLI](docs/assets/cloudcli.jpg)

Claude Go 是 **Claude Desktop** 的 Android 局域网远程客户端，fork 自 [dsh-Go](https://github.com/ccch1mneyyy/dsh-go)。

在电脑的 Claude Desktop 里安装 [`claude-remote-plugin`](claude-remote-plugin/README.md) 后，手机可以：

- 实时查看电脑上每个 Claude 任务的运行状态、对话内容、工具调用与回合进度，步骤文字与电脑端一致；
- 向任务继续发消息、插话或停止当前回合；任务未在电脑上运行时，发消息会在它自己的工作区重新唤醒它；
- 在手机上新建任务：任务由 Claude Desktop 原生创建并实时出现在电脑侧栏，权限模式、模型与思考强度与桌面端一致；
- 在手机上回答 Claude 的提问卡片，选择模型、思考强度与权限模式（自动 / 手动 / 接受编辑 / 计划 / 绕过权限）；
- 查看转录里的图片，以图片或文件形式发送附件，草稿自动保存。

同时保留上游 dsh-Go 的本机运行环境、远程主机、手机操控、插件市场、酒馆与桌宠等功能，见[使用指南](docs/guide/README.md)。

## 快速开始

### 手机端

从 [GitHub Releases](https://github.com/mingyu0401/Claude-Go/releases/latest) 下载 APK 安装（Android 8.0 及以上；常见手机选 arm64 包）。

### 电脑端（Claude Desktop 插件）

需要 Node.js。在终端里把本仓库的 `claude-remote-plugin` 加为 Claude Code 插件市场并安装到用户级：

```bash
git clone https://github.com/mingyu0401/Claude-Go.git
claude plugin marketplace add "<仓库路径>\claude-remote-plugin"
claude plugin install lan-remote@claude-remote -y
```

把 `<仓库路径>` 换成你本机的克隆路径。装好后重启 Claude Desktop（或在会话里执行 `/reload-plugins`），插件面板会显示电脑地址、6 位配对码和二维码。

在手机 Claude Go 中打开「远程主机 → Claude Remote → 添加电脑」，扫码或输入配对码。手机与电脑需在同一局域网；无需登录，流量不经过公网。插件细节与配置见 [claude-remote-plugin/README.md](claude-remote-plugin/README.md)。

如果电脑是第三方 / 代理部署（命令行单独运行会报 `Not logged in`），在 `~/.claude-remote/config.json` 中补上 `claudeEnv`（网关地址与凭据），详见插件 README。

## 从源码构建

以下流程面向 Linux x86_64（需要 Bash、Python 3、Git 等；工具链脚本会安装 JDK 17、Flutter 3.47.7 与 Android SDK/NDK）：

```bash
git clone https://github.com/mingyu0401/Claude-Go.git
cd Claude-Go

bash tooling/setup-toolchain.sh
source tooling/env.sh
bash runtime/build-runtime.sh arm64-v8a
DSH_BETA_TOKEN_FILE= bash tooling/build-apk.sh -f arm64 --no-companion
```

产物为 `app/build/app/outputs/flutter-apk/app-arm64-release.apk`。不配置 `app/android/key.properties` 时使用本地 debug 签名，不能覆盖不同签名的安装包。其余构建选项见 `tooling/build-apk.sh --help` 与 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 目录

| 路径 | 内容 |
| --- | --- |
| `app/` | Flutter 界面与 Android / iOS / HarmonyOS 宿主 |
| `claude-remote-plugin/` | Claude Desktop 的局域网桥接插件（`server/bridge.js`）与 hook |
| `packages/` | 纯 Dart 包：`dsh_client`、`dsh_remote`、`dsh_tavern`、`dartssh2` |
| `runtime/`、`sdk/`、`examples/`、`market/` | 上游 dsh-Go 的运行时、插件 SDK、示例与插件市场目录 |
| `docs/`、`tooling/`、`services/`、`site/`、`infra/` | 文档与架构地图、构建脚本、配套服务与站点 |

## 与其他项目的对比

与同样以 AGPL-3.0 开源的 [Claude Code UI（CloudCLI）](https://github.com/siteboon/claudecodeui)（约 1.5 万 stars）相比：

| | Claude Go | Claude Code UI（CloudCLI） |
| --- | --- | --- |
| 形态 | 原生 Android 应用 | 浏览器 Web UI（另有可选桌面端与云服务） |
| 连接对象 | Claude Desktop 的会话（经 `claude-remote-plugin`） | Claude Code CLI 等命令行会话（另支持 Cursor CLI、Codex） |
| 使用方式 | 手机与电脑同一局域网直连，配对码 / 二维码，无需登录 | 在本机自托管服务（npm / Docker）或用 CloudCLI Cloud，通过浏览器访问 |
| 特色 | 任务由 Claude Desktop 原生创建并接管，模型 / 思考强度 / 权限与桌面同步，可插话、停止回合，未运行的任务在原工作区唤醒，支持提问卡片 | 文件树、内置终端、Git 面板、浏览器工具、插件系统等 Web IDE 能力 |
| 许可 | AGPL-3.0 | AGPL-3.0 |

## 注意</｜DSML｜ parameter excitement="high" />

本软件按“现状”提供，不保证准确性与持续可用性（见 [LICENSE](LICENSE) 第 15–17 条）。AI 输出、命令执行与文件修改可能出错，请核验重要结果并做好备份；分享链接与导出内容前请检查预览。

## 授权与致谢

本项目以 [AGPL-3.0](LICENSE) 协议开源发布（`sdk/`、`examples/` 为 MIT），源自 [dsh-Go](https://github.com/ccch1mneyyy/dsh-go)（作者 [ccch1mneyyy](https://github.com/ccch1mneyyy)），基于 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)。基于本项目再发布时，请标注本仓库与上游仓库，并保留版权、许可与修改声明。DSH Go 的名称、标识及 Deepy、鲸娘形象不在 AGPL 授权范围内，本分支使用 `Claude Go` 作为应用名；素材条款见 [ASSETS.md](ASSETS.md)，第三方组件条款见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

Claude Go 是社区分支，与 DeepSeek 及 Anthropic 均无关联；Claude、DeepSeek 等名称与标识归各自所有者所有。
