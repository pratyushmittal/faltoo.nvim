-- Antigravity CLI backend: same run/stream/prewarm/stop API as faltoo.bridge, using `agy`.
local cli = require("faltoo.cli")

-- Conversation pinned per real workspace path, taking priority over SQLite (which can lag after /reset).
-- `false` means /reset: the next submit in that workspace starts fresh without `--conversation`.
---@type table<string, string|false>
local pinned = {}

-- Most useful parameter per tool, e.g. run_command `CommandLine`, read_file `Path`.
local TOOL_KEYS = {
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
}

---@return string
local function config_dir()
  return vim.env.AGY_CONFIG_DIR or vim.fn.expand("~/.gemini/antigravity-cli")
end

-- Most recent `agy` conversation for the given real workspace path from agy's conversation index.
---@param cwd string|nil
---@return string|nil
local function latest_conversation_id(cwd)
  local db = config_dir() .. "/conversation_summaries.db"
  if not cwd or vim.fn.filereadable(db) ~= 1 then
    return nil
  end
  if vim.fn.executable("sqlite3") ~= 1 then
    vim.notify_once(
      "sqlite3 not found in PATH; Antigravity history and conversation resume disabled",
      vim.log.levels.WARN
    )
    return nil
  end

  -- No `-readonly`: it cannot open this WAL database while agy is not running (no -shm file).
  -- `-init /dev/null` skips ~/.sqliterc so stdout stays plain JSON; `.timeout` avoids transient WAL lock errors.
  -- The IDE (`antigravity`) shares this index, but the CLI keeps transcripts only for its own.
  local query = "SELECT conversation_id, workspace_uris FROM conversation_summaries "
    .. "WHERE app_data_dir = 'antigravity-cli' ORDER BY last_modified_time DESC;"
  local result = vim
    .system({ "sqlite3", "-init", "/dev/null", "-cmd", ".timeout 1000", "-json", db, query }, { text = true })
    :wait()
  -- sqlite3 prints nothing when no rows match.
  local ok, rows = pcall(vim.json.decode, result.stdout or "")
  if not ok or type(rows) ~= "table" then
    return nil
  end

  -- Workspaces are file URIs; compare real paths so /tmp and /private/tmp match.
  for _, row in ipairs(rows) do
    local uris_ok, uris = pcall(vim.json.decode, row.workspace_uris)
    for _, uri in ipairs(uris_ok and type(uris) == "table" and uris or {}) do
      local fname_ok, fname = pcall(vim.uri_to_fname, uri)
      if fname_ok and vim.uv.fs_realpath(fname) == cwd then
        return row.conversation_id
      end
    end
  end
  return nil
end

---@return string|nil
local function active_conversation_id()
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  if not cwd then
    return nil
  end
  if pinned[cwd] ~= nil then
    return pinned[cwd] or nil
  end
  return latest_conversation_id(cwd)
end

---@return string|nil
local function session_path()
  local id = active_conversation_id()
  if not id then
    return nil
  end
  local logs_dir = config_dir() .. "/brain/" .. id .. "/.system_generated/logs/"
  -- Prefer transcript_full.jsonl so long responses are not cut off with `<truncated N bytes>`.
  for _, name in ipairs({ "transcript_full.jsonl", "transcript.jsonl" }) do
    if vim.fn.filereadable(logs_dir .. name) == 1 then
      return logs_dir .. name
    end
  end
  return nil
end

-- Readable user/assistant messages from the transcript; tool and system records are skipped.
---@return table[]
local function messages()
  local roles = { USER_INPUT = "user", PLANNER_RESPONSE = "assistant" }
  local items = {}
  for _, entry in ipairs(cli.read_jsonl(session_path())) do
    local role = roles[entry.type]
    if role and type(entry.content) == "string" then
      local text = entry.content
      if role == "user" then
        -- agy wraps the typed text in <USER_REQUEST> and appends metadata like the local time.
        text = text:match("<USER_REQUEST>(.-)</USER_REQUEST>") or text
      end
      text = vim.trim(text)
      if text ~= "" then
        table.insert(items, { role = role, text = text })
      end
    end
  end
  return items
end

-- Convert one decoded `agy --output-format stream-json` line into Faltoo stream events.
---@param msg table
---@param on_event fun(event: table)
---@param stream_state { workspace: string, tools?: table<integer, { finished?: boolean }> }
local function handle_line(msg, on_event, stream_state)
  local step = msg.step_update or {}
  local info = step.tool_info or {}
  if msg.event == "init" then
    -- The conversation now exists, so later submits and history use it directly.
    -- Without an id, unpin and fall back to the SQLite lookup.
    local cwd = vim.uv.fs_realpath(stream_state.workspace)
    if cwd then
      pinned[cwd] = msg.conversation_id ~= "" and msg.conversation_id or nil
    end
    on_event(cli.submitted_event(tostring((msg.init or {}).model or "Antigravity")))
  elseif step.step_type == "agent_response" and type(step.text_delta) == "string" then
    on_event({ is_new = false, classes = "answer", text = step.text_delta })
  elseif step.step_type == "tool" then
    stream_state.tools = stream_state.tools or {}
    local seen = stream_state.tools[step.step_index]
    if not seen then
      -- Each tool step streams ACTIVE and then DONE or ERROR; show the call once.
      seen = {}
      stream_state.tools[step.step_index] = seen
      local name = tostring(step.tool_name or info.name or "tool")
      on_event({ is_new = true, classes = "tool", text = name .. " " .. cli.tool_detail(info.parameters, TOOL_KEYS) })
    end
    if not seen.finished and info.error then
      -- Failed and permission-denied tools end in ERROR with a message.
      seen.finished = true
      local err = tostring(info.error.message or info.error.type or "Tool failed"):match("[^\r\n]*")
      on_event({ is_new = true, classes = "tool", text = "Error: " .. err })
    elseif not seen.finished and type(info.output) == "string" and step.state == "DONE" then
      -- Every tool output starts with timestamps; the summary line (e.g. exit code) comes after them.
      seen.finished = true
      local output = info.output:gsub("^Created At: [^\n]*\n", ""):gsub("^Completed At: [^\n]*\n", "")
      local first_line = vim.trim(output):match("[^\r\n]*")
      if first_line and first_line ~= "" then
        on_event({ is_new = true, classes = "tool", text = "↳ " .. first_line })
      end
    end
  elseif msg.event == "result" then
    local result = msg.result or {}
    local summary = result.status == "SUCCESS" and "Assistant response saved."
      or tostring(result.error or result.status or "Request failed.")
    local turns, seconds = result.num_turns or 0, result.duration_seconds or 0
    on_event(cli.done_event(summary, turns, seconds, #(result.denied_actions or {})))
  end
end

return cli.new({
  label = "Antigravity",
  session_path = session_path,
  messages = messages,
  reset = function()
    local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
    if cwd then
      pinned[cwd] = false
    end
  end,
  build_cmd = function(permission_mode)
    local cmd = { "agy", "--input-format", "stream-json", "--output-format", "stream-json" }
    -- agy has no `--mode` that skips all prompts, only this flag.
    vim.list_extend(cmd, permission_mode and { "--mode", permission_mode } or { "--dangerously-skip-permissions" })
    local id = active_conversation_id()
    if id then
      vim.list_extend(cmd, { "--conversation", id })
    end
    return cmd
  end,
  format_stdin = function(prompt)
    -- One stream-json user message; closing stdin ends the run after this turn.
    return vim.json.encode({ event = "user", message = { content = prompt } }) .. "\n"
  end,
  handle_line = handle_line,
})
