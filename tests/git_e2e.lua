-- Headless E2E test for built-in review-mode git diff rendering, navigation, and staging.
local repo = vim.fn.getcwd()
vim.opt.runtimepath:prepend(repo)
local helpers = dofile(repo .. "/tests/helpers.lua")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function git(args)
  local cmd = { "git", "-C", tmp }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then
    error("git " .. table.concat(args, " ") .. " failed: " .. tostring(res.stderr))
  end
  return res.stdout or ""
end

git({ "init", "-q" })
git({ "config", "user.email", "test@example.com" })
git({ "config", "user.name", "Test" })

-- Commit a tracked file with several lines so we can exercise add, modify, delete, and partial staging.
vim.fn.writefile({
  "alpha",
  "local value = old_fn(x)",
  "gamma",
  "delete_me",
  "omega",
}, tmp .. "/tracked.lua")
git({ "add", "tracked.lua" })
git({ "commit", "-q", "-m", "initial" })

-- Make unstaged edits: modify line 2, delete line 4, add two lines at the end.
vim.fn.writefile({
  "alpha",
  "local value = new_fn(x)",
  "gamma",
  "omega",
  "added_one",
  "added_two",
}, tmp .. "/tracked.lua")

-- Also add an untracked file.
vim.fn.writefile({ "first", "second" }, tmp .. "/untracked.txt")

vim.cmd("cd " .. vim.fn.fnameescape(tmp))
local faltoo = require("faltoo")
faltoo.setup()
faltoo.on()

vim.cmd("edit tracked.lua")
local buf = vim.api.nvim_get_current_buf()

local ns_signs = vim.api.nvim_get_namespaces()["faltoo_git_signs"]
local ns_inline = vim.api.nvim_get_namespaces()["faltoo_git_inline"]
local function sign_marks()
  return vim.api.nvim_buf_get_extmarks(buf, ns_signs, 0, -1, { details = true })
end
local function inline_marks()
  return vim.api.nvim_buf_get_extmarks(buf, ns_inline, 0, -1, { details = true })
end

-- Unstaged signs and line highlights should appear automatically in review mode,
-- without `sign_text` extmarks spanning an extra `end_row` below the hunk.
local marks = sign_marks()
local sign_count = 0
for _, mark in ipairs(marks) do
  local details = mark[4] or {}
  if details.sign_text then
    sign_count = sign_count + 1
    if details.end_row and details.end_row ~= mark[2] then
      error("sign_text extmark spanned extra row: " .. vim.inspect(mark))
    end
  end
end
if sign_count ~= 4 then
  error("Expected exactly 4 unstaged diff signs (1 mod + 1 del + 2 add), got " .. sign_count)
end

-- `]e` and `[e` should navigate across unstaged hunks (lines 2, 3 [delete anchor], 5) and echo `Hunk X of Y`.
local echoed = {}
local orig_echo = vim.api.nvim_echo
vim.api.nvim_echo = function(chunks, history, opts)
  echoed[#echoed + 1] = chunks[1] and chunks[1][1] or ""
  return orig_echo(chunks, history, opts)
end
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(buf, "n", "]e")
if vim.fn.line(".") ~= 2 or echoed[#echoed] ~= "Hunk 1 of 3" then
  error(
    "]e did not jump to modified line 2 / echo Hunk 1 of 3, got line="
      .. vim.fn.line(".")
      .. " msg="
      .. tostring(echoed[#echoed])
  )
end
helpers.press(buf, "n", "]e")
if vim.fn.line(".") ~= 3 or echoed[#echoed] ~= "Hunk 2 of 3" then
  error(
    "]e did not jump to delete-anchor line 3 / echo Hunk 2 of 3, got line="
      .. vim.fn.line(".")
      .. " msg="
      .. tostring(echoed[#echoed])
  )
end
helpers.press(buf, "n", "]e")
if vim.fn.line(".") ~= 5 or echoed[#echoed] ~= "Hunk 3 of 3" then
  error(
    "]e did not jump to added hunk at line 5 / echo Hunk 3 of 3, got line="
      .. vim.fn.line(".")
      .. " msg="
      .. tostring(echoed[#echoed])
  )
end
helpers.press(buf, "n", "[e")
if vim.fn.line(".") ~= 3 or echoed[#echoed] ~= "Hunk 2 of 3" then
  error(
    "[e did not jump back to line 3 / echo Hunk 2 of 3, got line="
      .. vim.fn.line(".")
      .. " msg="
      .. tostring(echoed[#echoed])
  )
end
vim.api.nvim_echo = orig_echo

-- `m` should render modified lines as separate virtual deleted lines with word highlights
-- (`FaltooDiffWordDelete` / `FaltooDiffWordAdd`) and pure deletions as `FaltooDiffDeleteLine`.
helpers.press(buf, "n", "m")
local imarks = inline_marks()
local has_word_del, has_word_add, has_deleted_line = false, false, false
for _, mark in ipairs(imarks) do
  local row, details = mark[2], mark[4] or {}
  if details.virt_text_pos == "inline" then
    error("Word diff should render on separate lines, not inline virt_text")
  end
  if row == 1 and details.virt_lines then
    for _, chunk in ipairs(details.virt_lines[1] or {}) do
      if chunk[1] == "old_fn" and chunk[2] == "FaltooDiffWordDelete" then
        has_word_del = true
      end
    end
  end
  if row == 1 and details.hl_group == "FaltooDiffWordAdd" then
    has_word_add = true
  end
  if row == 2 and details.virt_lines and #details.virt_lines > 0 then
    has_deleted_line = true
  end
end
if not has_word_del or not has_word_add or not has_deleted_line then
  error("Inline diff missing word delete chunk, word add highlight, or deleted virtual line")
end
helpers.press(buf, "n", "m")
if #inline_marks() ~= 0 then
  error("Second m press did not clear inline diff")
end

-- Pure indentation shift should highlight only the added spaces inline, with no virtual deleted line;
-- appending code to an existing line should still show the previous line above;
-- consecutive modified lines should group their deleted versions into a single block above the hunk.
vim.fn.writefile({ "  call()", "keep", "x = a", "sep", "first_old = 1", "second_old = 2" }, tmp .. "/indent.lua")
git({ "add", "indent.lua" })
git({ "commit", "-q", "-m", "indent base" })
vim.fn.writefile({ "    call()", "keep", "x = a or b", "sep", "first_new = 1", "second_new = 2" }, tmp .. "/indent.lua")
vim.cmd("edit indent.lua")
local ibuf = vim.api.nvim_get_current_buf()
helpers.press(ibuf, "n", "m")
local indent_marks = vim.api.nvim_buf_get_extmarks(ibuf, ns_inline, 0, -1, { details = true })
local row0_marks, row2_virt, row2_add, grouped_virt_len = 0, false, false, 0
for _, mark in ipairs(indent_marks) do
  local row, col, details = mark[2], mark[3], mark[4] or {}
  if row == 0 then
    row0_marks = row0_marks + 1
    if col ~= 2 or details.end_col ~= 4 or details.virt_lines then
      error("Indentation shift did not highlight only the 2 added spaces: " .. vim.inspect(mark))
    end
  elseif row == 2 then
    if details.virt_lines then
      row2_virt = true
    elseif details.hl_group == "FaltooDiffWordAdd" then
      row2_add = true
    end
  elseif row == 4 and details.virt_lines then
    grouped_virt_len = #details.virt_lines
  elseif row == 5 and details.virt_lines then
    error("Consecutive modified lines should group deleted lines above row 5, not interleave on row 6")
  end
end
if row0_marks ~= 1 or not row2_virt or not row2_add or grouped_virt_len ~= 2 then
  error("Expected indent-only highlight, append diff, and grouped 2-line virtual block: " .. vim.inspect(indent_marks))
end
helpers.press(ibuf, "n", "m")

-- If the file grows on disk before the buffer reloads, `m` must diff against the buffer
-- (never crashing with out-of-range col), and `R` should reload the updated file from disk.
vim.fn.writefile(
  { "    call()", "keep", "x = a or b + much_longer_disk_edit_here", "sep", "first_new = 1", "second_new = 2" },
  tmp .. "/indent.lua"
)
helpers.press(ibuf, "n", "m")
helpers.press(ibuf, "n", "m")
helpers.press(ibuf, "n", "R")
if vim.api.nvim_buf_get_lines(ibuf, 2, 3, false)[1] ~= "x = a or b + much_longer_disk_edit_here" then
  error("R did not reload modified-on-disk buffer")
end
helpers.press(ibuf, "n", "m")
helpers.press(ibuf, "n", "m")

vim.cmd("edit tracked.lua")

-- `s` on modified line 2 should stage ONLY line 2, leaving the deletion and added lines unstaged.
vim.api.nvim_win_set_cursor(0, { 2, 0 })
helpers.press(buf, "n", "s")
local staged_diff = git({ "diff", "--cached", "--", "tracked.lua" })
helpers.contains(staged_diff, "+local value = new_fn(x)")
if staged_diff:find("added_one", 1, true) then
  error("Staging line 2 unexpectedly staged added_one:\n" .. staged_diff)
end
local unstaged_diff = git({ "diff", "--", "tracked.lua" })
if unstaged_diff:find("+local value = new_fn", 1, true) then
  error("Line 2 still appeared in unstaged diff after staging:\n" .. unstaged_diff)
end

-- `]E` should still visit staged hunk at line 2, whereas `]e` should skip it.
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(buf, "n", "]e")
if vim.fn.line(".") ~= 3 then
  error("]e did not skip staged line 2, landed on " .. vim.fn.line("."))
end
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(buf, "n", "]E")
if vim.fn.line(".") ~= 2 then
  error("]E did not jump to staged line 2, landed on " .. vim.fn.line("."))
end

-- Pressing `s` again on staged line 2 should unstage it back to unstaged.
helpers.press(buf, "n", "s")
if git({ "diff", "--cached", "--", "tracked.lua" }):find("new_fn", 1, true) then
  error("Second s press did not unstage line 2")
end

-- Visual `s` on line 5 alone should stage only `added_one` (partial hunk), leaving `added_two` unstaged.
vim.api.nvim_win_set_cursor(0, { 5, 0 })
vim.api.nvim_feedkeys("V", "nx", false)
helpers.press(buf, "x", "s")
staged_diff = git({ "diff", "--cached", "--", "tracked.lua" })
helpers.contains(staged_diff, "+added_one")
if staged_diff:find("added_two", 1, true) then
  error("Partial selection staged added_two too:\n" .. staged_diff)
end

-- Pressing `s` on delete-anchor line 3 should stage the deletion of `delete_me`.
vim.api.nvim_win_set_cursor(0, { 3, 0 })
helpers.press(buf, "n", "s")
helpers.contains(git({ "diff", "--cached", "--", "tracked.lua" }), "-delete_me")

-- `S` should stage the rest of `tracked.lua`, clearing all unstaged highlights; a second `S` unstages the whole file.
helpers.press(buf, "n", "S")
if git({ "diff", "--", "tracked.lua" }) ~= "" then
  error("S did not stage remaining changes in tracked.lua")
end
if #sign_marks() ~= 0 then
  error("Unstaged signs remained after staging whole file")
end
helpers.press(buf, "n", "S")
if git({ "diff", "--cached", "--", "tracked.lua" }) ~= "" then
  error("Second S did not unstage tracked.lua")
end

-- Clean tracked file: `toggle_stage_file` should report no changes instead of claiming it unstaged.
vim.fn.writefile({ "clean" }, tmp .. "/clean.lua")
git({ "add", "clean.lua" })
git({ "commit", "-q", "-m", "clean file" })
local clean_ok, clean_msg = require("faltoo.git").toggle_stage_file(tmp .. "/clean.lua")
if clean_ok or not clean_msg:find("No changes", 1, true) then
  error("Clean file stage toggle expected no-changes failure, got: " .. tostring(clean_ok) .. " " .. clean_msg)
end

-- Gitignored files (e.g. `.venv/` opened via `gd`) must not show `+` signs or allow line staging.
vim.fn.writefile({ ".venv/" }, tmp .. "/.gitignore")
vim.fn.mkdir(tmp .. "/.venv", "p")
vim.fn.writefile({ "lib_line_1", "lib_line_2" }, tmp .. "/.venv/lib.py")
vim.cmd("edit .venv/lib.py")
local gbuf = vim.api.nvim_get_current_buf()
if #vim.api.nvim_buf_get_extmarks(gbuf, ns_signs, 0, -1, {}) ~= 0 then
  error("Gitignored file unexpectedly received unstaged diff signs")
end
local ign_ok, ign_msg = require("faltoo.git").toggle_stage_lines(tmp .. "/.venv/lib.py", 1, 1)
if ign_ok or not ign_msg:find("gitignored", 1, true) then
  error("Gitignored line staging should be rejected, got: " .. tostring(ign_ok) .. " " .. ign_msg)
end

-- Untracked file: `s` on line 1 stages just line 1, second `s` unstages back to untracked; `S` toggles whole file.
vim.cmd("edit untracked.txt")
local ubuf = vim.api.nvim_get_current_buf()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
helpers.press(ubuf, "n", "s")
local u_staged = git({ "show", ":untracked.txt" })
if u_staged ~= "first\n" then
  error("Untracked partial stage expected 'first\\n', got: " .. vim.inspect(u_staged))
end
helpers.press(ubuf, "n", "s")
local tracked_check = vim.system({ "git", "-C", tmp, "ls-files", "--error-unmatch", "untracked.txt" }):wait()
if tracked_check.code == 0 then
  error("Unstaging last staged line of untracked file left it in index")
end
helpers.press(ubuf, "n", "S")
if git({ "show", ":untracked.txt" }) ~= "first\nsecond\n" then
  error("S did not stage untracked file")
end
helpers.press(ubuf, "n", "S")
tracked_check = vim.system({ "git", "-C", tmp, "ls-files", "--error-unmatch", "untracked.txt" }):wait()
if tracked_check.code == 0 then
  error("Second S did not unstage untracked file")
end

-- `:Faltoo off` must clear all diff extmarks and review keymaps.
faltoo.off()
if #vim.api.nvim_buf_get_extmarks(buf, ns_signs, 0, -1, {}) ~= 0 then
  error("Faltoo off did not clear diff extmarks")
end

-- `git_highlights = false` opt-out should suppress signs/linehl while keeping review mode active.
faltoo.setup({ git_highlights = false })
faltoo.on()
vim.cmd("edit tracked.lua")
if #vim.api.nvim_buf_get_extmarks(buf, ns_signs, 0, -1, {}) ~= 0 then
  error("git_highlights = false still placed diff extmarks")
end

faltoo.off()
vim.fn.delete(tmp, "rf")
vim.cmd("qa!")
