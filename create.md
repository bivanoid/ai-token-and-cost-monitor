# Project Specification: Noctalia AI Token & Usage Monitor Plugin

## 1. Objective
Build a complete, production-ready **Noctalia Shell (v5+)** plugin written in **Luau** (`plugin_api = 47` or higher) that tracks, aggregates, and displays real-time AI API token usage, quota limits, and estimated costs across multiple providers (**Anthropic / Claude**, **Google Gemini**, **OpenAI**, and **OpenRouter**) based on the API keys configured by the user.

---

## 2. Target Architecture & Noctalia v5 Plugin Conventions
Noctalia v5 plugins run in isolated **Luau VMs** off the main UI thread. Memory is **not** shared directly between entry scripts; instead, entries communicate via `noctalia.state` (shared key-value state) and IPC.

### Directory Structure
Create the plugin inside a clean directory (e.g., `ai-token-usage/`):
```text
ai-token-usage/
├── plugin.toml              # Manifest, entry declarations, and typed settings schema
├── service.luau             # Background polling service (single source of truth)
├── widget.luau              # Top/side bar widget (summary badge + tooltip)
├── panel.luau               # Interactive popup panel (detailed breakdown, charts/bars, refresh)
├── lib/
│   ├── providers.luau       # API fetchers & parsers for Claude, Gemini, OpenAI, OpenRouter
│   └── formatter.luau       # Token count (K/M), currency ($), and percentage formatting helpers
└── translations/
    └── en.json              # Flattened dotted i18n keys for settings & UI labels
```

---

## 3. Functional Requirements

### A. Supported AI Providers & API Key Handling
Users must be able to configure one or more API keys via Noctalia's native plugin settings (`[[setting]]` in `plugin.toml` with `secret = true`) **OR** fallback to environment variables / local CLI config files if left blank:

1. **Anthropic (Claude):**
   - **Input:** Admin API Key (`sk-ant-admin...`) or Standard API Key (`sk-ant-...`).
   - **Endpoint / Method:**
     - If Admin API key is provided: Query `GET https://api.anthropic.com/v1/organizations/usage_report/messages` and `cost_report` (with header `anthropic-version: 2023-06-01` and `x-api-key`) to retrieve daily/monthly input tokens, cache creation/read tokens, output tokens, and USD spend.
     - Fallback: If only a standard key or local Claude Code session logs exist (`~/.claude/`), parse local token stats or perform a lightweight rate-limit header check (`anthropic-ratelimit-tokens-remaining`, `anthropic-ratelimit-tokens-limit`).
2. **Google Gemini (Google AI Studio / Vertex):**
   - **Input:** Gemini API Key (`AIza...`).
   - **Method:**
     - Validate key & fetch active models via `GET https://generativelanguage.googleapis.com/v1beta/models?key=<API_KEY>`.
     - Track local session/daily usage logs if available (e.g., Gemini CLI / OpenCode logs in `~/.local/share/opencode/` or `~/.gemini/`) AND display configured tier limits / RPM / TPM quotas per active model (`gemini-2.5-pro`, `gemini-2.5-flash`, etc.).
3. **OpenAI:**
   - **Input:** OpenAI API / Admin Key (`sk-...`).
   - **Endpoint / Method:**
     - Query `GET https://api.openai.com/v1/organization/usage/completions` & `GET https://api.openai.com/v1/organization/costs` (using `Authorization: Bearer <KEY>`) for current billing cycle token breakdown (prompt vs. completion tokens) and USD cost.
4. **OpenRouter (Bonus / Aggregator):**
   - **Input:** OpenRouter API Key (`sk-or-...`).
   - **Endpoint / Method:**
     - Query `GET https://openrouter.ai/api/v1/auth/key` (`Authorization: Bearer <KEY>`) to display exact credit usage (`usage`), remaining limit (`limit`), and rate limits.
5. **Local Coding Agent Logs (Auto-Discovery Toggle):**
   - Optional toggle (`scan_local_logs = true`) to parse token usage from local AI coding tools (`OpenCode`, `Claude Code`) stored in `$XDG_DATA_HOME` / `~/.claude` so users without Admin Org keys still get accurate daily/monthly input & output token counts.

---

## 4. Component Specifications

### 1. `plugin.toml` (Manifest & Settings Schema)
- Set `id = "custom/ai-token-usage"`, `name = "AI Token Usage"`, `version = "1.0.0"`, `plugin_api = 47`.
- Declare three entries:
  1. `[[service]]` (`id = "service"`, `entry = "service.luau"`)
  2. `[[widget]]` (`id = "widget"`, `entry = "widget.luau"`)
  3. `[[panel]]` (`id = "panel"`, `entry = "panel.luau"`, `height = "content"`, `max_height = 600`)
- Declare `[[setting]]` entries with `label_key` pointing to `translations/en.json`:
  - `anthropic_api_key` (`type = "string"`, `secret = true`)
  - `gemini_api_key` (`type = "string"`, `secret = true`)
  - `openai_api_key` (`type = "string"`, `secret = true`)
  - `openrouter_api_key` (`type = "string"`, `secret = true`)
  - `poll_interval_sec` (`type = "int"`, default `300`, min `30`, max `3600`)
  - `scan_local_logs` (`type = "bool"`, default `true`)
  - `bar_display_mode` (`type = "select"`, options: `"total_tokens"`, `"total_cost"`, `"active_provider"`)
  - `monthly_budget_usd` (`type = "double"`, default `50.0`)

### 2. `service.luau` (Background Poller)
- Runs `update()` on the configured `poll_interval_sec` using `noctalia.setUpdateInterval(ms)`.
- Only queries providers whose API keys are non-empty (or local logs if enabled).
- Uses `noctalia.http(request, callback)` asynchronously so the Luau VM budget is never blocked.
- Normalizes all provider responses into a unified Lua table structure:
  ```lua
  {
    last_updated = os.time(),
    total_tokens_today = 0,
    total_tokens_month = 0,
    total_cost_month = 0.0,
    providers = {
      claude = { enabled = true, status = "ok", input_tokens = 0, output_tokens = 0, cache_tokens = 0, cost_usd = 0.0, limit_info = "...", error = nil },
      gemini = { enabled = true, status = "ok", input_tokens = 0, output_tokens = 0, cost_usd = 0.0, models_active = 0, error = nil },
      openai = { ... },
      openrouter = { ... }
    }
  }
  ```
- Publishes serialized JSON or structured keys to `noctalia.state.set("usage_data", ...)` and emits state updates.
- Supports `onIpc(args)` so clicking "Refresh Now" in the panel triggers an immediate re-fetch (`noctalia msg plugin custom/ai-token-usage:service all refresh`).

### 3. `widget.luau` (Bar Widget)
- Reads state from `noctalia.state`.
- Displays a clean Nerd Font / Material glyph (e.g., `brain` or `sparkles` or `cpu`) via `barWidget.setGlyph(...)`.
- Formats concise text via `barWidget.setText(...)` based on `bar_display_mode`:
  - e.g., `1.24M tok` or `$14.82` or `C: 840K | G: 400K`.
- Sets a rich multi-line hover tooltip via `barWidget.setTooltip(...)` summarizing per-provider tokens, cost, and last sync timestamp.
- `onClick()` toggles the detail panel (`noctalia.togglePanel("custom/ai-token-usage:panel")` or `noctalia.runAsync`).

### 4. `panel.luau` (Declarative UI Panel)
- Uses Noctalia's declarative `ui.*` layout controls inside `panel.render(tree)`.
- **Header:** Title ("AI Token & Cost Monitor"), Last Synced timestamp, and an interactive **Refresh** button + **Settings** shortcut button.
- **Global Summary Card:**
  - Total Monthly Tokens (Input vs. Output breakdown).
  - Total Monthly Spend (`$XX.XX` / `$Budget`) with a visual progress bar (`ui.progressBar` or `ui.fillLabel`) that shifts color (primary -> warning -> error) as spend approaches `monthly_budget_usd`.
- **Provider Cards (Dynamic List):**
  - Renders a card *only* for providers where the user has configured an API key (or has active local usage).
  - If **no API keys** are configured, displays an onboarding empty-state card instructing the user to open **Settings -> Plugins -> AI Token Usage** to add their keys.
  - Each provider card displays:
    - Provider Name & Status Badge (`Active`, `Rate Limited`, `Auth Error`).
    - Token Breakdown: `Input Tokens`, `Output Tokens`, `Cached Tokens` (if applicable).
    - Quota / Rate-Limit bar or remaining credits (especially for OpenRouter & Anthropic rate-limit headers).
    - Estimated / Actual Cost in USD.

---

## 5. Technical Constraints & Best Practices for Luau in Noctalia
1. **Directive:** Start every `.luau` file with `--!nonstrict`.
2. **Non-Blocking Execution:** Never perform synchronous blocking loops or heavy file I/O on the UI thread. Use `noctalia.http` callbacks and `noctalia.runAsync` (with argv table form) for any shell/log inspection.
3. **Frame Coalescing in Panel:** When state updates arrive while `panel.luau` is open, use `panel.setNeedsFrameTick(true)` and rebuild the `ui.*` tree inside `onFrameTick()` to stay well within Noctalia's per-call Luau CPU time budget.
4. **Error Resilience:** Gracefully handle HTTP `401 Unauthorized` (invalid API key), `403 Forbidden` (non-admin key on org billing endpoint—automatically fall back to rate-limit headers / local usage tracking without crashing), and `429 Too Many Requests`.
5. **Security:** Never log API keys via `print()` or `noctalia.notify()`. Always mark key fields with `secret = true` in `plugin.toml`.

---

## 6. Verification & Local Testing Instructions (For OpenCode)
After generating all files:
1. Validate TOML syntax in `plugin.toml` and JSON syntax in `translations/en.json`.
2. Ensure all Luau syntax is valid Luau (no Lua 5.4-only goto/bitwise incompatibilities; use standard Luau idioms).
3. Provide installation instructions at the end of implementation:
   ```bash
   # Link or copy to Noctalia local plugin directory
   mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins"
   cp -r ./ai-token-usage "${XDG_DATA_HOME:-$HOME/.local/share}/noctalia/plugins/"

   # Enable via CLI
   noctalia msg plugins enable custom/ai-token-usage
   ```