---@diagnostic disable: duplicate-set-field -- the test stubs pickers and git lookups
-- Headless UI flow test; the backend is faked so it runs without an external CLI.
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo)

local helpers = dofile(repo .. "/tests/helpers.lua")
local fake_bridge = dofile(repo .. "/tests/fake_bridge.lua").install(repo)

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/.git", "p")
vim.fn.writefile({ "one", "two" }, tmp .. "/sample.txt")
vim.fn.writefile({ "clean" }, tmp .. "/clean.txt")
fake_bridge.unstaged_files = { tmp .. "/sample.txt" }
vim.cmd("cd " .. vim.fn.fnameescape(tmp))

local faltoo = require("faltoo")
faltoo.setup()

-- Git commit message buffers should not enter review mode.
vim.cmd("edit .git/COMMIT_EDITMSG")
faltoo.on()
if vim.bo.readonly or not vim.bo.modifiable then
  error("Git commit message should stay writable")
end

vim.cmd("edit sample.txt")
faltoo.on()
if not helpers.has_global_map("n", "<leader>f") or not helpers.has_global_map("n", "<leader>a") then
  error("Faltoo global history/ask mappings were missing")
end

-- Review mode should lock normal review files.
local file_buf = vim.api.nvim_get_current_buf()
if not vim.bo[file_buf].readonly or vim.bo[file_buf].modifiable then
  error("Review mode did not make the file buffer readonly")
end

-- Refreshing from a clean file should switch to unstaged files without creating a no-name buffer.
vim.cmd("edit clean.txt")
local clean_buf = vim.api.nvim_get_current_buf()
helpers.press(clean_buf, "n", "R")
if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t") ~= "sample.txt" then
  error("Refresh did not switch back to the unstaged file")
end
if not helpers.has_map(vim.api.nvim_get_current_buf(), "n", "R") then
  error("Faltoo mappings were missing after refresh")
end
for _, buf in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[buf].buflisted and vim.api.nvim_buf_get_name(buf) == "" then
    error("Refresh created a listed no-name buffer")
  end
end

-- Outside files and unlisted plugin-style buffers should stay writable.
local outside = vim.fn.tempname()
vim.fn.writefile({ "outside" }, outside)
vim.cmd("edit " .. vim.fn.fnameescape(outside))
local outside_buf = vim.api.nvim_get_current_buf()
if vim.bo[outside_buf].readonly or not vim.bo[outside_buf].modifiable then
  error("File outside review root should stay editable")
end
if helpers.has_map(outside_buf, "n", "c") then
  error("File outside review root should not get Faltoo review mappings")
end

vim.fn.writefile({ "hidden" }, tmp .. "/hidden.txt")
vim.cmd("edit hidden.txt")
local hidden_buf = vim.api.nvim_get_current_buf()
vim.bo[hidden_buf].buflisted = false
vim.cmd("edit sample.txt")
vim.cmd("buffer " .. hidden_buf)
if vim.bo[hidden_buf].readonly or not vim.bo[hidden_buf].modifiable then
  error("Unlisted normal buffer should be restored and stay editable")
end
if helpers.has_map(hidden_buf, "n", "c") then
  error("Unlisted normal buffer should not keep Faltoo review mappings")
end

vim.cmd("edit sample.txt")
file_buf = vim.api.nvim_get_current_buf()

-- Comment modal should prepare one review comment and jump to it.
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(file_buf, "n", "c")
local comment_win = vim.api.nvim_get_current_win()
local comment_config = vim.api.nvim_win_get_config(comment_win)
if comment_config.height ~= 7 then
  error("Comment textarea height was not 7")
end
if comment_config.width > math.floor(vim.o.columns * 0.5) or comment_config.col < math.floor(vim.o.columns * 0.45) then
  error("Comment textarea was not narrow and right-aligned")
end
for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  local config = vim.api.nvim_win_get_config(win)
  if win ~= comment_win and config.relative == "editor" and comment_config.row < config.row + config.height + 2 then
    error("Comment textarea overlapped the review preview")
  end
end
local comment_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(comment_buf, 0, -1, false, { "please fix this" })
helpers.press(comment_buf, "n", "<Esc>")
if vim.api.nvim_get_current_buf() ~= comment_buf then
  error("Comment modal closed with unsaved input")
end
helpers.press(comment_buf, "i", "<CR>")
helpers.contains(faltoo.status(), "1 comment(s)")

vim.api.nvim_win_set_cursor(0, { 2, 0 })
helpers.press(file_buf, "n", "]c")
if vim.fn.line(".") ~= 1 then
  error("Next comment did not jump to the pending comment")
end
vim.api.nvim_win_set_cursor(0, { 2, 0 })
helpers.press(file_buf, "n", "[c")
if vim.fn.line(".") ~= 1 then
  error("Previous comment did not jump to the pending comment")
end

vim.cmd("Faltoo submit")
if faltoo.status():find("comment", 1, true) then
  error("Submitted comments were not cleared: " .. faltoo.status())
end

-- History should show the submitted review response.
vim.cmd("Faltoo history")
local history_buf = vim.api.nvim_get_current_buf()
helpers.contains(helpers.buffer_text(history_buf), "review answer")

-- Normal reply should ignore stale visual selection marks.
vim.fn.setpos("'<", { 0, 3, 1, 0 })
vim.fn.setpos("'>", { 0, 3, #"review answer", 0 })
helpers.press(history_buf, "n", "r")
local ask_buf = vim.api.nvim_get_current_buf()
if helpers.buffer_text(ask_buf):find("review answer", 1, true) then
  error("Normal reply reused stale history selection")
end
helpers.press(ask_buf, "n", "<Esc>")
if vim.api.nvim_get_current_buf() ~= history_buf then
  error("Ask modal did not close with empty input")
end

vim.cmd("Faltoo ask")
ask_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "draft reply" })
helpers.press(ask_buf, "n", "q")
if vim.api.nvim_get_current_buf() ~= ask_buf then
  error("Ask modal q closed with unsaved input")
end
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "" })
helpers.press(ask_buf, "n", "q")
if vim.api.nvim_get_current_buf() ~= history_buf then
  error("Ask modal did not close after clearing input")
end

-- Visual reply should seed selected text into Ask AI.
vim.api.nvim_win_set_cursor(0, { 3, 0 })
local visual_reply = vim.api.nvim_replace_termcodes("v$r", true, false, true)
vim.api.nvim_feedkeys(visual_reply, "xt", false)
local ask_config = vim.api.nvim_win_get_config(0)
if ask_config.height <= 4 then
  error("Ask textarea was not taller than 4 lines")
end
local expected_ask_col = math.floor((vim.o.columns - ask_config.width) / 2)
if ask_config.col ~= expected_ask_col then
  error("Ask textarea was not centered")
end
ask_buf = vim.api.nvim_get_current_buf()
helpers.contains(helpers.buffer_text(ask_buf), '"""')
helpers.contains(helpers.buffer_text(ask_buf), "review answer")
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "follow up" })
helpers.press(ask_buf, "i", "<CR>")
helpers.contains(faltoo.status(), "question ready")
if vim.api.nvim_get_current_buf() ~= history_buf then
  error("Ask reply did not return focus to history")
end

-- Selecting again should append another quote to the saved question.
vim.api.nvim_win_set_cursor(0, { 3, 0 })
vim.api.nvim_feedkeys(visual_reply, "xt", false)
ask_buf = vim.api.nvim_get_current_buf()
helpers.contains(helpers.buffer_text(ask_buf), 'follow up\n\n"""\nreview answer\n"""')

-- A slash in the middle of a draft should keep the cursor where it was typed.
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "follow up" })
vim.cmd("startinsert")
vim.api.nvim_win_set_cursor(0, { 1, 3 })
helpers.press(ask_buf, "i", "/")
vim.wait(50)
local slash_cursor = vim.api.nvim_win_get_cursor(0)
if helpers.buffer_text(ask_buf) ~= "fol/low up" or slash_cursor[2] ~= 4 then
  error("Slash moved the cursor: " .. helpers.buffer_text(ask_buf) .. " @ " .. slash_cursor[2])
end
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "follow up" })
helpers.press(ask_buf, "i", "<CR>")

helpers.press(history_buf, "n", "<S-CR>")
if not fake_bridge.active_stream then
  error("Ask submit did not start a stream")
end

-- Stream updates should not move the cursor while reading an older message.
helpers.press(history_buf, "n", "p")
vim.api.nvim_win_set_cursor(0, { 3, 4 })
fake_bridge.active_stream.on_event({ is_new = true, classes = "tool", text = "checking cursor" })
local older_cursor = vim.api.nvim_win_get_cursor(0)
if older_cursor[1] ~= 3 or older_cursor[2] ~= 4 then
  error("History stream moved the cursor in an older message")
end
helpers.press(history_buf, "n", "n")

-- Live stream should clip tool bullets but keep assistant answers complete.
local long_tool = "read sample.txt " .. string.rep("tool output ", 12) .. "hidden tail"
local answer_tail = string.rep("full response ", 12) .. "visible tail"
local long_answer = "assistant answer " .. answer_tail
fake_bridge.active_stream.on_event({ is_new = true, classes = "tool", text = long_tool })
vim.api.nvim_win_set_cursor(0, { 1, 2 })
fake_bridge.active_stream.on_event({ is_new = false, classes = "answer", text = "assistant answer " })
fake_bridge.active_stream.on_event({ is_new = false, classes = "answer", text = answer_tail })
local answer_cursor = vim.api.nvim_win_get_cursor(0)
if answer_cursor[1] ~= 1 or answer_cursor[2] ~= 2 then
  error("Assistant answer stream moved the history cursor")
end
local streaming_text = helpers.buffer_text(history_buf)
helpers.contains(streaming_text, "assistant · streaming")
helpers.contains(streaming_text, "- read sample.txt")
helpers.contains(streaming_text, "...")
if streaming_text:find("hidden tail", 1, true) then
  error("Tool stream was not clipped: " .. streaming_text)
end
helpers.contains(streaming_text, long_answer)

-- Empty new events should keep concise reasoning headings as separate bullets.
fake_bridge.active_stream.on_event({ is_new = true, classes = "", text = "" })
fake_bridge.active_stream.on_event({ is_new = false, classes = "thinking", text = "**First heading**" })
fake_bridge.active_stream.on_event({ is_new = true, classes = "", text = "" })
fake_bridge.active_stream.on_event({ is_new = false, classes = "thinking", text = "**Second heading**" })
streaming_text = helpers.buffer_text(history_buf)
helpers.contains(streaming_text, "- **First heading**")
helpers.contains(streaming_text, "- **Second heading**")
if streaming_text:find("%- %*%*First heading%*%*%*%*Second heading%*%*") then
  error("Reasoning headings were clubbed into one bullet: " .. streaming_text)
end

local cursor = vim.api.nvim_win_get_cursor(0)
local line_count = vim.api.nvim_buf_line_count(history_buf)
if cursor[1] ~= line_count then
  error("History did not scroll to stream end: " .. cursor[1] .. " != " .. line_count)
end

-- Completing the stream should refresh history from persisted messages.
table.insert(fake_bridge.messages, { role = "assistant", text = "assistant answer" })
fake_bridge.active_stream.on_event({ is_new = true, classes = "done", text = "Assistant response saved." })
fake_bridge.active_stream.on_done(true)
helpers.contains(helpers.buffer_text(history_buf), "assistant answer")

-- Message marks: m{a-z} marks/toggles, '{a-z} jumps, '' jumps back, M lists marks, and marks persist across reopen.
local function feed(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end
helpers.press(history_buf, "n", "p") -- move to previous message (3/4)
feed("ma")
helpers.contains(helpers.buffer_text(history_buf), "[a]")
helpers.press(history_buf, "n", "n") -- back to latest message (4/4)
feed("'a")
helpers.contains(helpers.buffer_text(history_buf), "(3/4)")
helpers.contains(helpers.buffer_text(history_buf), "[a]")
feed("''") -- jump back to latest message
helpers.contains(helpers.buffer_text(history_buf), "assistant answer")
-- Reopen history modal and verify mark persists and `M` picker jumps to it.
helpers.press(history_buf, "n", "q")
vim.cmd("Faltoo history")
history_buf = vim.api.nvim_get_current_buf()
local mark_select = vim.ui.select
vim.ui.select = function(items, opts, on_choice)
  if opts.prompt == "Faltoo marks" then
    helpers.contains(opts.format_item(items[1]), "[a]")
    on_choice(items[1])
    return
  end
  error("Unexpected picker: " .. tostring(opts.prompt))
end
helpers.press(history_buf, "n", "M")
vim.ui.select = mark_select
helpers.contains(helpers.buffer_text(history_buf), "(3/4)")
-- Setting the same mark on the same message toggles it off.
feed("ma")
if helpers.buffer_text(history_buf):find("[a]", 1, true) then
  error("Repeating ma on marked message did not clear mark a")
end
-- Set mark `b` before /reset so we can verify /reset clears workspace marks.
feed("mb")
helpers.press(history_buf, "n", "n")

-- Opening unstaged files from history should leave the modal window first.
fake_bridge.unstaged_files = { tmp .. "/sample.txt" }
helpers.press(history_buf, "n", "R")
local opened_name = vim.api.nvim_buf_get_name(0)
if vim.fn.fnamemodify(opened_name, ":t") ~= "sample.txt" then
  error("History R did not open the unstaged file: " .. opened_name)
end
if vim.api.nvim_win_get_config(0).relative ~= "" then
  error("History R opened the unstaged file inside a floating window")
end

-- With no changed files, open-unstaged should keep the user in history.
vim.cmd("Faltoo history")
history_buf = vim.api.nvim_get_current_buf()
fake_bridge.unstaged_files = {}
helpers.press(history_buf, "n", "R")
history_buf = vim.api.nvim_get_current_buf()
helpers.contains(helpers.buffer_text(history_buf), "assistant answer")

-- Selecting /reset from the slash-command picker should start a fresh session and refresh open history.
local original_select = vim.ui.select
vim.ui.select = function(items, opts, on_choice)
  if opts.prompt == "Faltoo slash command" then
    on_choice(items[1])
    return
  end
  error("Unexpected picker: " .. tostring(opts.prompt))
end
helpers.press(history_buf, "n", "r")
ask_buf = vim.api.nvim_get_current_buf()
helpers.press(ask_buf, "i", "/")
vim.ui.select = original_select
if #fake_bridge.messages ~= 0 then
  error("Slash /reset did not start a fresh session")
end
-- Reset should also clear previously set marks (M must not open a picker).
vim.ui.select = function(_, opts)
  error("Expected marks to be cleared on /reset, got picker: " .. tostring(opts and opts.prompt))
end
helpers.press(history_buf, "n", "M")
vim.ui.select = original_select

-- A file picked after `@` should land where `@` was typed, after the space.
local git = require("faltoo.git")
local repo_files, select = git.repo_files, vim.ui.select
git.repo_files = function()
  return { "sample.txt" }
end
vim.ui.select = function(items, _, on_choice)
  -- Like Telescope, focus another window so the textarea leaves insert mode.
  local picker_buf = vim.api.nvim_create_buf(false, true)
  local picker =
    vim.api.nvim_open_win(picker_buf, true, { relative = "editor", row = 0, col = 0, width = 1, height = 1 })
  vim.schedule(function()
    vim.api.nvim_win_close(picker, true)
    on_choice(items[1])
  end)
end
vim.cmd("Faltoo ask")
ask_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_feedkeys("Asee @", "xt", false)
vim.wait(100)
git.repo_files, vim.ui.select = repo_files, select
if helpers.buffer_text(ask_buf) ~= "see `sample.txt`" then
  error("File reference lost its leading space: " .. helpers.buffer_text(ask_buf))
end
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, {})
helpers.press(ask_buf, "n", "q")

-- Configured `prompts_dir` paths should surface in `/` completion (earlier dir wins, /reset not shadowed)
-- and expand `$1`, `$ARGUMENTS`, or append trailing text on submit.
local local_prompts = tmp .. "/.prompts"
local global_prompts = tmp .. "/global_prompts"
vim.fn.mkdir(local_prompts, "p")
vim.fn.mkdir(global_prompts, "p")
vim.fn.writefile({ "Local hello $1 ($2)" }, local_prompts .. "/greet.md")
vim.fn.writefile({ "Global hello $1" }, global_prompts .. "/greet.md")
vim.fn.writefile({ "Should not shadow reset" }, global_prompts .. "/reset.md")
vim.fn.writefile({ "Summarize all changes." }, global_prompts .. "/summary.md")
vim.fn.writefile({ "Review: $ARGUMENTS" }, global_prompts .. "/review.md")
faltoo.setup({ prompts_dir = { ".prompts", global_prompts, tmp .. "/missing_dir" } })

local seen_commands = {}
vim.ui.select = function(items, _, on_choice)
  for _, item in ipairs(items) do
    seen_commands[item.command] = item.preview
  end
  for _, item in ipairs(items) do
    if item.command == "/greet" then
      on_choice(item)
      return
    end
  end
  error("Saved /greet prompt missing from slash picker")
end
vim.cmd("Faltoo ask")
ask_buf = vim.api.nvim_get_current_buf()
helpers.press(ask_buf, "i", "/")
vim.ui.select = original_select
if seen_commands["/greet"] ~= "Local hello $1 ($2)" then
  error("Earlier prompts_dir did not take precedence: " .. tostring(seen_commands["/greet"]))
end
if seen_commands["/reset"] ~= "start a fresh session" then
  error("Saved reset.md shadowed built-in /reset: " .. tostring(seen_commands["/reset"]))
end
helpers.contains(helpers.buffer_text(ask_buf), "/greet")
vim.api.nvim_buf_set_lines(ask_buf, 0, -1, false, { "/greet Alice 100%" })
helpers.press(ask_buf, "i", "<CR>")
vim.cmd("Faltoo submit")
fake_bridge.active_stream.on_done(true)
if fake_bridge.messages[#fake_bridge.messages].text ~= "Local hello Alice (100%)" then
  error("Positional prompt expansion failed: " .. tostring(fake_bridge.messages[#fake_bridge.messages].text))
end

helpers.ask_submit("/summary focus on cli.lua")
fake_bridge.active_stream.on_done(true)
if fake_bridge.messages[#fake_bridge.messages].text ~= "Summarize all changes.\n\nfocus on cli.lua" then
  error("Trailing args were not appended: " .. tostring(fake_bridge.messages[#fake_bridge.messages].text))
end

helpers.ask_submit("/review fix $1 in awk")
fake_bridge.active_stream.on_done(true)
if fake_bridge.messages[#fake_bridge.messages].text ~= "Review: fix $1 in awk" then
  error("$ARGUMENTS expansion failed: " .. tostring(fake_bridge.messages[#fake_bridge.messages].text))
end

-- Non-review buffers (e.g. Oil, dashboards, empty start screens) should still allow
-- opening empty history (`<leader>f`), asking (`<leader>a`), and submitting (`<S-CR>`).
fake_bridge.messages = {}
local explorer_buf = vim.api.nvim_create_buf(false, true)
vim.bo[explorer_buf].buftype = "acwrite"
vim.api.nvim_set_current_buf(explorer_buf)
helpers.press(explorer_buf, "n", "<leader>f")
local empty_hist_buf = vim.api.nvim_get_current_buf()
helpers.contains(helpers.buffer_text(empty_hist_buf), "_No messages yet._")
helpers.press(empty_hist_buf, "n", "q")

helpers.press(explorer_buf, "n", "<leader>a")
local explorer_ask_buf = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(explorer_ask_buf, 0, -1, false, { "asked from explorer" })
helpers.press(explorer_ask_buf, "i", "<CR>")
helpers.press(explorer_buf, "n", "<S-CR>")
fake_bridge.active_stream.on_done(true)
if fake_bridge.messages[#fake_bridge.messages].text ~= "asked from explorer" then
  error("Global <S-CR> from non-review buffer did not submit question")
end
if vim.api.nvim_win_get_config(0).relative ~= "" then
  vim.cmd("close")
end

-- History modal should wrap at word boundaries even if global `wrap` was turned off.
local orig_global_wrap = vim.go.wrap
vim.go.wrap = false
vim.cmd("Faltoo history")
local wrap_win = vim.api.nvim_get_current_win()
if not vim.wo[wrap_win].wrap or not vim.wo[wrap_win].linebreak then
  error("History modal did not enable local wrap + linebreak when global wrap was false")
end
if vim.go.wrap ~= false then
  error("History modal mutated global wrap option")
end
vim.cmd("close")
vim.go.wrap = orig_global_wrap

faltoo.off()
if vim.fn.maparg("<S-CR>", "n") ~= "" then
  error("Faltoo off did not unmap global <S-CR>")
end
vim.fn.delete(tmp, "rf")
vim.cmd("qa!")
