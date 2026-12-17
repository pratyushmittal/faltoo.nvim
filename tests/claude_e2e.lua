-- Headless Claude backend test; a fake `claude` script replays stream-json output.
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo)
local helpers = dofile(repo .. "/tests/helpers.lua")

local tmp = vim.fn.tempname()
local bin = tmp .. "/bin"
local log = tmp .. "/claude.log"
local workspace = tmp .. "/workspace"
vim.fn.mkdir(bin, "p")
vim.fn.mkdir(workspace, "p")

-- Fake CLI: record args and prompt, then print the canned stream.
vim.fn.writefile({
  "#!/bin/sh",
  '{ echo "ARGS: $*"; cat; echo; } >> "' .. log .. '"',
  'cat "' .. tmp .. '/stream.jsonl"',
}, bin .. "/claude")
vim.fn.setfperm(bin .. "/claude", "rwxr-xr-x")
vim.fn.writefile({
  vim.json.encode({ type = "system", subtype = "init", model = "claude-test" }),
  vim.json.encode({ type = "stream_event", event = { delta = { type = "thinking_delta", thinking = "Plan" } } }),
  vim.json.encode({
    type = "assistant",
    message = {
      content = {
        { type = "tool_use", name = "Skill", input = { skill = "review" } },
        { type = "tool_use", name = "Edit", input = { file_path = "sample.txt" } },
      },
    },
  }),
  vim.json.encode({
    type = "user",
    message = { content = { { type = "tool_result", is_error = true, content = "No match\nmore" } } },
  }),
  vim.json.encode({ type = "stream_event", event = { delta = { type = "text_delta", text = "Fixed " } } }),
  vim.json.encode({ type = "stream_event", event = { delta = { type = "text_delta", text = "it." } } }),
  vim.json.encode({ type = "result", num_turns = 2, duration_ms = 1500, permission_denials = { {} } }),
}, tmp .. "/stream.jsonl")
vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.env.CLAUDE_CONFIG_DIR = tmp .. "/config"

-- A real git repo exercises unstaged file discovery.
vim.fn.writefile({ "one", "two" }, workspace .. "/sample.txt")
vim.system({ "git", "init", "-q", workspace }):wait()
vim.cmd("cd " .. vim.fn.fnameescape(workspace))

-- Existing session that `--continue` would resume.
local project_dir = vim.env.CLAUDE_CONFIG_DIR .. "/projects/" .. vim.fn.getcwd():gsub("[^%w]", "-")
vim.fn.mkdir(project_dir, "p")
vim.fn.writefile({
  vim.json.encode({ type = "user", message = { role = "user", content = "earlier question" } }),
  vim.json.encode({ type = "user", message = { role = "user", content = { { type = "tool_result" } } } }),
  vim.json.encode({
    type = "assistant",
    message = { role = "assistant", content = { { type = "text", text = "earlier answer" } } },
  }),
  vim.json.encode({ type = "user", message = { role = "user", content = "/code-review" } }),
  vim.json.encode({
    type = "system",
    subtype = "local_command",
    content = "<local-command-stdout>2 findings</local-command-stdout>",
  }),
}, project_dir .. "/s1.jsonl")

local faltoo = require("faltoo")
-- Claude is the default backend when `backend` is omitted.
faltoo.setup()

-- Record converted stream events; the history modal clears them when a stream ends.
local events = {}
local bridge = require("faltoo.bridge")
local stream = bridge.stream
---@diagnostic disable-next-line: duplicate-set-field
bridge.stream = function(args, input, on_event, on_done)
  stream(args, input, function(event)
    table.insert(events, event.classes .. ": " .. event.text)
    on_event(event)
  end, on_done)
end
faltoo.on()
vim.cmd("Faltoo open-unstaged")
if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t") ~= "sample.txt" then
  error("Review mode did not open the untracked file")
end

-- Submitting a review comment should continue the session with the review prompt.
local file_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(file_buf, "n", "c")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "rename this" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
helpers.wait_for_answer()
local log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(log_text, "--permission-mode bypassPermissions --continue")
helpers.contains(log_text, "## File name `sample.txt`")
helpers.contains(log_text, "### Line `1`")
helpers.contains(log_text, "Comment:\nrename this")
helpers.contains(
  table.concat(events, "\n"),
  table.concat({
    "status: Submitted message. Waiting for claude-test...",
    "thinking: Plan",
    "tool: Skill review",
    "tool: Edit sample.txt",
    "tool: Error: No match",
    "answer: Fixed ",
    "answer: it.",
    "done: Assistant response saved. · 2 turns · 1.5s · 1 permission denials",
  }, "\n")
)
if faltoo.status():find("comment", 1, true) then
  error("Submitted comments were not cleared: " .. faltoo.status())
end

-- History should show messages and local command output, skipping tool results.
vim.cmd("Faltoo history")
local history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# assistant (4/4)\n\n2 findings")
vim.cmd("close")

-- Reset should hide the old session and start the next submit without --continue.
vim.cmd("Faltoo reset")
vim.cmd("Faltoo history")
local reset_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(reset_text, "_No messages yet._")
if reset_text:find("2 findings", 1, true) then
  error("History still showed the session from before reset:\n" .. reset_text)
end
vim.cmd("close")
vim.fn.delete(log)
helpers.ask_submit("new topic")
helpers.wait_for_answer()
log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(log_text, "new topic")
if log_text:find("--continue", 1, true) then
  error("Submit after reset still used --continue")
end

helpers.contains(bridge.run({ "slash-commands" }), "/reset")

-- A hung Claude run (e.g. waiting on a background job) should stop and keep newer drafts.
local init = vim.json.encode({ type = "system", subtype = "init", model = "claude-test" })
vim.fn.writefile({ "#!/bin/sh", "echo '" .. init .. "'", "sleep 30" }, bin .. "/claude")
helpers.ask_submit("hang")
-- Claude's init marks the question as submitted, clearing it before the hang.
if not vim.wait(5000, function()
  return faltoo.status() == "Faltoo: answering"
end) then
  error("Hung run never cleared the submitted question: " .. faltoo.status())
end
vim.cmd("Faltoo ask")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "follow-up draft" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
helpers.contains(faltoo.status(), "answering")
vim.cmd("Faltoo stop")
helpers.wait_for_answer()
if faltoo.status() ~= "Faltoo: question ready" then
  error("Stop did not end the request or lost the draft: " .. faltoo.status())
end

faltoo.off()
vim.fn.delete(tmp, "rf")
vim.cmd("qa!")
