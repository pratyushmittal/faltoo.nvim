-- Codex CLI backend: same run/stream/stop API as faltoo.bridge, using `codex exec`.
local cli = require("faltoo.cli")

-- Thread pinned per real workspace path, taking priority over SQLite (which can lag after /reset).
-- `false` means /reset: the next submit in that workspace starts fresh without `resume`.
---@type table<string, string|false>
local pinned = {}

-- Most useful parameter per MCP tool call.
local TOOL_KEYS = { "command", "path", "file_path", "url", "query", "pattern", "description", "prompt" }

---@return string
local function config_dir()
  return vim.env.CODEX_HOME or vim.fn.expand("~/.codex")
end

-- Pick the highest-versioned Codex state SQLite DB (e.g. `state_5.sqlite`).
---@return string|nil
local function state_db()
  local files = vim.fn.glob(config_dir() .. "/state_*.sqlite", false, true)
  table.sort(files, function(a, b)
    local va = tonumber(a:match("state_(%d+)%.sqlite$")) or 0
    local vb = tonumber(b:match("state_(%d+)%.sqlite$")) or 0
    return va > vb
  end)
  return files[1]
end

-- Query active non-subagent Codex threads ordered by most recently updated.
---@return table[]
local function query_threads()
  local query = "SELECT id, rollout_path, cwd FROM threads "
    .. "WHERE archived = 0 AND source NOT LIKE '{\"subagent\":%' ORDER BY updated_at DESC;"
  return cli.sqlite_json(state_db(), query, "Codex")
end

-- Most recent Codex thread (`{ id, rollout_path }`) for the given real workspace path.
---@param cwd string|nil
---@return { id: string, rollout_path: string }|nil
local function latest_thread(cwd)
  if not cwd then
    return nil
  end
  for _, row in ipairs(query_threads()) do
    if type(row.cwd) == "string" and vim.uv.fs_realpath(row.cwd) == cwd then
      if type(row.rollout_path) == "string" and vim.fn.filereadable(row.rollout_path) == 1 then
        return { id = row.id, rollout_path = row.rollout_path }
      end
    end
  end
  return nil
end

---@return string|nil
local function active_thread_id()
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  if not cwd then
    return nil
  end
  if pinned[cwd] ~= nil then
    return pinned[cwd] or nil
  end
  local thread = latest_thread(cwd)
  return thread and thread.id or nil
end

---@return string|nil
local function session_path()
  local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
  if not cwd then
    return nil
  end
  local id = pinned[cwd]
  if id == false then
    return nil
  end
  if id == nil then
    local thread = latest_thread(cwd)
    return thread and thread.rollout_path or nil
  end
  for _, row in ipairs(query_threads()) do
    if row.id == id and type(row.rollout_path) == "string" and vim.fn.filereadable(row.rollout_path) == 1 then
      return row.rollout_path
    end
  end
  -- Fallback for a brand-new thread before SQLite reflects it.
  local files = vim.fn.glob(config_dir() .. "/sessions/**/*-" .. id .. ".jsonl", false, true)
  return files[1]
end

---@param content table[]|nil
---@return string
local function content_text(content)
  local parts = {}
  for _, block in ipairs(type(content) == "table" and content or {}) do
    if type(block) == "table" and type(block.text) == "string" then
      table.insert(parts, block.text)
    end
  end
  return vim.trim(table.concat(parts, "\n"))
end

-- Readable user/assistant messages from the rollout JSONL; tool calls and system records are skipped.
---@return table[]
local function messages()
  local roles = { UserMessage = "user", AgentMessage = "assistant" }
  local items = {}
  for _, entry in ipairs(cli.read_jsonl(session_path())) do
    local payload = entry.type == "event_msg" and type(entry.payload) == "table" and entry.payload or nil
    local item = payload and payload.type == "item_completed" and type(payload.item) == "table" and payload.item or nil
    local role = item and roles[item.type] or nil
    if item and role then
      local text = content_text(item.content)
      if text ~= "" then
        table.insert(items, { role = role, text = text })
      end
    end
  end
  return items
end

---@param stream_state table
---@param on_event fun(event: table)
local function mark_submitted(stream_state, on_event)
  if stream_state.submitted then
    return
  end
  stream_state.submitted = true
  stream_state.started_at = vim.uv.hrtime()
  on_event(cli.submitted_event("Codex"))
end

---@param stream_state { started_at?: integer }
---@return number
local function elapsed_seconds(stream_state)
  return stream_state.started_at and (vim.uv.hrtime() - stream_state.started_at) / 1e9 or 0
end

---@param changes table[]|nil
---@return string
local function format_file_changes(changes)
  local parts = {}
  for _, change in ipairs(type(changes) == "table" and changes or {}) do
    if type(change) == "table" and type(change.path) == "string" then
      local prefix = type(change.kind) == "string" and (change.kind .. " ") or ""
      table.insert(parts, prefix .. change.path)
    end
  end
  return table.concat(parts, ", ")
end

-- Convert one decoded `codex exec --json` line into Faltoo stream events.
---@param msg table
---@param on_event fun(event: table)
---@param stream_state { workspace: string, submitted?: boolean, started_at?: integer, turns?: integer }
local function handle_line(msg, on_event, stream_state)
  local item = type(msg.item) == "table" and msg.item or {}
  if msg.type == "thread.started" then
    local cwd = vim.uv.fs_realpath(stream_state.workspace)
    if cwd then
      pinned[cwd] = msg.thread_id ~= "" and msg.thread_id or nil
    end
    mark_submitted(stream_state, on_event)
  elseif msg.type == "turn.started" then
    stream_state.turns = (stream_state.turns or 0) + 1
    mark_submitted(stream_state, on_event)
  elseif msg.type == "item.started" then
    if item.type == "command_execution" then
      on_event({ is_new = true, classes = "tool", text = "command " .. tostring(item.command or "") })
    elseif item.type == "mcp_tool_call" then
      local name = tostring(item.tool or item.server or "mcp")
      on_event({ is_new = true, classes = "tool", text = name .. " " .. cli.tool_detail(item.arguments, TOOL_KEYS) })
    elseif item.type == "web_search" then
      on_event({ is_new = true, classes = "tool", text = "web_search " .. tostring(item.query or "") })
    end
  elseif msg.type == "item.completed" then
    if item.type == "agent_message" and type(item.text) == "string" then
      on_event({ is_new = true, classes = "answer", text = item.text })
    elseif item.type == "reasoning" and type(item.text) == "string" then
      on_event({ is_new = true, classes = "thinking", text = item.text })
    elseif item.type == "command_execution" then
      local output = type(item.aggregated_output) == "string" and vim.trim(item.aggregated_output) or ""
      local first_line = output:match("[^\r\n]*") or ""
      if item.status == "failed" or (type(item.exit_code) == "number" and item.exit_code ~= 0) then
        local detail = first_line ~= "" and first_line or ("exit code " .. tostring(item.exit_code))
        on_event({ is_new = true, classes = "tool", text = "Error: " .. detail })
      elseif first_line ~= "" then
        on_event({ is_new = true, classes = "tool", text = "↳ " .. first_line })
      end
    elseif item.type == "file_change" then
      local detail = format_file_changes(item.changes)
      if detail ~= "" then
        on_event({ is_new = true, classes = "tool", text = "file_change " .. detail })
      end
    elseif item.type == "mcp_tool_call" and item.error then
      local err = type(item.error) == "table" and (item.error.message or item.error.type) or item.error
      on_event({ is_new = true, classes = "tool", text = "Error: " .. tostring(err):match("[^\r\n]*") })
    elseif item.type == "error" then
      on_event({
        is_new = true,
        classes = "tool",
        text = "Error: " .. tostring(item.message or "Error"):match("[^\r\n]*"),
      })
    end
  elseif msg.type == "turn.completed" then
    on_event(cli.done_event("Assistant response saved.", stream_state.turns or 1, elapsed_seconds(stream_state), 0))
  elseif msg.type == "turn.failed" or msg.type == "error" then
    local err = type(msg.error) == "table" and msg.error.message or msg.error or msg.message or "Turn failed."
    on_event(cli.done_event(tostring(err), stream_state.turns or 0, elapsed_seconds(stream_state), 0))
  end
end

return cli.new({
  label = "Codex",
  session_path = session_path,
  messages = messages,
  reset = function()
    local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
    if cwd then
      pinned[cwd] = false
    end
  end,
  build_cmd = function(permission_mode)
    local cmd = { "codex", "exec", "--json", "--skip-git-repo-check" }
    if permission_mode then
      vim.list_extend(cmd, { "--sandbox", permission_mode })
    else
      table.insert(cmd, "--dangerously-bypass-approvals-and-sandbox")
    end
    local id = active_thread_id()
    if id then
      vim.list_extend(cmd, { "resume", id })
    end
    -- Read the prompt from stdin so multiline text and review comments pass without shell escaping.
    table.insert(cmd, "-")
    return cmd
  end,
  handle_line = handle_line,
})
