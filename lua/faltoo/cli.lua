-- Shared factory for CLI-based agent backends (`faltoo.claude`, `faltoo.agy`).
--
-- ## What this module does
-- Faltoo talks to backends through the `faltoo.bridge` interface (`run`, `stream`,
-- `prewarm`, `stop`). While the default `faltoobot` backend uses a long-lived Python
-- server, CLI backends spawn a one-shot headless process per submit.
--
-- `cli.new(spec)` builds that bridge-compatible module so each CLI backend only has to
-- describe its own command, session/history lookup, and stream-JSON parser. Everything
-- shared lives here:
--   - `run()` commands: `messages` (capped at 100), `messages-path`, `reset`, and `slash-commands`
--   - Optional FaltooBot saved-prompt discovery and `/command` expansion via `faltoobot_run`
--   - Formatting review comments (`comments.review_prompt`) vs Ask AI messages
--   - Spawning (`jobstart`), stdin delivery, stopping (`:Faltoo stop`), stderr reporting,
--     and chunk-safe newline buffering + JSON decoding of stdout lines
--   - Helpers for backends: `cli.decode`, `cli.read_jsonl`, `cli.tool_detail`,
--     `cli.submitted_event`, `cli.done_event`
--
-- ## Adding a new CLI backend
-- 1. Create `lua/faltoo/<name>.lua` returning `require("faltoo.cli").new({ ... })`:
--
--      local cli = require("faltoo.cli")
--      return cli.new({
--        label = "MyCLI",                          -- shown in notifications/errors
--        session_path = function() ... end,        -- current session file (for :Faltoo tree)
--        messages = function() ... end,            -- `{ role = "user"|"assistant", text = "..." }` list,
--                                                  -- e.g. built from `cli.read_jsonl(session_path())`
--        reset = function() ... end,               -- make the next submit start a fresh session
--        build_cmd = function(mode) ... end,       -- argv for `jobstart`; `cmd[1]` must be on $PATH.
--                                                  -- `mode` is nil by default: skip all permission prompts
--        format_stdin = function(prompt) ... end,  -- optional; defaults to the raw prompt
--        handle_line = function(msg, on_event, state) ... end, -- one decoded stdout JSON line
--      })
--
-- 2. In `handle_line`, emit Faltoo stream events via `on_event({ is_new, classes, text })`.
--    `state` is a fresh `{ workspace = ... }` table per submit for any per-run bookkeeping.
--      - `cli.submitted_event(model)`: status starting with "Submitted"; clears pending comments/drafts
--      - `classes = "answer"` / `"thinking"` / `"tool"` stream into the live history modal
--      - `cli.done_event(summary, turns, seconds, denials)`: final completion status and notification
--
-- 3. Use it with `require("faltoo").setup({ backend = "<name>" })`; setup loads `faltoo.<name>`
--    through `bridge.use_cli(name, opts.permission_mode)`.
local M = {}

local comments_api = require("faltoo.comments")

---@class FaltooCliSpec
---@field label string
---@field session_path fun(): string|nil
---@field messages fun(): table[]
---@field reset fun()
---@field build_cmd fun(permission_mode: string|nil): string[]
---@field format_stdin? fun(prompt: string): string
---@field handle_line fun(msg: table, on_event: fun(event: table), stream_state: table)

---@class FaltooCliBackend
---@field spec FaltooCliSpec
---@field permission_mode? string backend CLI mode; nil (default) skips prompts, since no one can approve headless
---@field job? integer running CLI process, kept so :Faltoo stop can kill it
---@field faltoobot_run? fun(args: string[]): string|nil Python bridge `run`, set by bridge.use_cli(), for saved prompts
---@field run fun(args: string[]): string|nil
---@field prewarm fun()
---@field stop fun()
---@field stream fun(args: string[], input: string, on_event: fun(event: table), on_done: fun(ok: boolean))

-- ## Helpers for backends

-- Decode one JSON line; nil for blank or malformed lines.
---@param line string
---@return table|nil
function M.decode(line)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  return ok and type(msg) == "table" and msg or nil
end

-- Decoded JSON objects from a JSONL file, skipping blank or malformed lines.
---@param path string|nil
---@return table[]
function M.read_jsonl(path)
  -- `Iter:map` drops nil results, so undecodable lines leave no holes.
  return vim.iter(path and vim.fn.readfile(path) or {}):map(M.decode):totable()
end

-- Most useful string argument of a tool call, by priority of `keys`.
---@param input? table
---@param keys string[]
---@return string
function M.tool_detail(input, keys)
  input = type(input) == "table" and input or {}
  for _, key in ipairs(keys) do
    if type(input[key]) == "string" then
      return input[key]
    end
  end
  -- Other tools (e.g. MCP) still show their raw input; history clips long lines.
  return next(input) and vim.json.encode(input) or ""
end

---@param model string
---@return table
function M.submitted_event(model)
  return { is_new = true, classes = "status", text = "Submitted message. Waiting for " .. model .. "..." }
end

---@param summary string
---@param turns integer
---@param seconds number
---@param denials integer
---@return table
function M.done_event(summary, turns, seconds, denials)
  local text = ("%s · %d turns · %.1fs"):format(summary, turns, seconds)
  if denials > 0 then
    -- Stricter permission modes deny tools without asking in headless mode.
    text = text .. " · " .. denials .. " permission denials"
  end
  return { is_new = true, classes = "done", text = text }
end

-- ## Bridge implementation

---@param backend FaltooCliBackend
---@param args string[]
---@return string|nil
local function faltoobot(backend, args)
  if not backend.faltoobot_run or vim.fn.executable("faltoobot") ~= 1 then
    -- Saved prompts are optional; CLI backends work without faltoobot.
    return nil
  end
  return backend.faltoobot_run(args)
end

-- Synchronous bridge commands: history, session path, reset, and slash-command listing.
---@param backend FaltooCliBackend
---@param args string[]
---@return string|nil
local function run(backend, args)
  local spec, command = backend.spec, args[1]
  if command == "messages" then
    -- Same cap as history's `--limit 100`.
    local items = spec.messages()
    return vim.json.encode({ messages = vim.list_slice(items, math.max(1, #items - 99)) })
  end
  if command == "messages-path" then
    return spec.session_path() or ""
  end
  if command == "reset" then
    spec.reset()
    return "Started a fresh " .. spec.label .. " session."
  end
  if command == "slash-commands" then
    local commands = { { command = "/reset", preview = "start a fresh session" } }
    local ok, saved = pcall(vim.json.decode, faltoobot(backend, { "slash-commands", "--saved-only" }) or "{}")
    vim.list_extend(commands, ok and type(saved) == "table" and saved.commands or {})
    return vim.json.encode({ commands = commands })
  end
  vim.notify("Faltoo " .. spec.label .. " backend does not support " .. tostring(command), vim.log.levels.ERROR)
  return nil
end

-- Kill the running CLI process and its tool processes; on_exit then reports failure.
---@param backend FaltooCliBackend
local function stop(backend)
  if backend.job then
    -- Nil when the last process already exited.
    vim.fn.jobstop(backend.job)
  end
end

-- Prompt text for the CLI: review comments or the Ask AI message, with saved prompts expanded.
---@param backend FaltooCliBackend
---@param args string[]
---@param payload table
---@return string
local function build_prompt(backend, args, payload)
  local prompt = args[1] == "append-review" and comments_api.review_prompt(payload.comments) or payload.text
  if vim.startswith(prompt, "/") then
    -- Expand FaltooBot saved prompts; other commands pass through for the CLI to handle.
    return faltoobot(backend, { "expand-slash-command", prompt }) or prompt
  end
  return prompt
end

-- Decode one stdout line and hand it to the backend parser.
---@param spec FaltooCliSpec
---@param line string
---@param on_event fun(event: table)
---@param stream_state table
local function handle_line(spec, line, on_event, stream_state)
  local msg = M.decode(line)
  if msg then
    -- Blank chunks between lines are not part of the protocol.
    spec.handle_line(msg, on_event, stream_state)
  end
end

-- Run one submit as a headless CLI process, streaming its stdout events.
---@param backend FaltooCliBackend
---@param args string[] `append-review` or `append-message`
---@param input string JSON payload with workspace and comments or text
---@param on_event fun(event: table)
---@param on_done fun(ok: boolean)
local function stream(backend, args, input, on_event, on_done)
  local spec = backend.spec
  local cmd = spec.build_cmd(backend.permission_mode)
  local payload = vim.json.decode(input)
  local prompt = build_prompt(backend, args, payload)
  -- Per-run state for the parser, e.g. agy's seen tool steps.
  local stream_state = { workspace = payload.workspace }
  local pending, stderr = "", {}

  local started, job = pcall(vim.fn.jobstart, cmd, {
    cwd = payload.workspace,
    on_stdout = function(_, data)
      -- Job output arrives in chunks; keep the unfinished last line for the next chunk.
      data[1] = pending .. data[1]
      pending = table.remove(data)
      for _, line in ipairs(data) do
        handle_line(spec, line, on_event, stream_state)
      end
    end,
    on_stderr = function(_, data)
      vim.list_extend(stderr, data)
    end,
    on_exit = function(_, code)
      backend.job = nil
      -- Flush a final JSON line that was not terminated with a newline.
      handle_line(spec, pending, on_event, stream_state)
      local message = vim.trim(table.concat(stderr, "\n"))
      if code ~= 0 and message ~= "" then
        vim.notify(message, vim.log.levels.ERROR)
      end
      on_done(code == 0)
    end,
  })
  if not started then
    -- jobstart raises (E475/E903) instead of returning <= 0 when the CLI is not on PATH, the
    -- workspace dir is gone, or exec fails; without on_done Faltoo would stay stuck "answering".
    vim.notify(tostring(job), vim.log.levels.ERROR)
    on_done(false)
    return
  end

  backend.job = job
  vim.fn.chansend(backend.job, spec.format_stdin and spec.format_stdin(prompt) or prompt)
  vim.fn.chanclose(backend.job, "stdin")
end

-- ## Factory

-- Bridge-compatible backend; its functions forward to the standalone ones above.
---@param spec FaltooCliSpec
---@return FaltooCliBackend
function M.new(spec)
  ---@type FaltooCliBackend
  local backend
  backend = {
    spec = spec,
    -- Each submit starts its own CLI process, so there is nothing to warm up.
    prewarm = function() end,
    run = function(args)
      return run(backend, args)
    end,
    stop = function()
      stop(backend)
    end,
    stream = function(args, input, on_event, on_done)
      stream(backend, args, input, on_event, on_done)
    end,
  }
  return backend
end

return M
