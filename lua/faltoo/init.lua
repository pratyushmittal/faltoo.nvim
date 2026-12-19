local M = {}

local state = {
  enabled = false, -- toggles via :faltoo on/off
  saved = {}, -- original buffer options restored on :faltoo off
  submitting = false, -- true while a bridge job runs; drives answering UI and blocks overlaps
  status = "idle", -- latest request status for statusline
  pending_question = nil, -- saved Ask AI text submitted with :Faltoo submit
  auto_started = false, -- setup() only tries startup auto-enable once
}

-- Augroup names a set of autocmds so we can clear review-mode hooks together.
local review_augroup = "FaltooReviewMode"

-- Separate augroup for the one-shot `nvim .` auto-enable hook.
local startup_augroup = "FaltooStartup"

local function workspace()
  return vim.fn.getcwd()
end

-- Return a stable absolute path so symlinked paths compare equal.
---@param path string
---@return string
local function normalize_path(path)
  local real = (vim.uv or vim.loop).fs_realpath(path)
  return vim.fs.normalize(real or vim.fn.fnamemodify(path, ":p"))
end

local function inside_review_root(path)
  local git_dir = vim.fs.find(".git", { path = workspace(), upward = true })[1]
  local root_path = git_dir and vim.fs.dirname(git_dir) or workspace()
  local root = normalize_path(root_path)
  local normalized = normalize_path(path)
  return normalized == root or vim.startswith(normalized, root .. "/")
end

local function git_message_buffer(buf)
  local filetype = vim.bo[buf].filetype
  if filetype == "gitcommit" or filetype == "gitrebase" then
    return true
  end

  local name = vim.api.nvim_buf_get_name(buf)
  local basename = vim.fn.fnamemodify(name, ":t")
  local git_messages = {
    COMMIT_EDITMSG = true,
    MERGE_MSG = true,
    TAG_EDITMSG = true,
    NOTES_EDITMSG = true,
    SQUASH_MSG = true,
  }
  return git_messages[basename] == true or basename == "git-rebase-todo"
end

local function normal_buffer(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
    return false
  end

  if not vim.bo[buf].buflisted then
    -- Plugin scratch buffers are often normal buftype but intentionally unlisted.
    return false
  end

  if git_message_buffer(buf) then
    -- Git owns these editor buffers; they must stay writable for commit/merge text.
    return false
  end

  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or vim.fn.filereadable(name) ~= 1 then
    -- Review mode should not lock synthetic plugin buffers like org agenda.
    return false
  end

  if not inside_review_root(name) then
    -- Open plugin/user files outside the current review workspace should be left alone.
    return false
  end

  return true
end

local function save_buffer_options(buf)
  if state.saved[buf] then
    -- Keep the first values; BufEnter can call this repeatedly in review mode.
    return
  end

  -- Restore these on :Faltoo off so user-locked buffers stay locked.
  state.saved[buf] = {
    readonly = vim.bo[buf].readonly,
    modifiable = vim.bo[buf].modifiable,
  }
end

local diff_api = require("faltoo.diff")
local keymaps_api = require("faltoo.keymaps")

local function restore_buffer(buf)
  local opts = state.saved[buf]
  if not opts then
    return
  end
  if vim.api.nvim_buf_is_valid(buf) then
    vim.bo[buf].readonly = opts.readonly
    vim.bo[buf].modifiable = opts.modifiable
  end

  state.saved[buf] = nil
  diff_api.clear(buf)
  keymaps_api.unmap_buffer(buf)
end

local function make_readonly(buf)
  save_buffer_options(buf)
  vim.bo[buf].readonly = true
  vim.bo[buf].modifiable = false
end

local bridge_api = require("faltoo.bridge")
local comments_api = require("faltoo.comments")
local git_api = require("faltoo.git")
local modals = require("faltoo.modals")
local history_modal = require("faltoo.modals.history")
local prompts_api = require("faltoo.prompts")
local quit_guard = require("faltoo.quit")

-- Redraw statusline so require("faltoo").status() changes appear immediately.
local function redraw_faltoo_status()
  vim.cmd("redrawstatus")
end

local function workspace_title()
  local title = vim.fn.fnamemodify(workspace(), ":t")
  if title == "" then
    -- Root-like workspaces can have no basename.
    return workspace()
  end
  return title
end

local function refresh_terminal_title()
  if not state.enabled then
    -- Avoid changing terminal title before review mode owns it.
    return
  end
  local title = workspace_title()
  if state.submitting then
    title = title .. " ・answering"
  end
  vim.o.title = true
  vim.o.titlestring = title
  vim.cmd("redraw")
end

local function set_submitting(submitting, status)
  state.submitting = submitting
  state.status = status
  quit_guard.sync()
  redraw_faltoo_status()
  refresh_terminal_title()
end

local function ring_bell()
  local ok = pcall(function()
    io.stderr:write("\007")
    io.stderr:flush()
  end)
  if ok then
    return
  end

  vim.api.nvim_echo({ { "\007", "None" } }, false, {})
  vim.api.nvim_out_write("\007")
end

local function update_status(event)
  local kind = event.classes or event.type or "status"
  local value = tostring(event.text or "")
  if kind == "done" then
    state.status = value ~= "" and value or "idle"
    redraw_faltoo_status()
    vim.notify(state.status)
    return
  end

  if value == "" then
    -- Some stream events only signal progress without display text.
    return
  end
  state.status = value
  redraw_faltoo_status()
end

-- Reload one review buffer from disk while preserving review-mode locking.
local function reload_buffer(buf)
  if not vim.api.nvim_buf_is_loaded(buf) then
    -- Closed buffers can remain valid after :bdelete, but should not be resurrected.
    return false
  end
  if not normal_buffer(buf) then
    -- Unnamed, deleted, or non-review buffers have nothing to reload.
    return false
  end

  -- Temporarily unlock the review buffer so :edit! can reload file changes.
  local reloaded = pcall(vim.api.nvim_buf_call, buf, function()
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
    vim.cmd("silent keepalt edit!")
  end)
  -- Review mode owns the buffer after reload, so lock it again immediately.
  make_readonly(buf)
  diff_api.refresh(buf)
  return reloaded
end

local function reload_review_buffers()
  for buf, _ in pairs(state.saved) do
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
      -- Forget buffers that were closed while a Faltoo stream was running.
      state.saved[buf] = nil
    else
      reload_buffer(buf)
    end
  end
end

---@class FaltooStreamSubmissionOpts
---@field args string[]
---@field payload table
---@field start_status string
---@field on_submit? fun()
---@field on_complete? fun()

---@param opts FaltooStreamSubmissionOpts
local function stream_submission(opts)
  if state.submitting then
    -- Only one stream can safely mutate the session and reload files at a time.
    vim.notify("Faltoo request is already running")
    return
  end

  local submitted = false
  local function on_submit_once()
    if submitted then
      -- The bridge can report submit and later complete; clear only once.
      return
    end
    submitted = true
    if opts.on_submit then
      opts.on_submit()
    end
  end

  set_submitting(true, opts.start_status)
  vim.notify(opts.start_status)
  history_modal.start_stream(opts.start_status)
  bridge_api.stream(opts.args, vim.json.encode(opts.payload), function(event)
    history_modal.update_stream(event)
    local text = tostring(event.text or "")
    if (event.classes or event.type) == "status" and text:match("^Submitted") then
      on_submit_once()
    end
    update_status(event)
  end, function(ok)
    set_submitting(false, ok and state.status or "Faltoo request failed.")
    if ok then
      ring_bell()
      on_submit_once()
      -- The assistant may edit files through tools, so refresh readonly buffers.
      reload_review_buffers()
    else
      vim.notify(state.status)
    end
    history_modal.finish_stream()
    history_modal.refresh()
    if ok and opts.on_complete then
      opts.on_complete()
    end
  end)
end

local function submit_comments()
  if comments_api.count() == 0 then
    vim.notify("No Faltoo review comments to submit")
    return
  end

  local submitted_comments = comments_api.items()

  stream_submission({
    args = { "append-review" },
    payload = { workspace = workspace(), comments = submitted_comments },
    start_status = "Submitting review comments...",
    on_submit = function()
      comments_api.remove(submitted_comments)
    end,
  })
end

---@param text string|nil
local function set_pending_question(text)
  state.pending_question = text
  quit_guard.sync()
  redraw_faltoo_status()
end

local builtin_commands = { ["/reset"] = true }

local function submit_chat_message(text)
  local prompt = prompts_api.expand(text, builtin_commands)
  stream_submission({
    args = { "append-message" },
    payload = { workspace = workspace(), text = prompt },
    start_status = "Submitting chat message...",
    on_submit = function()
      if state.pending_question == text then
        -- Do not clear a newer pending question saved while this request was running.
        set_pending_question(nil)
      end
    end,
    on_complete = function()
      if history_modal.is_open() then
        -- Keep the user's current history position when it is already open.
        return
      end

      vim.schedule(history_modal.open)
    end,
  })
end

local function save_question(text)
  if text ~= "" then
    set_pending_question(text)
    vim.notify("Saved question. Run :Faltoo submit to ask AI")
  elseif state.pending_question then
    -- Saving an empty draft clears the previously saved question.
    set_pending_question(nil)
    vim.notify("Cleared pending question")
  end
end

local function submit_pending_request()
  if state.pending_question then
    submit_chat_message(state.pending_question)
    return
  end
  submit_comments()
end

local function reset_session()
  if state.submitting then
    -- A running answer would be saved into the old session after reset.
    vim.notify("Faltoo request is already running")
    return
  end
  if not bridge_api.run({ "reset", "--workspace", workspace() }) then
    -- bridge_api.run already displayed the bridge error.
    return
  end
  history_modal.clear_marks()
  history_modal.refresh()
  vim.notify("Started a fresh Faltoo session")
end

-- Stuck requests, e.g. Claude waiting on a background job, otherwise block follow-ups.
local function stop_request()
  if not state.submitting then
    vim.notify("No Faltoo request is running")
    return
  end
  vim.notify("Stopping Faltoo request...")
  -- The killed job fails its request, which clears the answering state.
  bridge_api.stop()
end

local function slash_commands()
  -- Bridge errors are already reported; still offer configured prompt files.
  local commands = bridge_api.json({ "slash-commands" }, "commands") or {}
  local excluded = vim.deepcopy(builtin_commands)
  for _, item in ipairs(commands) do
    if type(item.command) == "string" then
      excluded[item.command] = true
    end
  end
  vim.list_extend(commands, prompts_api.list(excluded))
  return commands
end

local function ask_question()
  local return_win = vim.api.nvim_get_current_win()
  local initial_text = state.pending_question or ""
  local selection = history_modal.selected_reply_text()
  if selection then
    -- Each selected history quote is appended to the saved draft.
    initial_text = vim.trim(initial_text .. "\n\n" .. selection)
  end
  modals.ask({
    return_win = return_win,
    initial_text = initial_text,
    repo_files = git_api.repo_files,
    slash_commands = slash_commands,
    on_save = save_question,
    commands = { ["/reset"] = reset_session },
  })
end

-- Map canonical paths to the paths we should open in Neovim.
---@return table<string, string>|nil
local function unstaged_file_map()
  local files = git_api.unstaged_files()
  if not files then
    -- Opening/closing buffers from a failed git lookup could close the wrong files.
    return nil
  end

  local file_map = {}
  for _, file in ipairs(files) do
    local path = vim.fs.normalize(vim.fn.fnamemodify(tostring(file), ":p"))
    if vim.fn.filereadable(path) == 1 then
      -- Keep the bridge result safe even if a file changed after discovery.
      file_map[normalize_path(path)] = path
    end
  end

  return file_map
end

local function close_saved_buffers_not_in(file_map)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    local path = name ~= "" and normalize_path(name) or ""
    local bo = vim.bo[buf]
    local saved_normal_file = bo.buflisted and bo.buftype == "" and path ~= "" and vim.fn.filereadable(path) == 1

    if saved_normal_file and not bo.modified and not file_map[path] then
      -- Unsaved or synthetic plugin buffers should not be closed by a git refresh action.
      local deleted = pcall(vim.cmd, "bdelete " .. buf)
      if deleted then
        -- Do not restore or reload a buffer intentionally closed by open-unstaged.
        state.saved[buf] = nil
      end
    end
  end
end

local function refresh_unstaged_git_buffers()
  local file_map = unstaged_file_map()
  if file_map == nil then
    -- unstaged_file_map() already notified the git error.
    return
  end

  local count = 0
  local current_name = vim.api.nvim_buf_get_name(0)
  local current_path = current_name ~= "" and normalize_path(current_name) or ""
  local _, first_file = next(file_map)
  local target = file_map[current_path] and current_name or first_file

  for _, file in pairs(file_map) do
    count = count + 1
    vim.cmd("badd " .. vim.fn.fnameescape(file))
  end

  if target == nil then
    close_saved_buffers_not_in(file_map)
    -- With nothing to review as files, keep the user in the conversation view.
    vim.notify("No unstaged files")
    history_modal.open()
    return
  end

  vim.cmd("edit " .. vim.fn.fnameescape(target))
  close_saved_buffers_not_in(file_map)
  if state.enabled then
    -- Reload already-open review buffers so on-disk agent edits appear immediately.
    reload_review_buffers()
  end
  vim.notify("Opened " .. count .. " unstaged file(s)")
end

local function add_comment(is_file_comment)
  if not state.enabled then
    -- Comments are only collected while review mode is on.
    return
  end
  -- Charwise, linewise, and blockwise visual modes all comment on selected lines.
  comments_api.add(is_file_comment, vim.fn.mode():match("^[vV\22]") ~= nil)
end

local function stage_selection()
  if not state.enabled then
    return
  end

  local buf = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  local start_line, end_line = vim.fn.line("."), vim.fn.line(".")

  -- In charwise/linewise/blockwise visual mode, capture the full selection range and exit visual mode.
  if vim.fn.mode():match("^[vV\22]") then
    local anchor = vim.fn.line("v")
    start_line, end_line = math.min(anchor, start_line), math.max(anchor, start_line)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end

  local ok, message = git_api.toggle_stage_lines(name, start_line, end_line)
  if ok then
    diff_api.refresh(buf)
  end
  vim.notify(message, ok and vim.log.levels.INFO or vim.log.levels.WARN)
end

local function stage_file()
  if not state.enabled then
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  local ok, message = git_api.toggle_stage_file(vim.api.nvim_buf_get_name(buf))
  if ok then
    diff_api.refresh(buf)
  end
  vim.notify(message, ok and vim.log.levels.INFO or vim.log.levels.WARN)
end

-- Review actions shared by keymaps (underscore names) and :Faltoo (dash names).
local actions = {
  ask = ask_question,
  comment = function()
    add_comment(false)
  end,
  file_comment = function()
    add_comment(true)
  end,
  history = history_modal.open,
  reset = reset_session,
  stop = stop_request,
  submit = submit_pending_request,
  open_unstaged = refresh_unstaged_git_buffers,
  next_comment = function()
    comments_api.jump(1)
  end,
  prev_comment = function()
    comments_api.jump(-1)
  end,
  stage = stage_selection,
  stage_file = stage_file,
  next_hunk = function()
    diff_api.nav_hunk(vim.api.nvim_get_current_buf(), 1, "unstaged")
  end,
  prev_hunk = function()
    diff_api.nav_hunk(vim.api.nvim_get_current_buf(), -1, "unstaged")
  end,
  next_all_hunk = function()
    diff_api.nav_hunk(vim.api.nvim_get_current_buf(), 1, "all")
  end,
  prev_all_hunk = function()
    diff_api.nav_hunk(vim.api.nvim_get_current_buf(), -1, "all")
  end,
  inline_diff = function()
    diff_api.toggle_inline(vim.api.nvim_get_current_buf())
  end,
}

local function lock_buffer(buf)
  make_readonly(buf)
  keymaps_api.map_buffer(buf, actions)
  comments_api.refresh()
  diff_api.refresh(buf)
end

local function open_unstaged_after_startup()
  if vim.v.vim_did_enter == 1 then
    -- When toggled later, defer once so current autocmds finish first.
    vim.schedule(refresh_unstaged_git_buffers)
    return
  end

  vim.api.nvim_create_autocmd("VimEnter", {
    group = review_augroup,
    once = true,
    callback = function()
      -- Open files after init.lua has registered FileType/LSP hooks.
      vim.schedule(refresh_unstaged_git_buffers)
    end,
  })
end

function M.on()
  if state.enabled then
    return
  end
  if git_message_buffer(0) then
    -- Git invokes the editor for commit/merge text; review mode would lock it.
    vim.notify("Faltoo review mode disabled for git message buffers")
    return
  end

  -- Enable first so callbacks know review mode is active.
  state.enabled = true
  keymaps_api.map_global(actions)

  -- Lock currently open review buffers.
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if normal_buffer(buf) then
      lock_buffer(buf)
    end
  end

  -- Keep future buffers synced with review mode.
  vim.api.nvim_create_augroup(review_augroup, { clear = true })
  -- FileType catches plugins that change buffer ownership after opening.
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter", "FileType" }, {
    group = review_augroup,
    callback = function(event)
      if normal_buffer(event.buf) then
        lock_buffer(event.buf)
        return
      end

      restore_buffer(event.buf)
    end,
  })

  -- Open review files after mode setup is complete.
  refresh_terminal_title()
  vim.notify("Faltoo review mode on")
  open_unstaged_after_startup()
end

local function auto_start_for_dot_directory()
  if state.auto_started then
    -- setup() may be called by plugin/faltoo.lua and then again by user config.
    return
  end
  state.auto_started = true

  if vim.fn.argc() ~= 1 then
    -- Only `nvim .` should auto-enter review mode; file opens stay editable.
    return
  end

  local started_with_dot = vim.tbl_contains(vim.v.argv, ".") or vim.tbl_contains(vim.v.argv, "./")
  if not started_with_dot then
    -- Directory plugins like Oil can rewrite argv(0), so inspect original argv.
    return
  end

  if vim.v.vim_did_enter == 1 then
    -- Lazy-loaded setup can run after VimEnter has already fired.
    vim.schedule(M.on)
    return
  end

  vim.api.nvim_create_augroup(startup_augroup, { clear = true })
  vim.api.nvim_create_autocmd("VimEnter", {
    group = startup_augroup,
    once = true,
    callback = function()
      vim.schedule(M.on)
    end,
  })
end

function M.off()
  if not state.enabled then
    return
  end
  state.enabled = false
  pcall(vim.api.nvim_del_augroup_by_name, review_augroup)
  comments_api.clear_signs()
  diff_api.clear_all()
  keymaps_api.unmap_global()
  keymaps_api.unmap_all()
  for buf, _ in pairs(vim.deepcopy(state.saved)) do
    restore_buffer(buf)
  end
  vim.notify("Faltoo review mode off")
end

function M.tree()
  if vim.fn.executable("open") ~= 1 then
    -- The tree action intentionally uses the system opener instead of a Neovim buffer.
    vim.notify("System 'open' command not found", vim.log.levels.ERROR)
    return
  end
  local output = bridge_api.run({ "messages-path", "--workspace", workspace() })
  if not output then
    -- bridge_api.run already displayed the bridge error.
    return
  end
  local path = vim.trim(output)
  if path == "" then
    -- A blank path would make `open` target the current directory.
    vim.notify("Faltoo session transcript path was empty", vim.log.levels.ERROR)
    return
  end

  local result = vim.system({ "open", path }, { text = true }):wait()
  if result.code ~= 0 then
    vim.notify((result.stderr or "Failed to open session transcript"):gsub("%s+$", ""), vim.log.levels.ERROR)
    return
  end
  vim.notify("Opened " .. path)
end

function M.status()
  local parts = {}
  if state.submitting then
    table.insert(parts, "answering")
  end
  if state.pending_question then
    table.insert(parts, "question ready")
  end
  if comments_api.count() > 0 then
    table.insert(parts, comments_api.count() .. " comment(s)")
  end
  if #parts == 0 then
    return ""
  end
  return "Faltoo: " .. table.concat(parts, " · ")
end

---@class FaltooSetupOpts
---@field mappings? table<string, FaltooMapping|string|false>|false
---@field backend? "claude"|"agy"|"codex"|string which agent receives prompts; defaults to claude
---@field permission_mode? string `claude --permission-mode`, `agy --mode`, or `codex --sandbox`; defaults to skipping all prompts
---@field prompts_dir? string[]|string directories of `<name>.md` slash-command prompt templates
---@field git_highlights? boolean highlight unstaged git diff lines and gutter signs in review mode; defaults to true

---@param opts? FaltooSetupOpts
function M.setup(opts)
  keymaps_api.setup(opts)
  diff_api.setup(opts)
  if opts and (opts.backend or opts.permission_mode) then
    bridge_api.use(opts.backend, opts.permission_mode)
  end
  if opts and opts.prompts_dir ~= nil then
    prompts_api.setup(opts.prompts_dir)
  end

  comments_api.setup(redraw_faltoo_status)

  quit_guard.setup(function()
    return {
      submitting = state.submitting,
      pending_question = state.pending_question ~= nil,
      comment_count = comments_api.count(),
    }
  end)

  auto_start_for_dot_directory()

  -- Let users type :faltoo while keeping the real command name :Faltoo.
  vim.cmd("silent! cunabbrev faltoo")
  vim.cmd([[cnoreabbrev <expr> faltoo getcmdtype() == ':' && getcmdline() ==# 'faltoo' ? 'Faltoo' : 'faltoo']])

  -- Recreate the command so setup() stays safe to call more than once.
  pcall(vim.api.nvim_del_user_command, "Faltoo")
  local commands = { on = M.on, off = M.off, tree = M.tree }
  for name, action in pairs(actions) do
    commands[(name:gsub("_", "-"))] = action
  end
  local names = vim.tbl_keys(commands)
  table.sort(names)

  ---@param opts { args: string }
  vim.api.nvim_create_user_command("Faltoo", function(opts)
    local action = commands[opts.args:lower()]
    if not action then
      vim.notify("Usage: :faltoo " .. table.concat(names, " | "), vim.log.levels.ERROR)
      return
    end
    action()
  end, {
    nargs = 1,
    complete = function()
      return names
    end,
  })
end

return M
