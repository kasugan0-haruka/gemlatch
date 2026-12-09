[简体中文](README.zh-CN.md) | **English**

# GemLatch

[![CI](https://github.com/DicSeek/gemlatch/actions/workflows/ci.yml/badge.svg)](https://github.com/DicSeek/gemlatch/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/DicSeek/gemlatch?sort=semver)](https://github.com/DicSeek/gemlatch/releases/latest)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

Let Claude Code, Cursor, or Antigravity delegate heavy repo work to Gemini Web while spending `0` host tokens waiting — or use Gemini Web directly as your local Coding Agent via official MCP Developer Mode.

> **Upstream Attribution & Fork Enhancements**: This repository is a customized fork derived from [**DicSeek/gemlatch**](https://github.com/DicSeek/gemlatch) (`v0.5.2`), distributed under [`GPL-3.0-only`](LICENSE) (preserving original copyright notices in [`NOTICE`](NOTICE)). Enhancements on top of upstream `v0.5.2`:
> - **9-Language `code_outline`**: Extends Rust (`syn`) and TypeScript/TSX outlines with Python, JavaScript/JSX, Go, C/C++, C#, Java, and Kotlin symbol extraction.
> - **Cloudflare Named Tunnel Integration**: `scripts/start.ps1` and `scripts/gemlatch-ctl.ps1` natively support fixed-hostname Named Tunnels via `.runtime/tunnel.token` (environment-injected `TUNNEL_TOKEN`, never leaked on CLI) alongside zero-restart workspace hot-switching.
> - **Polyglot Windows Checker Presets**: Built-in `allowlist.toml` presets and direct `node` + `tsc` resolution without `cmd.exe` wrapping (`cargo`, `git`, `ruff`, `pytest`, `node`, `tsc`, `go`).
> - **SSH Remote-CDP Attachment Staging**: Optional `--remote-attach-ssh` (`GEMLATCH_REMOTE_ATTACH_*`) and `.runtime/remote-cdp.json` auto-tunneling to stage sandbox-validated `--attach` files over SSH when Chrome CDP runs on a remote Linux host.

<p align="center">
  <img src="docs/images/demo-2-subagent-split.gif" alt="GemLatch subagent delegation demo" width="820">
</p>
<p align="center">
  <img src="docs/images/quota-comparison.png" alt="GemLatch quota comparison and dual-mode architecture" width="820">
</p>

## Prerequisites

GemLatch relies on Google's official Custom MCP Apps / Gemini Apps Developer Mode ([gemini.google.com/devmode](https://gemini.google.com/devmode)). Per Google's requirements, **all four** are mandatory or the Developer Mode entry stays hidden:

1. **Gemini / Google Account UI language set to English** (`English` / `United States`).
2. **Account and network in the US region, age 18+.**
3. **Personal Google account only** (Google Workspace business/education accounts are not supported).
4. **Gemini Apps Activity / History enabled.**

Google also requires a **public HTTPS Streamable HTTP** endpoint (MCP `2025-03-26`–`2025-11-25`) — direct `localhost` URLs and legacy SSE are not accepted, so pair GemLatch with an HTTPS tunnel (`ngrok` recommended, or `cloudflared`). Optional `delegate` mode additionally requires Chrome launched with `--remote-debugging-port=9222` and a separate `--user-data-dir` (required since Chrome 136).

## Installation

Download the archive for your platform from [GitHub Releases](https://github.com/DicSeek/gemlatch/releases/latest), extract it, and run:

```bash
# Linux / macOS — auto-creates ./secret.key (0600) on first run; Windows users can double-click start.bat
./gemlatch --root /path/to/your/project --allowlist ./allowlist.toml --key-file ./secret.key
```

For Windows PowerShell scripts (`start.ps1` / `stop.ps1` / `rotate-key.ps1`), building from source (`Rust 1.96+`), and tunnel setup, see [docs/setup.md](docs/setup.md).

## Quick Start

1. **Expose the gateway over HTTPS**: start `gemlatch` (port `3006`) and run `ngrok http 127.0.0.1:3006` (or `cloudflared tunnel --url http://127.0.0.1:3006`), then combine your domain with the auto-generated 43-char key in `./secret.key` (or `.runtime/secret.key` when using Windows `start.bat` / `scripts/start.ps1`): `https://<your-domain>/mcp/<key>`.
2. **Open Developer Mode in Gemini Web**: switch your Google account language to English (US), open [gemini.google.com](https://gemini.google.com), and click `</> Developer Mode` in the sidebar under **Preferences**.
3. **Register the Custom MCP App**: paste your full `https://.../mcp/<key>` URL, select `Streamable HTTP`, and save — confirm **8 tools** appear by default (`9` with `--enable-shell-exec`, `10` with `--enable-delegate`, up to `12` with `--enable-read-image`).
4. **Run your first local Coding Agent task**: open a new Gemini Web chat, mention `@<Your App Name>` once (not needed on follow-up turns in the same chat), and ask Gemini to inspect your repo with `workspace_snapshot` or `code_outline`. Mutating tools trigger Gemini's native **Allow / Deny** card.
5. **Run your first subagent task (optional)**: start with `--enable-delegate`, launch Chrome with `--remote-debugging-port=9222 --user-data-dir=<dir>` (signed in to Gemini), and run `gemlatch delegate --task-file task.md --mention <AppName> --new-chat --format json`.
6. **Wire up your host agent for automatic delegation**: run `gemlatch install-rule --agent antigravity --mention <AppName>` (also supports `claude` / `cursor` — writes the rule file with resolved absolute paths and app name), then **start a new chat** in your host agent so it loads the rule automatically. On Windows, double-click `start-delegate.bat` to start Mode 2 and auto-launch debug Chrome (the first time you switch from 8 to 10 tools, refresh/save the app once in Developer Mode).

> [!IMPORTANT]
> - **You must mention `@<Your App Name>` to invoke MCP tools**: in Gemini Web, include `@<Your App Name>` (the exact Custom MCP App name you registered in Developer Mode) in the **first message of every new chat** to activate GemLatch tools; follow-up turns in the same chat do not need `@`. In `delegate` / `install-rule`, pass the same name without `@` via `--mention <AppName>`.
> - **Host-agent auto-delegation requires installing the rule + opening a new chat**: after running Step 6 (`gemlatch install-rule`), open a new conversation in Antigravity, Claude Code, or Cursor for automatic delegation to take effect.

> **Troubleshooting**: For Mode 1 (Local Coding Agent), run `gemlatch doctor --skip-cdp` to check the local gateway (on Windows, run `.\scripts\verify-public.ps1 -FullSmoke` to verify the public HTTPS tunnel); for Mode 2 (`--enable-delegate`), run `gemlatch doctor` for an end-to-end check.

## Two Modes

### Local Coding Agent (Default Safe Mode)
Zero browser automation — pure official Streamable HTTP MCP. Exposes **8 sandboxed tools** locked to `--root` (`workspace_snapshot`, `code_outline`, `code_search`, `batch_read`, `git_diff`, `safe_patch` with `create: true`, `scoped_exec`, `rollback_last`), with atomic snapshots, zero-restart `gemlatch workspace set <dir>` switching, and optional read-only `--read-root <alias=DIR>` + opt-in `read_image` for MCP `ImageContent`-capable clients. Best when you want to chat directly with Gemini Web against a local repo. See [docs/reference.md](docs/reference.md).

### Subagent Delegation (`--enable-delegate`)
Adds `get_pending_task` and `report_task_done` plus a loopback-only Chrome CDP orchestrator so Claude Code, Cursor, or Antigravity can dispatch multi-file recon/edits — and attach local images, PDFs, or docs via `gemlatch delegate --attach <FILE>` directly into Gemini Web's vision pipeline — in one command while spending `0` host tokens waiting and receiving a `<= 3 KiB` JSON report. Run `gemlatch doctor` to verify gateway, delegate mode, Chrome CDP, and Gemini Web readiness in one command. All tool calls still use official MCP; CDP never touches credentials and immediately exits with `needs_human` (code `4`) on login, CAPTCHA, or Allow/Deny cards. See [docs/delegate-guide.md](docs/delegate-guide.md).

## Documentation

| Document | Description |
|---|---|
| [docs/setup.md](docs/setup.md) | Prebuilt archives, source builds, Windows scripts, ngrok/cloudflared, Gemini Web connection, testing, and troubleshooting |
| [docs/reference.md](docs/reference.md) | Dual-mode architecture, all 12 built-in tools (8 default + 4 opt-in), `allowlist.toml` & `extra_read_roots`, tool specs, security, and compliance |
| [docs/delegate-guide.md](docs/delegate-guide.md) | Subagent `delegate` workflow, Chrome 136 CDP setup, `--ui-mode`/`--web-model` gates, `--acceptance`, `--cross-review`, batch queues, exit codes, and `selectors.toml` |
| [docs/internal/cdp-findings.md](docs/internal/cdp-findings.md) | Internal developer reference: Chrome CDP contract and DOM selector baseline |
| [examples/README.md](examples/README.md) | Multi-language `allowlist` variants, host-agent rules, and dispatch script templates |
| [CHANGELOG.md](CHANGELOG.md) | Release history and version-by-version changes |

## License

GNU GPLv3 (`GPL-3.0-only`) — see [LICENSE](LICENSE).
