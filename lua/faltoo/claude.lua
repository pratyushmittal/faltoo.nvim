-- Claude Code backend: same run/stream/prewarm/stop API as faltoo.bridge, using `claude -p`.
local cli = require("faltoo.cli")

-- After /reset the next submit starts a new conversation instead of `--continue`.
local is_fresh = false

-- Most useful input field per tool, e.g. Skill `skill`, Read `file_path`, WebFetch `url`.
local TOOL_KEYS = { "skill", "file_path", "command", "url", "query", "pattern", "description", "prompt" }

-- Claude stores sessions per working directory with non-alphanumerics replaced by `-`.
---@return string|nil
local function session_path()
  if is_fresh then
    -- The reset session does not exist until the next submit creates it.
    return nil
  end
  local config_dir = vim.env.CLAUDE_CONFIG_DIR or vim.fn.expand("~/.claude")
  local project_dir = config_dir .. "/projects/" .. vim.fn.getcwd():gsub("[^%w]", "-")
  local files = vim.fn.glob(project_dir .. "/*.jsonl", false, true)
  -- `--continue` resumes the most recently used session, so show the newest file.
  table.sort(files, function(a, b)
    return vim.fn.getftime(a) > vim.fn.getftime(b)
  end)
  return files[1]
end

---@param content string|table[]|nil
---@return string
local function content_text(content)
  if type(content) == "string" then
    return content
  end
  local parts = {}
  for _, block in ipairs(content or {}) do
    if block.type == "text" then
      table.insert(parts, block.text)
    end
  end
  return table.concat(parts, "\n")
end

-- Readable user/assistant messages from the session JSONL; tool calls are skipped.
---@return table[]
local function messages()
  local items = {}
  for _, entry in ipairs(cli.read_jsonl(session_path())) do
    local message = not entry.isMeta and entry.message or {}
    if entry.subtype == "local_command" then
      -- Commands like /code-review save their output as a tagged system entry, not a message.
      local output = tostring(entry.content or ""):gsub("</?local%-command%-%a+>", "")
      message = { role = "assistant", content = vim.trim(output) }
    end
    local text = content_text(message.content)
    if text ~= "" then
      table.insert(items, { role = message.role, text = text })
    end
  end
  return items
end

-- Convert one decoded stream-json line into Faltoo stream events.
---@param msg table
---@param on_event fun(event: table)
local function handle_line(msg, on_event)
  local delta = msg.event and msg.event.delta or {}
  if msg.type == "system" and msg.subtype == "init" then
    -- The session now exists, so later submits can `--continue` it.
    is_fresh = false
    on_event(cli.submitted_event(tostring(msg.model or "Claude")))
  elseif msg.type == "system" and msg.subtype == "status" then
    on_event({ is_new = true, classes = "status", text = "Claude: " .. tostring(msg.status) })
  elseif delta.type == "text_delta" then
    on_event({ is_new = false, classes = "answer", text = delta.text })
  elseif delta.type == "thinking_delta" then
    on_event({ is_new = false, classes = "thinking", text = delta.thinking })
  elseif
    msg.type == "rate_limit_event"
    and type(msg.rate_limit_info) == "table"
    and msg.rate_limit_info.status ~= "allowed"
  then
    -- Normal events say "allowed"; anything else means the usage limit is near or hit.
    on_event({ is_new = true, classes = "rate_limit", text = "Rate limit: " .. tostring(msg.rate_limit_info.status) })
  elseif type(msg.message) == "table" and type(msg.message.content) == "table" then
    -- Assistant messages carry tool calls; user messages carry their results.
    for _, block in ipairs(msg.message.content) do
      if block.type == "tool_use" then
        on_event({
          is_new = true,
          classes = "tool",
          text = block.name .. " " .. cli.tool_detail(block.input, TOOL_KEYS),
        })
      elseif block.type == "tool_result" then
        local first_line = content_text(block.content):match("[^\n]*")
        on_event({ is_new = true, classes = "tool", text = (block.is_error and "Error: " or "↳ ") .. first_line })
      end
    end
  elseif msg.type == "result" then
    -- Error results like `error_max_turns` carry no result text, only a subtype.
    local summary = msg.is_error and tostring(msg.result or msg.subtype) or "Assistant response saved."
    local seconds = (msg.duration_ms or 0) / 1000
    on_event(cli.done_event(summary, msg.num_turns or 0, seconds, #(msg.permission_denials or {})))
  end
end

return cli.new({
  label = "Claude",
  session_path = session_path,
  messages = messages,
  reset = function()
    is_fresh = true
  end,
  build_cmd = function(permission_mode)
    local cmd = { "claude", "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages" }
    vim.list_extend(cmd, { "--permission-mode", permission_mode or "bypassPermissions" })
    if not is_fresh then
      table.insert(cmd, "--continue")
    end
    return cmd
  end,
  handle_line = handle_line,
})
