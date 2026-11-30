-- Antigravity CLI backend: same run/stream/prewarm/stop API as faltoo.bridge, using `agy`.
local M = {}

local comments_api = require("faltoo.comments")

-- After /reset the next submit starts a new conversation instead of passing `--conversation`.
local is_fresh = false

---@type integer|nil
local job = nil -- Running `agy` process, kept so :Faltoo stop can kill it.

-- No one can approve tool calls in headless mode, so by default agy may run anything.
M.permission_mode = "bypassPermissions"

---@return string
local function config_dir()
  return vim.env.AGY_CONFIG_DIR or vim.fn.expand("~/.gemini/antigravity-cli")
end

-- Most recent `agy` conversation for the current directory, read from agy's conversation index.
---@return string|nil
local function latest_conversation_id()
  local db = config_dir() .. "/conversation_summaries.db"
  if is_fresh or vim.fn.filereadable(db) ~= 1 or vim.fn.executable("sqlite3") ~= 1 then
    -- After /reset the new conversation does not exist until the next submit creates it.
    return nil
  end

  -- No `-readonly`: it cannot open this WAL database while agy is not running (no -shm file).
  -- `-init /dev/null` skips ~/.sqliterc so the output stays plain JSON.
  -- The IDE (`antigravity`) shares this index, but the CLI keeps transcripts only for its own.
  local query = "SELECT conversation_id, workspace_uris FROM conversation_summaries "
    .. "WHERE app_data_dir = 'antigravity-cli' ORDER BY last_modified_time DESC;"
  local result = vim.system({ "sqlite3", "-init", "/dev/null", "-json", db, query }, { text = true }):wait()
  -- sqlite3 prints nothing when no rows match.
  local ok, rows = pcall(vim.json.decode, result.stdout or "")

  -- Workspaces are file URIs; compare real paths so /tmp and /private/tmp match.
  local realpath = (vim.uv or vim.loop).fs_realpath
  local cwd = realpath(vim.fn.getcwd())
  for _, row in ipairs(ok and rows or {}) do
    for _, uri in ipairs(vim.json.decode(row.workspace_uris)) do
      if realpath(vim.uri_to_fname(uri)) == cwd then
        return row.conversation_id
      end
    end
  end
  return nil
end

---@return string|nil
local function session_path()
  local id = latest_conversation_id()
  if not id then
    return nil
  end
  local logs_dir = config_dir() .. "/brain/" .. id .. "/.system_generated/logs"
  -- Prefer transcript_full.jsonl so long responses are not cut off with `<truncated N bytes>`.
  local full = logs_dir .. "/transcript_full.jsonl"
  if vim.fn.filereadable(full) == 1 then
    return full
  end
  local compact = logs_dir .. "/transcript.jsonl"
  return vim.fn.filereadable(compact) == 1 and compact or nil
end

-- Strip `file://` markdown links (`[label](file://...)` -> `label`) that clutter Neovim's plain-text modal.
---@param text string
---@return string
local function strip_file_links(text)
  return (text:gsub("%[([^%[%]]+)%]%(file://[^%)]+%)", "%1"))
end

-- Readable user/assistant messages from the transcript; tool and system records are skipped.
---@return table[]
local function messages()
  local path = session_path()
  local roles = { USER_INPUT = "user", PLANNER_RESPONSE = "assistant" }
  local items = {}
  for _, line in ipairs(path and vim.fn.readfile(path) or {}) do
    local ok, entry = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
    entry = ok and type(entry) == "table" and entry or {}
    local content = type(entry.content) == "string" and entry.content or ""
    -- agy wraps the typed text in <USER_REQUEST> and appends metadata like the local time.
    local text = vim.trim(content:match("<USER_REQUEST>(.-)</USER_REQUEST>") or content)
    if entry.type == "PLANNER_RESPONSE" then
      text = strip_file_links(text)
    end
    if roles[entry.type] and text ~= "" then
      table.insert(items, { role = roles[entry.type], text = text })
    end
  end
  return vim.list_slice(items, math.max(1, #items - 99))
end

---@param input? table
---@return string
local function tool_detail(input)
  input = input or {}
  -- Most useful parameter per tool, e.g. run_command `CommandLine`, read_file `Path`.
  for _, key in ipairs({
    "CommandLine",
    "Path",
    "TargetFile",
    "AbsolutePath",
    "DirectoryPath",
    "SearchPath",
    "Query",
    "Url",
    "Description",
    "Prompt",
    "command",
    "file_path",
    "query",
    "url",
  }) do
    if type(input[key]) == "string" then
      return input[key]
    end
  end
  -- Other tools still show their raw parameters; history clips long lines.
  return next(input) and vim.json.encode(input) or ""
end

-- Convert one `agy --output-format stream-json` line into Faltoo stream events.
---@param line string
---@param announced table<integer, boolean> tool steps already shown
---@param on_event fun(event: table)
local function handle_line(line, announced, on_event)
  local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(msg) ~= "table" then
    -- Blank chunks between lines are not part of the protocol.
    return
  end

  local step = msg.step_update or {}
  local info = step.tool_info or {}
  if msg.event == "init" then
    -- The conversation now exists, so later submits can resume it.
    is_fresh = false
    local text = "Submitted message. Waiting for " .. tostring(msg.init.model or "Antigravity") .. "..."
    on_event({ is_new = true, classes = "status", text = text })
  elseif step.step_type == "agent_response" and step.text_delta then
    on_event({ is_new = false, classes = "answer", text = strip_file_links(step.text_delta) })
  elseif step.step_type == "tool" then
    if not announced[step.step_index] then
      -- Each tool step streams ACTIVE and then DONE or ERROR; show the call once.
      announced[step.step_index] = true
      on_event({ is_new = true, classes = "tool", text = step.tool_name .. " " .. tool_detail(info.parameters) })
    end
    if info.error then
      -- Failed and permission-denied tools end in ERROR with a message.
      on_event({ is_new = true, classes = "tool", text = ("Error: " .. tostring(info.error.message)):match("[^\r\n]*") })
    elseif info.output then
      -- Every tool output starts with timestamps; the summary line (e.g. exit code) comes after them.
      local output = info.output:gsub("^Created At: [^\n]*\n", ""):gsub("^Completed At: [^\n]*\n", "")
      on_event({ is_new = true, classes = "tool", text = "↳ " .. vim.trim(output):match("[^\r\n]*") })
    end
  elseif msg.event == "result" then
    local result = msg.result
    local summary = result.status == "SUCCESS" and "Assistant response saved."
      or tostring(result.error or result.status)
    local text = ("%s · %d turns · %.1fs"):format(summary, result.num_turns or 0, result.duration_seconds or 0)
    if #(result.denied_actions or {}) > 0 then
      -- Stricter modes deny tools without asking in headless mode.
      text = text .. " · " .. #result.denied_actions .. " permission denials"
    end
    on_event({ is_new = true, classes = "done", text = text })
  end
end

-- FaltooBot Python bridge `run`, set by bridge.use_cli(), for saved prompts.
---@type fun(args: string[]): string|nil
M.faltoobot_run = nil

---@param args string[]
---@return string|nil
local function faltoobot(args)
  if not M.faltoobot_run or vim.fn.executable("faltoobot") ~= 1 then
    -- Saved prompts are optional; the Antigravity backend works without faltoobot.
    return nil
  end
  return M.faltoobot_run(args)
end

---@param args string[]
---@return string|nil
function M.run(args)
  local command = args[1]
  if command == "messages" then
    return vim.json.encode({ messages = messages() })
  end
  if command == "messages-path" then
    return session_path() or ""
  end
  if command == "reset" then
    is_fresh = true
    return "Started a fresh Antigravity session."
  end
  if command == "slash-commands" then
    local commands = { { command = "/reset", preview = "start a fresh session" } }
    local ok, saved = pcall(vim.json.decode, faltoobot({ "slash-commands", "--saved-only" }) or "{}")
    vim.list_extend(commands, ok and saved.commands or {})
    return vim.json.encode({ commands = commands })
  end
  vim.notify("Faltoo Antigravity backend does not support " .. tostring(command), vim.log.levels.ERROR)
  return nil
end

-- Each submit starts its own CLI process, so there is nothing to warm up.
function M.prewarm() end

-- Kill the running `agy` process and its tool processes; on_exit then reports failure.
function M.stop()
  if job then
    -- Nil when the last process already exited.
    vim.fn.jobstop(job)
  end
end

---@param args string[] `append-review` or `append-message`
---@param input string JSON payload with workspace and comments or text
---@param on_event fun(event: table)
---@param on_done fun(ok: boolean)
function M.stream(args, input, on_event, on_done)
  if vim.fn.executable("agy") ~= 1 then
    vim.notify("agy command not found in PATH", vim.log.levels.ERROR)
    on_done(false)
    return
  end

  local payload = vim.json.decode(input)
  local prompt = args[1] == "append-review" and comments_api.review_prompt(payload.comments) or payload.text
  if vim.startswith(prompt, "/") then
    -- Expand FaltooBot saved prompts; other commands pass through for agy to handle.
    prompt = faltoobot({ "expand-slash-command", prompt }) or prompt
  end
  local cmd = { "agy", "--input-format", "stream-json", "--output-format", "stream-json" }
  if M.permission_mode == "bypassPermissions" then
    -- Same default name as the Claude backend; agy has no `--mode` for it.
    table.insert(cmd, "--dangerously-skip-permissions")
  else
    vim.list_extend(cmd, { "--mode", M.permission_mode })
  end
  local id = latest_conversation_id()
  if id then
    vim.list_extend(cmd, { "--conversation", id })
  end

  local announced, pending, stderr = {}, "", {}
  job = vim.fn.jobstart(cmd, {
    cwd = payload.workspace,
    on_stdout = function(_, data)
      -- Job output arrives in chunks; keep the unfinished last line for the next chunk.
      data[1] = pending .. data[1]
      pending = table.remove(data)
      for _, line in ipairs(data) do
        handle_line(line, announced, on_event)
      end
    end,
    on_stderr = function(_, data)
      vim.list_extend(stderr, data)
    end,
    on_exit = function(_, code)
      job = nil
      local message = vim.trim(table.concat(stderr, "\n"))
      if code ~= 0 and message ~= "" then
        vim.notify(message, vim.log.levels.ERROR)
      end
      on_done(code == 0)
    end,
  })
  -- One stream-json user message; closing stdin ends the run after this turn.
  vim.fn.chansend(job, vim.json.encode({ event = "user", message = { content = prompt } }) .. "\n")
  vim.fn.chanclose(job, "stdin")
end

return M
