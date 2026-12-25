# AIAT Code

A fast, native **Windows PowerShell AI coding CLI** with streaming reasoning, real-time HUD metrics, multi-protocol provider support, tool calling and MCP integration.

Written from scratch for **Windows PowerShell 5.1+** (no external dependencies, no Node runtime required).

## Features

- **Multi-protocol LLM streaming**:
  - `openai` — OpenAI Chat Completions (`/v1/chat/completions`, SSE `reasoning_content` + `content`)
  - `responses` — OpenAI Responses API (`/v1/responses`)
  - `anthropic` — Anthropic Messages (`/v1/messages`, `thinking_delta` + `text_delta`, `x-api-key` auth)
  - `gemini` — Google Gemini (`streamGenerateContent?alt=sse`, `thought` + `text` + `functionCall`)
  - `ollama` — Ollama native (`/api/chat` NDJSON `thinking` + `content`, automatic `/api/show` context-length probe)
- **Interactive setup menu (`/settings`)**:
  - Custom **Base URL**, **Port** (`0` = use default URL port, or any custom port), **API Key**, protocol, auth header, extra JSON body parameters, temperature, effort level.
  - Multiple independent **profiles** (`/profile new <name>`, `/profile switch <name>`), stored locally in `%USERPROFILE%\.aiat\settings.json` (never written into the repository). API keys are only shown masked in the UI.
- **Model picker (`/models` & `/model`)**:
  - Pulls `/models` (or `/api/tags` for Ollama, `/v1beta/models` for Gemini) from your endpoint, pick by number or name.
  - Automatically resolves **max context window** and **max output tokens** for the chosen model (from remote metadata, Ollama `/api/show`, or built-in model catalog). Override anytime in `/settings`.
- **Live HUD & Thinking Stream**:
  - Top pinned status bar (ANSI scroll-region) showing permission mode, effort level, model, state, context occupancy %, cumulative M tokens, live output tok/s and cache hit %.
  - Streaming thinking blocks with three display modes: `full`, `compact`, `none` (`/think`). Type `/think` to expand the previous turn's full reasoning.
  - Per-turn metrics: cumulative M tokens (plus exact count), prompt & cache-hit tokens, output tok/s, context occupancy %, TTFT and total latency.
- **Context management & local storage**:
  - Proactive cache-aware compaction (DSH-style pressure check, tool-result pruning first, KV-cache-reusing summarizer, checkpoint prewarm; `/compact auto`, `/compact`, `/context`).
  - Custom storage directory (`/storage <dir>` or `/settings` item 8):
    - `streams/<session_id>_thinking.log` and `<session_id>_output.log` — live appended reasoning and output streams.
    - `sessions/<session_id>.json` — full session and summary archive.
    - `sessions/<session_id>.wire.jsonl` — per-turn metrics (`cumulative_m_token`, `context_occupancy_pct`, `output_tps`, `ttft_ms`, etc.).
  - All logs and sessions stay **100% on your local machine**.
- **Tool calling & permissions**:
  - Built-in tools: `read_file`, `list_dir`, `grep_search`, `write_file`, `run_shell`.
  - Three permission modes: `auto` (execute automatically), `manual` (ask before write/shell), `read-only` (block all writes and commands).
- **MCP (Model Context Protocol)**:
  - Persistent **stdio** MCP client (JSON-RPC over stdin/stdout, auto process cleanup) and **Streamable HTTP** MCP client.
  - Config via `.aiat/mcp.json` in the project or `%USERPROFILE%\.aiat\mcp.json`:
    ```json
    {
      "mcpServers": {
        "local-tools": {
          "command": "python",
          "args": ["server.py"]
        },
        "remote-tools": {
          "url": "http://127.0.0.1:8080/mcp",
          "headers": { "Authorization": "Bearer YOUR_TOKEN" }
        }
      }
    }
    ```

## Quick Start

Requires Windows PowerShell 5.1+ (built into Windows 10/11).

```powershell
# 1. Launch interactive TUI (configure endpoint & key inside with /settings)
powershell -ExecutionPolicy Bypass -File .\aiat.ps1

# 2. Or start with explicit endpoint, port, key and model:
powershell -ExecutionPolicy Bypass -File .\aiat.ps1 -Protocol openai -BaseUrl "https://api.example.com" -Port 8080 -ApiKey "YOUR_API_KEY" -Model "model-name"

# 3. Anthropic-compatible endpoint example:
powershell -ExecutionPolicy Bypass -File .\aiat.ps1 -Protocol anthropic -BaseUrl "https://api.example.com" -ApiKey "YOUR_API_KEY" -Model "model-name"

# 4. One-shot run (non-interactive):
powershell -ExecutionPolicy Bypass -File .\aiat.ps1 -Once -Prompt "Explain what a closure is in 3 sentences." -Effort low

# 5. Connect MCP servers on startup:
powershell -ExecutionPolicy Bypass -File .\aiat.ps1 -ConnectMcp
```

## Slash Commands

| Command | Description |
|---|---|
| `/settings` (`/config`) | Open interactive settings menu; also accepts direct args like `/settings port 8080`, `/settings key sk-xxx`, `/settings url https://...`, `/settings protocol anthropic` |
| `/models [filter]` | Fetch models from endpoint and pick one (auto-applies max context & output limits) |
| `/model <name>` | Switch model immediately (auto-resolves max limits) |
| `/profile [new\|switch\|save\|del]` | Manage named provider profiles (each with its own protocol, port, URL, key, model) |
| `/effort [none\|minimal\|low\|medium\|high\|xhigh\|max]` | View or change reasoning effort |
| `/storage [path]` | View or change local storage root directory (thinking logs, sessions, metrics) |
| `/context` | Show current context usage, window size, budget, occupancy % |
| `/compact [extra instructions]` | Compact older conversation history into a summary |
| `/compact auto <on\|off\|0.1-0.95>` | Enable/disable proactive auto-compaction or set threshold ratio (default 0.5, persisted) |
| `/think [full\|compact\|none]` | Toggle reasoning display mode; with no arg, prints previous turn's full thinking |
| `/mode [auto\|manual\|read-only]` | Switch tool permission mode |
| `/tools` | List available built-in and MCP tools |
| `/mcp [connect]` | View or connect MCP servers from `mcp.json` |
| `/stats` | Session cumulative tokens, cache hit rate, context occupancy and local file paths |
| `/clear`, `/save`, `/sessions` | Start fresh session, save current session, list saved session files |
| `/exit` (`/q`) | Exit the CLI |
| `!<command>` | Run a PowerShell command directly (e.g. `!Get-ChildItem`) |

## Keyboard & Input Tips

- **Enter**: send message.
- **Shift+Enter** or **Alt+Enter**: insert newline (multi-line input).
- **Up / Down arrows**: browse input history (via PSReadLine).
- **Tab**: complete slash commands.
- Piped stdin (e.g. `Get-Content prompt.txt | powershell -File aiat.ps1`) automatically runs in non-interactive line mode.

## Security & Privacy

- Your API key is stored only in `%USERPROFILE%\.aiat\settings.json` on your machine and sent only to the endpoint you configure.
- Never commit `.aiat/` session files or `settings.json` to source control (see `.gitignore`).
