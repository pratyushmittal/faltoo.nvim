-- Headless Codex CLI (`codex exec`) backend test; a fake `codex` script replays `--json` output.
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo)
local helpers = dofile(repo .. "/tests/helpers.lua")

local tmp = vim.fn.tempname()
local bin = tmp .. "/bin"
local log = tmp .. "/codex.log"
local workspace = tmp .. "/workspace"
local codex_home = tmp .. "/codex-home"
vim.fn.mkdir(bin, "p")
vim.fn.mkdir(workspace, "p")
vim.fn.mkdir(codex_home, "p")

-- Fake CLI: record args and stdin prompt, then replay the canned JSONL stream.
-- Uses stream_new.jsonl when invoked without `resume` (i.e. after /reset).
vim.fn.writefile({
  "#!/bin/sh",
  '{ echo "ARGS: $*"; cat; echo; } >> "' .. log .. '"',
  'case " $* " in',
  '  *" resume "*) cat "' .. tmp .. '/stream.jsonl" ;;',
  '  *) cat "' .. tmp .. '/stream_new.jsonl" ;;',
  "esac",
}, bin .. "/codex")
vim.fn.setfperm(bin .. "/codex", "rwxr-xr-x")

vim.fn.writefile({
  vim.json.encode({ type = "thread.started", thread_id = "thread-existing" }),
  vim.json.encode({ type = "turn.started" }),
  vim.json.encode({ type = "item.completed", item = { id = "item_0", type = "reasoning", text = "Checking file" } }),
  vim.json.encode({
    type = "item.started",
    item = { id = "item_1", type = "command_execution", command = "echo hi", status = "in_progress" },
  }),
  vim.json.encode({
    type = "item.completed",
    item = {
      id = "item_1",
      type = "command_execution",
      command = "echo hi",
      aggregated_output = "hi\n",
      exit_code = 0,
      status = "completed",
    },
  }),
  vim.json.encode({
    type = "item.completed",
    item = {
      id = "item_2",
      type = "command_execution",
      command = "false",
      aggregated_output = "command failed\nmore",
      exit_code = 1,
      status = "failed",
    },
  }),
  vim.json.encode({
    type = "item.completed",
    item = {
      id = "item_3",
      type = "file_change",
      changes = { { path = "sample.txt", kind = "update" } },
      status = "completed",
    },
  }),
  vim.json.encode({ type = "item.completed", item = { id = "item_4", type = "agent_message", text = "Fixed it." } }),
  vim.json.encode({ type = "turn.completed", usage = { input_tokens = 100, output_tokens = 20 } }),
}, tmp .. "/stream.jsonl")

vim.fn.writefile({
  vim.json.encode({ type = "thread.started", thread_id = "thread-new" }),
  vim.json.encode({ type = "turn.started" }),
  vim.json.encode({ type = "item.completed", item = { id = "item_0", type = "agent_message", text = "Fresh answer." } }),
  vim.json.encode({ type = "turn.completed", usage = { input_tokens = 50, output_tokens = 10 } }),
}, tmp .. "/stream_new.jsonl")

vim.env.PATH = bin .. ":" .. vim.env.PATH
vim.env.CODEX_HOME = codex_home

-- A real git repo exercises unstaged file discovery.
vim.fn.writefile({ "one", "two" }, workspace .. "/sample.txt")
vim.system({ "git", "init", "-q", workspace }):wait()
vim.cmd("cd " .. vim.fn.fnameescape(workspace))

local real_workspace = vim.uv.fs_realpath(workspace)
local sessions_dir = codex_home .. "/sessions/2026/12/09"
vim.fn.mkdir(sessions_dir, "p")
local existing_rollout = sessions_dir .. "/rollout-2026-12-09T10-00-00-thread-existing.jsonl"
vim.fn.writefile({
  vim.json.encode({
    type = "response_item",
    payload = { type = "message", role = "user", content = { { type = "input_text", text = "<environment_context>" } } },
  }),
  vim.json.encode({
    type = "event_msg",
    payload = {
      type = "item_completed",
      item = { type = "UserMessage", content = { { type = "text", text = "earlier question" } } },
    },
  }),
  vim.json.encode({
    type = "event_msg",
    payload = { type = "item_completed", item = { type = "CommandExecution", command = "ls" } },
  }),
  vim.json.encode({
    type = "event_msg",
    payload = {
      type = "item_completed",
      item = { type = "AgentMessage", content = { { type = "Text", text = "earlier answer" } } },
    },
  }),
}, existing_rollout)

-- Seed rollout for the post-reset thread (not inserted into SQLite to verify the glob fallback).
local new_rollout = sessions_dir .. "/rollout-2026-12-09T11-00-00-thread-new.jsonl"
vim.fn.writefile({
  vim.json.encode({
    type = "event_msg",
    payload = {
      type = "item_completed",
      item = { type = "UserMessage", content = { { type = "text", text = "new topic" } } },
    },
  }),
  vim.json.encode({
    type = "event_msg",
    payload = {
      type = "item_completed",
      item = { type = "AgentMessage", content = { { type = "Text", text = "fresh answer from thread-new" } } },
    },
  }),
}, new_rollout)

-- Older state_4.sqlite should be ignored in favor of state_5.sqlite.
vim.fn.writefile({}, codex_home .. "/state_4.sqlite")
local db = codex_home .. "/state_5.sqlite"
local create_sql = table.concat({
  "PRAGMA journal_mode=WAL;",
  "CREATE TABLE threads (",
  "  id TEXT PRIMARY KEY,",
  "  rollout_path TEXT NOT NULL,",
  "  cwd TEXT NOT NULL,",
  "  source TEXT NOT NULL,",
  "  archived INTEGER NOT NULL DEFAULT 0,",
  "  updated_at INTEGER NOT NULL",
  ");",
  -- Archived, subagent, missing-file, and other-workspace rows must all be skipped.
  "INSERT INTO threads VALUES ('t-archived', '" .. existing_rollout .. "', '" .. real_workspace .. "', 'cli', 1, 500);",
  "INSERT INTO threads VALUES ('t-subagent', '"
    .. existing_rollout
    .. "', '"
    .. real_workspace
    .. '\', \'{"subagent":"review"}\', 0, 400);',
  "INSERT INTO threads VALUES ('t-missing', '"
    .. sessions_dir
    .. "/missing.jsonl', '"
    .. real_workspace
    .. "', 'exec', 0, 300);",
  "INSERT INTO threads VALUES ('t-other', '" .. existing_rollout .. "', '/other/project', 'cli', 0, 200);",
  "INSERT INTO threads VALUES ('thread-existing', '"
    .. existing_rollout
    .. "', '"
    .. real_workspace
    .. "', 'cli', 0, 100);",
}, "\n")
local db_res = vim.system({ "sqlite3", db, create_sql }, { text = true }):wait()
if db_res.code ~= 0 then
  error("Failed to create test state_5.sqlite: " .. tostring(db_res.stderr))
end
vim.fn.delete(db .. "-wal")
vim.fn.delete(db .. "-shm")

local faltoo = require("faltoo")
faltoo.setup({ backend = "codex" })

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

-- Submitting a review comment should resume thread-existing with bypass permissions by default.
local file_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(file_buf, "n", "c")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "rename this" })
helpers.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
vim.cmd("Faltoo submit")
helpers.wait_for_answer()
local log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(
  log_text,
  "exec --json --skip-git-repo-check --dangerously-bypass-approvals-and-sandbox resume thread-existing -"
)
helpers.contains(log_text, "## File name `sample.txt`")
helpers.contains(log_text, "### Line `1`")
helpers.contains(log_text, "Comment:\nrename this")
helpers.contains(
  table.concat(events, "\n"),
  table.concat({
    "status: Submitted message. Waiting for Codex...",
    "thinking: Checking file",
    "tool: command echo hi",
    "tool: ↳ hi",
    "tool: Error: command failed",
    "tool: file_change update sample.txt",
    "answer: Fixed it.",
    "done: Assistant response saved. · 1 turns · ",
  }, "\n")
)
if faltoo.status():find("comment", 1, true) then
  error("Submitted comments were not cleared: " .. faltoo.status())
end

-- History should read rollout JSONL messages and skip environment context / tool items.
vim.cmd("Faltoo history")
local history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# assistant (2/2)\n\nearlier answer")
helpers.press(vim.api.nvim_get_current_buf(), "n", "p")
history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# user (1/2)\n\nearlier question")
vim.cmd("close")

-- Reset should hide the old session, survive activity in another workspace,
-- start without `resume`, pin thread-new from thread.started, and jump to it.
local history_modal = require("faltoo.modals.history")
vim.cmd("Faltoo reset")
local other_workspace = tmp .. "/other"
vim.fn.mkdir(other_workspace, "p")
vim.cmd("cd " .. vim.fn.fnameescape(other_workspace))
vim.cmd("Faltoo reset")
vim.cmd("cd " .. vim.fn.fnameescape(workspace))
vim.cmd("Faltoo history")
local reset_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(reset_text, "_No messages yet._")
if reset_text:find("earlier question", 1, true) then
  error("History still showed the session from before reset:\n" .. reset_text)
end
vim.cmd("close")
vim.fn.delete(log)
helpers.ask_submit("new topic")
vim.cmd("Faltoo history")
helpers.wait_for_answer()
history_text = helpers.buffer_text(vim.api.nvim_get_current_buf())
helpers.contains(history_text, "# assistant (2/2)\n\nfresh answer from thread-new")
vim.cmd("close")
log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(log_text, "new topic")
if log_text:find(" resume ", 1, true) then
  error("Submit after reset still used resume")
end

-- Next submit resumes thread-new pinned from thread.started, and slash-commands lists /reset.
helpers.contains(bridge.run({ "slash-commands" }), "/reset")
vim.fn.delete(log)
helpers.ask_submit("follow up")
helpers.wait_for_answer()
log_text = table.concat(vim.fn.readfile(log), "\n")
helpers.contains(log_text, "resume thread-new -")
helpers.contains(log_text, "follow up")

-- Explicit permission_mode keeps the active codex backend and passes `--sandbox <mode>`;
-- re-running setup without permission_mode resets to default.
faltoo.setup({ permission_mode = "workspace-write" })
vim.fn.delete(log)
helpers.ask_submit("mode check")
helpers.wait_for_answer()
helpers.contains(table.concat(vim.fn.readfile(log), "\n"), "--sandbox workspace-write")

faltoo.setup({ backend = "codex" })
vim.fn.delete(log)
helpers.ask_submit("default mode check")
helpers.wait_for_answer()
helpers.contains(table.concat(vim.fn.readfile(log), "\n"), "--dangerously-bypass-approvals-and-sandbox")

-- A hung codex run should stop and keep newer drafts.
local started = vim.json.encode({ type = "thread.started", thread_id = "thread-new" })
vim.fn.writefile({ "#!/bin/sh", "echo '" .. started .. "'", "sleep 30" }, bin .. "/codex")
helpers.ask_submit("hang")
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
