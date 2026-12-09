**简体中文** | [English](README.md)

# GemLatch

[![CI](https://github.com/DicSeek/gemlatch/actions/workflows/ci.yml/badge.svg)](https://github.com/DicSeek/gemlatch/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/DicSeek/gemlatch?sort=semver)](https://github.com/DicSeek/gemlatch/releases/latest)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

让 Claude Code、Cursor 或 Antigravity（反重力）把重活派给 Gemini 网页端，自己等待期 `0` Token 等结果——或通过官方 MCP Developer Mode 直接把 Gemini 网页端变成你的本地 Coding Agent。

> **上游溯源与定制增强说明**：本仓库基于原项目 [**DicSeek/gemlatch**](https://github.com/DicSeek/gemlatch)（`v0.5.2`）Fork 改造而来，遵循 [`GPL-3.0-only`](LICENSE) 开源协议（完整保留原版权与 [`NOTICE`](NOTICE) 声明）。在保持上游 `v0.5.2` 全部核心能力与安全边界的基础上，新增以下定制增强：
> - **9 语言 `code_outline` 符号大纲**：在上游 Rust（`syn`）与 TypeScript/TSX 之外，扩展支持 Python、JavaScript/JSX、Go、C/C++、C#、Java 与 Kotlin 源码大纲提取。
> - **Cloudflare Named Tunnel 固定隧道与运维控制**：`scripts/start.ps1` 与 `scripts/gemlatch-ctl.ps1` 原生支持读取 `.runtime/tunnel.token`（仅通过子进程环境变量 `TUNNEL_TOKEN` 注入）绑定固定域名，以及网关在线零重启热切工作区。
> - **Windows 多语言检查器开箱适配**：`allowlist.toml` 集成 `cargo`、`git`、`ruff`、`pytest`、`node`、`tsc`、`go` 共 10 项预设，支持 Windows 下免 `cmd.exe` 直调 `node` + `tsc` CLI。
> - **跨机 SSH Remote-CDP 附件暂存**：新增 `--remote-attach-ssh`（`GEMLATCH_REMOTE_ATTACH_*`）与 `.runtime/remote-cdp.json` 隧道自愈，当调试版 Chrome 运行在远端 Linux 主机时，本地沙箱校验通过后自动经 SSH 暂存 `--attach` 图片/文档并在上传就绪后即刻销毁。

<p align="center">
  <img src="docs/images/demo-2-subagent-split.gif" alt="GemLatch 子代理闭环委派演示" width="820">
</p>
<p align="center">
  <img src="docs/images/quota-comparison-zh.png" alt="GemLatch 主代理额度对比与双模式架构" width="820">
</p>

## 适用前提

GemLatch 依赖 Google 官方的 Custom MCP Apps / Gemini Apps Developer Mode（[gemini.google.com/devmode](https://gemini.google.com/devmode)）。按 Google 要求，以下 **4 项条件缺一不可**，否则网页端不会显示 Developer Mode 入口：

1. **界面语言必须切换为 English**（`English` / `United States`），简体中文等非英文界面下入口隐藏。
2. **账号与网络处于美国（US）地区，且年满 18 岁。**
3. **仅支持个人 Google 账号**（暂不支持 Google Workspace 企业 / 教育账号）。
4. **必须开启 Gemini Apps Activity / History**（历史记录）。

此外，Google 仅接受**公网 HTTPS 的 Streamable HTTP 端点**（MCP `2025-03-26`–`2025-11-25`），不支持 `localhost` 直连或旧版 SSE，需配合 HTTPS 隧道（推荐 `ngrok`，亦支持 `cloudflared`）。可选 `delegate` 模式还要求 Chrome 以 `--remote-debugging-port=9222` 配合独立 `--user-data-dir` 启动（Chrome 136 起强制要求）。

## 安装

前往 [GitHub Releases](https://github.com/DicSeek/gemlatch/releases/latest) 下载对应平台压缩包，解压后直接运行：

```bash
# Linux / macOS — 首次运行自动生成 ./secret.key（0600 权限）；Windows 解压后可直接双击 start.bat
./gemlatch --root /path/to/your/project --allowlist ./allowlist.toml --key-file ./secret.key
```

Windows 一键 PowerShell 脚本（`start.ps1` / `stop.ps1` / `rotate-key.ps1`）、源码编译（`Rust 1.96+`）及隧道配置详见 [docs/setup.md](docs/setup.md)。

## 快速开始

1. **通过 HTTPS 暴露本地网关**：启动 `gemlatch`（默认端口 `3006`）并运行 `ngrok http 127.0.0.1:3006`（或 `cloudflared tunnel --url http://127.0.0.1:3006`），将域名与首次启动自动生成的 43 位密钥（手动运行位于 `./secret.key`，Windows `start.bat` / `scripts/start.ps1` 位于 `.runtime/secret.key`）拼为 `https://<你的域名>/mcp/<key>`。
2. **打开 Gemini 网页端 Developer Mode**：将 Google 账号语言设为 English (US)，打开 [gemini.google.com](https://gemini.google.com)，在左侧边栏 **Preferences** 下进入 `</> Developer Mode`。
3. **添加 Custom MCP App**：填入完整 `https://.../mcp/<key>`、协议选 `Streamable HTTP` 并保存——默认应识别到 **8 个工具**（加 `--enable-shell-exec` 为 `9` 个，加 `--enable-delegate` 为 `10` 个，再加 `--enable-read-image` 最高 `12` 个）。
4. **跑通首个本地 Coding Agent 任务**：新开对话输入一次 `@<你的应用名>` 激活（同一会话后续无需重复 `@`），让 Gemini 调用 `workspace_snapshot` 或 `code_outline` 分析代码；写操作会自动弹原生 **Allow / Deny** 确认卡片。
5. **跑通首个子代理任务（可选）**：加 `--enable-delegate` 启动网关，以 `--remote-debugging-port=9222 --user-data-dir=<独立目录>` 启动已登录 Gemini 的 Chrome，运行 `gemlatch delegate --task-file task.md --mention <应用名> --new-chat --format json`。
6. **接入主 Agent 自动外包**：运行 `gemlatch install-rule --agent antigravity --mention <应用名>`（同样支持 `claude` / `cursor`，自动写入对应规则位置并填入绝对路径与 App 名），随后在主 Agent 中**新开一个对话**即可自动生效。Windows 可直接双击 `start-delegate.bat` 同时启动模式二网关并自动拉起调试版 Chrome（首次从 8 工具切到 10 工具需在 Developer Mode 刷新保存一次）。

> [!IMPORTANT]
> - **在 Gemini 网页端必须 `@<你的应用名>` 才会调用 MCP 工具**：每次在 Gemini 网页端**新开对话**时，首条消息务必输入 `@<你的应用名>`（你在 Developer Mode 里填的 Custom MCP App 名称）激活工具，否则 Gemini 不会调用本地工具；同一对话内后续追问无需重复 `@`。子代理模式（`delegate` / `install-rule`）请在 `--mention <应用名>` 中填同一个名字（不带 `@`）。
> - **主 Agent 自动调用的前提**：完成第 6 步 `gemlatch install-rule` 后，务必在 Antigravity / Claude Code / Cursor 中**新开一个对话**，全局规则才会加载并开始自动派单。

> **排障提示**：模式一（本地 Coding Agent）请运行 `gemlatch doctor --skip-cdp` 检查本地网关（Windows 检查公网 HTTPS 隧道连通可运行 `.\scripts\verify-public.ps1 -FullSmoke`）；模式二（`--enable-delegate`）全链路排查请直接运行 `gemlatch doctor`。

## 两种模式

### 本地 Coding Agent（默认安全模式）
零浏览器自动化，100% 官方原生 Streamable HTTP MCP。默认开放 **8 个硬沙箱工具**（`workspace_snapshot`、`code_outline`、`code_search`、`batch_read`、`git_diff`、支持 `create: true` 的 `safe_patch`、`scoped_exec`、`rollback_last`），自带原子快照回滚、`gemlatch workspace set <dir>` 零重启切项目，以及可选外部只读目录 `--read-root <alias=DIR>` 与 opt-in `read_image`（供支持 MCP `ImageContent` 的客户端使用）。详见 [docs/reference.md](docs/reference.md)。

### 子代理模式（`--enable-delegate`）
额外开放 `get_pending_task` / `report_task_done` 与本机回环 Chrome CDP 编排，让 Claude Code、Cursor 或 Antigravity 单命令外包读码/改码，并支持通过 `gemlatch delegate --attach <FILE>` 安全上传本机图片、PDF 与文档直达 Gemini 网页端原生视觉能力，主代理等待期 `0` Token、完工仅收回 `<= 3 KiB` JSON。运行 `gemlatch doctor` 可一键体检网关、delegate 模式、Chrome CDP 与 Gemini 登录/输入框就绪度。所有工具调用仍走官方 MCP；CDP 不接触凭证，遇登录、人机验证或 Allow/Deny 卡片立即退出 `needs_human`（退出码 `4`）交还人工。详见 [docs/delegate-guide.md](docs/delegate-guide.md)。

## 文档索引

| 文档 | 说明 |
|---|---|
| [docs/setup.md](docs/setup.md) | 预编译包、源码构建、Windows 脚本、ngrok/cloudflared 隧道、Gemini 绑定步骤、测试与排障 |
| [docs/reference.md](docs/reference.md) | 双模式架构、12 个内置工具清单（8 默认 + 4 选配）、`allowlist.toml` 与 `extra_read_roots` 配置、工具输出规范、安全与合规边界 |
| [docs/delegate-guide.md](docs/delegate-guide.md) | 子代理 `delegate` 指南、Chrome 136 CDP 配置、`--ui-mode`/`--web-model` 门禁、验收门、交叉审查、批量队列、退出码与 `selectors.toml` |
| [docs/internal/cdp-findings.md](docs/internal/cdp-findings.md) | 内部开发参考：Chrome CDP 协议契约与 Gemini Web DOM 选择器基线 |
| [examples/README.md](examples/README.md) | 多语言 `allowlist` 变体、宿主 Agent 委派规则与派单脚本模板说明 |
| [CHANGELOG.md](CHANGELOG.md) | 版本发布历史与逐版变更记录 |

## 开源协议

本项目基于 [GNU GPLv3](LICENSE)（`GPL-3.0-only`）开源。
