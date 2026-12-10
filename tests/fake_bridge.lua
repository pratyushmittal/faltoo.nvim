---@diagnostic disable: duplicate-set-field -- the fake intentionally overrides bridge functions
local M = {}

function M.install(repo)
  local state = {
    messages = {},
    active_stream = nil,
    unstaged_files = {},
  }

  -- The test workspace is not a real git repo, so unstaged files come from state.
  require("faltoo.git").unstaged_files = function()
    return state.unstaged_files
  end

  -- Replace backend calls so the UI E2E flow stays fast and deterministic.
  local bridge = require("faltoo.bridge")
  bridge.run = function(args)
    if args[1] == "messages" then
      return vim.json.encode({ messages = state.messages })
    end
    if args[1] == "slash-commands" then
      return vim.json.encode({
        commands = { { command = "/reset", preview = "start a fresh session" } },
      })
    end
    if args[1] == "reset" then
      state.messages = {}
      return "Started a fresh Faltoo session."
    end
    if args[1] == "messages-path" then
      return repo .. "/session.jsonl"
    end
    return ""
  end

  bridge.stream = function(args, input, on_event, on_done)
    local payload = vim.json.decode(input or "{}")

    if args[1] == "append-review" then
      table.insert(state.messages, { role = "user", text = "review comment" })
      table.insert(state.messages, { role = "assistant", text = "review answer" })
      on_event({ is_new = true, classes = "status", text = "Submitted 1 review comment(s). Waiting for assistant..." })
      on_event({ is_new = true, classes = "answer", text = "review answer" })
      on_event({ is_new = true, classes = "done", text = "Assistant response saved." })
      on_done(true)
      return
    end

    table.insert(state.messages, { role = "user", text = tostring(payload.text or "") })
    state.active_stream = {
      on_event = on_event,
      on_done = on_done,
    }
    on_event({ is_new = true, classes = "status", text = "Submitted message. Waiting for assistant..." })
  end

  bridge.stop = function()
    local stream = state.active_stream
    if stream then
      state.active_stream = nil
      stream.on_done(false)
    end
  end

  return state
end

return M
