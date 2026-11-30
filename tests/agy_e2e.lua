-- Headless Antigravity CLI (`agy`) backend test; a fake `agy` script replays stream-json output.
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo)
local helpers = dofile(repo .. "/tests/helpers.lua")

local tmp = vim.fn.tempname()
local bin = tmp .. "/bin"
local log = tmp .. "/agy.log"
local workspace = tmp .. "/workspace"
local agy_config = tmp .. "/agy-config"
vim.fn.mkdir(bin, "p")
vim.fn.mkdir(workspace, "p")
vim.fn.mkdir(agy_config, "p")

-- Fake CLI: record args and stdin JSON payload, then print the canned stream.
vim.fn.writefile({
  "#!/bin/sh",
  '{ echo "ARGS: $*"; cat; echo; } >> "' .. log .. '"',
  'cat "' .. tmp .. '/stream.jsonl"',
}, bin .. "/agy")
vim.fn.setfperm(bin .. "/agy", "rwxr-xr-x")
vim.fn.writefile({
  vim.json.encode({
    event = "init",
    conversation_id = "conv-existing",
    init = { cwd = workspace, model = "gemini-test", permission_mode = "always-proceed" },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = { conversation_id = "conv-existing", step_index = 0, state = "DONE", step_type = "user_input" },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = {
      conversation_id = "conv-existing",
      step_index = 1,
      state = "ACTIVE",
      step_type = "tool",
      tool_name = "run_command",
      tool_info = { name = "run_command", parameters = { CommandLine = "echo hi" } },
    },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = {
      conversation_id = "conv-existing",
      step_index = 1,
      state = "DONE",
      step_type = "tool",
      tool_name = "run_command",
      tool_info = {
        name = "run_command",
        parameters = { CommandLine = "echo hi" },
        output = "Created At: 2026-11-30T14:58:39+05:30\nCompleted At: 2026-11-30T14:58:40+05:30\n"
          .. "Command exited with code 0.\n\nCommand output:\nhi\r\n",
      },
    },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = {
      conversation_id = "conv-existing",
      step_index = 2,
      state = "ERROR",
      step_type = "tool",
      tool_name = "edit_file",
      tool_info = {
        name = "edit_file",
        parameters = { Path = "sample.txt" },
        error = { type = "not_found", message = "No match\nmore" },
      },
    },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = {
      conversation_id = "conv-existing",
      step_index = 3,
      state = "ACTIVE",
      step_type = "agent_response",
      text_delta = "Fixed ",
    },
  }),
  vim.json.encode({
    event = "step_update",
    step_update = {
      conversation_id = "conv-existing",
      step_index = 3,
      state = "DONE",
      step_type = "agent_response",
      text_delta = "it.",
    },
  }),
  vim.json.encode({
    event = "result",
    result = {
      conversation_id = "conv-existing",
      status = "SUCCESS",
      response = "Fixed it.",
      num_turns = 2,
      duration_seconds = 1.5,
      denied_actions = { { action = "command", display_name = "Bash" } },
    },
  }),
}, tmp .. "/stream.jsonl")
vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.env.AGY_CONFIG_DIR = agy_config

-- A real git repo exercises unstaged file discovery without the Python bridge.
vim.fn.writefile({ "one", "two" }, workspace .. "/sample.txt")
vim.system({ "git", "init", "-q", workspace }):wait()
vim.cmd("cd " .. vim.fn.fnameescape(workspace))

-- Seed conversation_summaries.db and transcript.jsonl for this workspace.
local db = agy_config .. "/conversation_summaries.db"
-- agy keeps this DB in WAL mode; with no writer open there is no -shm file.
local create_sql = table.concat({
  "PRAGMA journal_mode=WAL;",
  "CREATE TABLE conversation_summaries (",
  "  conversation_id TEXT PRIMARY KEY,",
  "  last_modified_time DATETIME NOT NULL,",
  "  workspace_uris TEXT NOT NULL,",
  "  app_data_dir TEXT NOT NULL",
  ");",
  "INSERT INTO conversation_summaries VALUES (",
  "  'conv-other', '2026-11-30 12:00:00+00:00', '[\"file:///other/project\"]', 'antigravity-cli'",
  ");",
  "INSERT INTO conversation_summaries VALUES (",
  "  'conv-existing', '2026-11-30 10:00:00+00:00', '[\"file://" .. workspace .. "\"]', 'antigravity-cli'",
  ");",
}, "\n")
local db_res = vim.system({ "sqlite3", db, create_sql }, { text = true }):wait()
if db_res.code ~= 0 then
  error("Failed to create test conversation_summaries.db: " .. tostring(db_res.stderr))
end
-- macOS sqlite3 keeps these after close; agy removes them on exit.
vim.fn.delete(db .. "-wal")
vim.fn.delete(db .. "-shm")

local transcript_dir = agy_config .. "/brain/conv-existing/.system_generated/logs"
vim.fn.mkdir(transcript_dir, "p")
vim.fn.writefile({
  vim.json.encode({ step_index = 3, type = "PLANNER_RESPONSE", content = "truncated <truncated 99 bytes>" }),
}, transcript_dir .. "/transcript.jsonl")
vim.fn.writefile({
  vim.json.encode({
    step_index = 0,
    type = "USER_INPUT",
    content = "<USER_REQUEST>\nearlier question\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>",
  }),
  vim.json.encode({ step_index = 1, type = "GENERIC", content = "Command exited with code 0." }),
  vim.json.encode({ step_index = 2, type = "SYSTEM_MESSAGE", content = "system notice" }),
  vim.json.encode({
    step_index = 3,
    type = "PLANNER_RESPONSE",
    content = "earlier answer in [`sample.txt`](file:///tmp/sample.txt#L1-L2)",
    thinking = "thought",
  }),
}, transcript_dir .. "/transcript_full.jsonl")

local faltoo = require("faltoo")
faltoo.setup({ backend = "agy" })

-- A repeated setup (e.g. re-sourced config) must keep saved prompts on the Python bridge.
faltoo.setup({ backend = "agy" })
if require("faltoo.agy").faltoobot_run == require("faltoo.bridge").run then
  error("Repeated setup pointed saved prompts back at the Antigravity backend")
end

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

local function wait_for_answer()
  vim.wait(5000, function()
    return not faltoo.status():find("answering", 1, true)
  end)
end

-- Submitting a review comment should resume the workspace conversation with full permissions by default.
local file_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(file_buf, "n", "c")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "rename this" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
wait_for_answer()
local log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(
  log_text,
  "--input-format stream-json --output-format stream-json --dangerously-skip-permissions --conversation conv-existing"
)
helpers.contains(log_text, "## File name `sample.txt`")
helpers.contains(log_text, "### Line `1-1`")
helpers.contains(log_text, "Comment:\\nrename this")
helpers.contains(
  table.concat(events, "\n"),
  table.concat({
    "status: Submitted message. Waiting for gemini-test...",
    "tool: run_command echo hi",
    "tool: ↳ Command exited with code 0.",
    "tool: edit_file sample.txt",
    "tool: Error: No match",
    "answer: Fixed ",
    "answer: it.",
    "done: Assistant response saved. · 2 turns · 1.5s · 1 permission denials",
  }, "\n")
)
if faltoo.status():find("comment", 1, true) then
  error("Submitted comments were not cleared: " .. faltoo.status())
end

-- History should read transcript_full.jsonl, strip file:// links, and skip tool/system entries.
vim.cmd("Faltoo history")
local history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# assistant (2/2)\n\nearlier answer in `sample.txt`")
if history_text:find("file://", 1, true) then
  error("History did not strip file:// link:\n" .. history_text)
end
helpers.press(vim.api.nvim_get_current_buf(), "n", "p")
history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# user (1/2)\n\nearlier question")
vim.cmd("close")

-- Reset should hide the old session, start without --conversation, and jump to latest reply when done.
vim.cmd("Faltoo reset")
vim.cmd("Faltoo history")
if require("faltoo.modals.history").is_open() then
  error("History still showed the session from before reset")
end
vim.fn.delete(log)
vim.cmd("Faltoo ask")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "new topic" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
vim.cmd("Faltoo history")
wait_for_answer()
history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# assistant (2/2)\n\nearlier answer in `sample.txt`")
vim.cmd("close")
log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(log_text, "new topic")
if log_text:find("--conversation", 1, true) then
  error("Submit after reset still used --conversation")
end

-- With faltoobot installed, its saved prompts are listed and expanded before submit.
vim.fn.writefile({ "#!/bin/sh" }, bin .. "/faltoobot")
vim.fn.setfperm(bin .. "/faltoobot", "rwxr-xr-x")
require("faltoo.agy").faltoobot_run = function(args)
  if args[1] == "slash-commands" then
    return vim.json.encode({ commands = { { command = "/greet", preview = "Say hello to $1" } } })
  end
  return "Say hello to " .. args[2]:match("^/greet (.*)")
end
helpers.contains(bridge.run({ "slash-commands" }), "/greet")
vim.fn.delete(log)
vim.cmd("Faltoo ask")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "/greet Bob" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
wait_for_answer()
helpers.contains(table.concat(vim.fn.readfile(log), "\n"), "Say hello to Bob")

-- Explicit permission_mode should pass `--mode <mode>` instead of `--dangerously-skip-permissions`.
faltoo.setup({ backend = "agy", permission_mode = "accept-edits" })
vim.fn.delete(log)
vim.cmd("Faltoo ask")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "mode check" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
wait_for_answer()
helpers.contains(table.concat(vim.fn.readfile(log), "\n"), "--mode accept-edits")

-- A hung agy run should stop and keep newer drafts.
local init = vim.json.encode({ event = "init", conversation_id = "conv-existing", init = { model = "gemini-test" } })
vim.fn.writefile({ "#!/bin/sh", "echo '" .. init .. "'", "sleep 30" }, bin .. "/agy")
vim.cmd("Faltoo ask")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "hang" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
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
wait_for_answer()
if faltoo.status() ~= "Faltoo: question ready" then
  error("Stop did not end the request or lost the draft: " .. faltoo.status())
end

faltoo.off()
vim.fn.delete(tmp, "rf")
vim.cmd("qa!")
