-- Active backend dispatcher: routes run/json/stream/stop to the selected `faltoo.<name>` module.
local M = {}

local active_backend = "claude"

-- Route bridge calls to a `faltoo.<name>` backend module (e.g. `claude`, `agy`, or `codex`).
---@param name? string defaults to the currently active backend (`claude` initially)
---@param permission_mode? string backend permission mode; nil skips all permission prompts
function M.use(name, permission_mode)
  active_backend = name or active_backend
  local backend = require("faltoo." .. active_backend)
  -- Always assign so re-running setup without the option goes back to the default.
  backend.permission_mode = permission_mode
  M.run, M.stream, M.stop = backend.run, backend.stream, backend.stop
end

-- Default to Claude Code lazily so requiring `faltoo.bridge` avoids a require cycle
-- (claude -> cli -> comments -> modals/history -> bridge).
---@param args string[]
---@return string|nil
function M.run(args)
  M.use("claude")
  return M.run(args)
end

---@param args string[]
---@param input string
---@param on_event fun(event: table)
---@param on_done fun(ok: boolean)
function M.stream(args, input, on_event, on_done)
  M.use("claude")
  return M.stream(args, input, on_event, on_done)
end

function M.stop()
  M.use("claude")
  return M.stop()
end

-- Run a backend command and return one table field from its JSON output.
---@param args string[]
---@param field string
---@return table|nil
function M.json(args, field)
  local output = M.run(args)
  if not output then
    -- M.run already reported the backend error.
    return nil
  end

  local ok, payload = pcall(vim.json.decode, output)
  if ok and type(payload) == "table" and payload.error then
    -- Expected failures, like running outside git, are reported as JSON.
    vim.notify(tostring(payload.error), vim.log.levels.WARN)
    return nil
  end
  if not ok or type(payload) ~= "table" or type(payload[field]) ~= "table" then
    -- Bad backend output would break callers that iterate this field.
    vim.notify("Faltoo " .. args[1] .. " output was invalid", vim.log.levels.ERROR)
    return nil
  end
  return payload[field]
end

return M
