-- Review-mode git diff visuals and navigation: unstaged signs/line highlights,
-- inline word-level diffs & virtual deleted lines, and hunk jumping.
local git_api = require("faltoo.git")

local ns_signs = vim.api.nvim_create_namespace("faltoo_git_signs")
local ns_inline = vim.api.nvim_create_namespace("faltoo_git_inline")
local hl_augroup = "FaltooDiffHighlights"

local state = {
  git_highlights = true,
  ---@type table<integer, boolean>
  inline_enabled = {}, -- buffer -> whether inline diff preview is active
}

---@param color integer
---@return integer, integer, integer
local function rgb(color)
  return math.floor(color / 65536) % 256, math.floor(color / 256) % 256, color % 256
end

-- Blend two 24-bit RGB colors (`alpha` in [0, 1] weight toward `fg`).
---@param fg integer
---@param bg integer
---@param alpha number
---@return integer
local function blend(fg, bg, alpha)
  local r1, g1, b1 = rgb(fg)
  local r2, g2, b2 = rgb(bg)
  local r = math.floor(r1 * alpha + r2 * (1 - alpha) + 0.5)
  local g = math.floor(g1 * alpha + g2 * (1 - alpha) + 0.5)
  local b = math.floor(b1 * alpha + b2 * (1 - alpha) + 0.5)
  return r * 65536 + g * 256 + b
end

-- Soften `fg` toward `bg` only if their RGB distance exceeds `max_dist`.
-- Leaves already-subtle theme colors untouched while taming heavy light or dark diff tints.
---@param fg integer
---@param bg integer
---@param max_dist number
---@return integer
local function cap_distance(fg, bg, max_dist)
  local r1, g1, b1 = rgb(fg)
  local r2, g2, b2 = rgb(bg)
  local dist = math.sqrt((r1 - r2) ^ 2 + (g1 - g2) ^ 2 + (b1 - b2) ^ 2)
  if dist <= max_dist or dist == 0 then
    return fg
  end
  return blend(fg, bg, max_dist / dist)
end

---@param name string
---@return table
local function get_hl(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

-- Define soft, colorscheme-aware diff highlight groups (`default = true` so users/themes can override).
local function define_highlights()
  local normal = get_hl("Normal")
  local comment = get_hl("Comment")
  local added = get_hl("Added")
  local changed = get_hl("Changed")
  local removed = get_hl("Removed")
  local diff_add = get_hl("DiffAdd")
  local diff_change = get_hl("DiffChange")
  local diff_delete = get_hl("DiffDelete")

  local base_bg = normal.bg or (vim.o.background == "light" and 0xffffff or 0x1e1e2e)
  local base_fg = normal.fg or (vim.o.background == "light" and 0x222222 or 0xdcdcdc)
  local add_accent = added.fg or 0x76c893
  local change_accent = changed.fg or 0x61afef
  local del_accent = (diff_delete.fg and diff_delete.fg ~= base_bg) and diff_delete.fg or removed.fg or 0xe06c75

  -- Crisp fg-only gutter signs (avoids colored background boxes from DiffAdd/DiffChange).
  vim.api.nvim_set_hl(0, "FaltooDiffSignAdd", { default = true, link = "Added" })
  vim.api.nvim_set_hl(0, "FaltooDiffSignChange", { default = true, link = "Changed" })
  vim.api.nvim_set_hl(0, "FaltooDiffSignDelete", { default = true, link = "Removed" })

  -- Subtle line backgrounds for unstaged edits (capped so loud themes stay calm while subtle ones stay intact).
  local add_line_bg = cap_distance(diff_add.bg or add_accent, base_bg, 36)
  local change_line_bg = cap_distance(diff_change.bg or change_accent, base_bg, 40)
  vim.api.nvim_set_hl(0, "FaltooDiffAddLine", { default = true, bg = add_line_bg })
  vim.api.nvim_set_hl(0, "FaltooDiffChangeLine", { default = true, bg = change_line_bg })

  -- Calm deleted virtual line: soft red tint with muted readable text instead of bright red-on-red.
  local del_line_bg = cap_distance(diff_delete.bg or del_accent, base_bg, diff_delete.bg and 50 or 45)
  local del_line_fg = comment.fg and blend(base_fg, comment.fg, 0.55) or base_fg
  vim.api.nvim_set_hl(0, "FaltooDiffDeleteLine", { default = true, fg = del_line_fg, bg = del_line_bg })

  -- Clear word-level accents for added and deleted tokens (green for adds, rose-red for deletes).
  local word_add_bg = diff_add.bg and cap_distance(blend(add_accent, diff_add.bg, 0.2), change_line_bg, 70)
    or cap_distance(add_accent, base_bg, 65)
  local word_del_bg = cap_distance(del_accent, base_bg, 70)
  local word_del_fg = removed.fg or base_fg
  vim.api.nvim_set_hl(0, "FaltooDiffWordAdd", { default = true, bg = word_add_bg })
  vim.api.nvim_set_hl(0, "FaltooDiffWordDelete", { default = true, fg = word_del_fg, bg = word_del_bg })
end

---@param opts? FaltooSetupOpts
local function setup(opts)
  if opts and opts.git_highlights ~= nil then
    state.git_highlights = opts.git_highlights ~= false
  end

  define_highlights()
  vim.api.nvim_create_augroup(hl_augroup, { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = hl_augroup,
    callback = define_highlights,
  })
end

define_highlights()

---@param text string
---@return string[]
local function lines_of(text)
  if text == "" then
    return {}
  end
  local body = text:sub(-1) == "\n" and text:sub(1, -2) or text
  local lines = vim.split(body, "\n", { plain = true })
  for i, line in ipairs(lines) do
    if line:sub(-1) == "\r" then
      lines[i] = line:sub(1, -2)
    end
  end
  return lines
end

-- Split a line into word/whitespace/punctuation tokens with 0-based byte ranges.
---@param line string
---@return { text: string, start_col: integer, end_col: integer }[]
local function tokenize(line)
  local tokens = {}
  local i, len = 1, #line
  while i <= len do
    local j = i
    local ch = line:sub(i, i)
    if ch:match("[%w_]") then
      while j <= len and line:sub(j, j):match("[%w_]") do
        j = j + 1
      end
    elseif ch:match("%s") then
      while j <= len and line:sub(j, j):match("%s") do
        j = j + 1
      end
    else
      j = i + 1
    end
    tokens[#tokens + 1] = { text = line:sub(i, j - 1), start_col = i - 1, end_col = j - 1 }
    i = j
  end
  return tokens
end

---@class FaltooWordDiff
---@field new_spans integer[][] 0-based `{ start_col, end_col }` added/changed highlights on `new_line`
---@field old_chunks table[]|nil virt_line chunks for the deleted line above (nil when nothing was deleted)

-- Append a text slice to `chunks`, merging adjacent slices with the same highlight group.
---@param chunks table[]
---@param text string
---@param hl string
local function append_chunk(chunks, text, hl)
  if text == "" then
    return
  end
  local prev = chunks[#chunks]
  if prev and prev[2] == hl then
    prev[1] = prev[1] .. text
  else
    chunks[#chunks + 1] = { text, hl }
  end
end

---@param toks { text: string }[]
---@return string
local function join_tokens(toks)
  if #toks == 0 then
    return ""
  end
  local parts = {}
  for i, tok in ipairs(toks) do
    parts[i] = tok.text
  end
  return table.concat(parts, "\n") .. "\n"
end

---@param a string
---@param b string
---@return integer
local function common_prefix_len(a, b)
  local n = 0
  while n < #a and n < #b and a:sub(n + 1, n + 1) == b:sub(n + 1, n + 1) do
    n = n + 1
  end
  return n
end

-- Compute word-level diff between a paired old and new line.
-- Returns `new_spans` for the buffer line and `old_chunks` for a separate virtual line above
-- (omitted only for pure whitespace additions, such as extra indentation).
---@param old_line string
---@param new_line string
---@return FaltooWordDiff
local function word_diff(old_line, new_line)
  if #old_line > 500 or #new_line > 500 then
    -- Skip word-diff on very long/minified lines to keep rendering instant.
    return {
      new_spans = {},
      old_chunks = { { old_line, "FaltooDiffDeleteLine" } },
    }
  end

  -- Diff one token per line so `vim.diff` gives word-level hunks.
  local old_toks, new_toks = tokenize(old_line), tokenize(new_line)
  local hunks = git_api.diff_hunks(join_tokens(old_toks), join_tokens(new_toks))
  if #hunks == 0 then
    return { new_spans = {}, old_chunks = nil }
  end

  -- Collect deleted old tokens (with optional shared-whitespace prefix trims) and new-line spans.
  local old_changed = {}
  local old_ws_prefix = {}
  local new_spans = {}
  local has_old_change = false
  local has_code_change = false

  for _, hunk in ipairs(hunks) do
    local oa, ocount, nb, ncount = hunk[1], hunk[2], hunk[3], hunk[4]
    local handled_ws = false

    -- For whitespace-only token replacements (e.g. indentation shifts), trim the shared prefix
    -- so `"  "` -> `"    "` highlights only the 2 added spaces without duplicating the line.
    if ocount == 1 and ncount == 1 then
      local ot, nt = old_toks[oa], new_toks[nb]
      if ot and nt and ot.text:match("^%s+$") and nt.text:match("^%s+$") then
        local common = common_prefix_len(ot.text, nt.text)
        if common < #ot.text then
          old_changed[oa] = true
          old_ws_prefix[oa] = common
          has_old_change = true
        end
        if common < #nt.text then
          new_spans[#new_spans + 1] = { nt.start_col + common, nt.end_col }
        end
        handled_ws = true
      end
    end

    if not handled_ws then
      for idx = oa, oa + ocount - 1 do
        old_changed[idx] = true
        has_old_change = true
        if old_toks[idx] and old_toks[idx].text:match("%S") then
          has_code_change = true
        end
      end

      if ncount > 0 then
        local first = new_toks[nb]
        local last = new_toks[nb + ncount - 1]
        if first and last then
          new_spans[#new_spans + 1] = { first.start_col, last.end_col }
          for idx = nb, nb + ncount - 1 do
            if new_toks[idx].text:match("%S") then
              has_code_change = true
            end
          end
        end
      end
    end
  end

  -- Show the previous line above for any deletion or non-whitespace code edit;
  -- skip it only for pure whitespace additions (like extra indentation).
  local old_chunks = nil
  if has_old_change or has_code_change then
    old_chunks = {}
    for idx, tok in ipairs(old_toks) do
      if old_changed[idx] then
        local keep = old_ws_prefix[idx] or 0
        append_chunk(old_chunks, tok.text:sub(1, keep), "FaltooDiffDeleteLine")
        append_chunk(old_chunks, tok.text:sub(keep + 1), "FaltooDiffWordDelete")
      else
        append_chunk(old_chunks, tok.text, "FaltooDiffDeleteLine")
      end
    end
    if #old_chunks == 0 then
      old_chunks[1] = { "", "FaltooDiffDeleteLine" }
    end
  end

  return { new_spans = new_spans, old_chunks = old_chunks }
end

-- Read the buffer's displayed text so extmark rows/columns always match in-memory lines,
-- even if an external agent modifies the file on disk before the buffer is reloaded.
---@param buf integer
---@return string
local function buffer_text(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #lines == 0 then
    return ""
  end
  local sep = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
  if #lines == 1 and lines[1] == "" then
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and vim.fn.getfsize(name) == 0 then
      return ""
    end
  end
  return table.concat(lines, sep) .. (vim.bo[buf].eol and sep or "")
end

---@param buf integer
---@return FaltooGitFile|nil info
---@return string|nil index_text
---@return integer[][] hunks
local function unstaged_diff(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local info = git_api.file_info(name)
  if not info then
    return nil, nil, {}
  end
  local index_text = git_api.show(info, "")
  if index_text == nil and git_api.is_ignored(info) then
    -- Ignored files (e.g. `.venv/`, `node_modules/`) are not new untracked changes.
    return info, nil, {}
  end
  local hunks = git_api.diff_hunks(index_text or "", buffer_text(buf))
  return info, index_text, hunks
end

---@param buf integer
---@param hunks integer[][]
---@param is_untracked boolean
local function render_signs(buf, hunks, is_untracked)
  vim.api.nvim_buf_clear_namespace(buf, ns_signs, 0, -1)
  if not state.git_highlights or #hunks == 0 then
    return
  end

  local line_count = vim.api.nvim_buf_line_count(buf)
  if line_count == 0 then
    return
  end

  for _, hunk in ipairs(hunks) do
    local a_count, b_start, b_count = hunk[2], hunk[3], hunk[4]
    if b_count == 0 then
      -- Delete-only hunk: mark the top of line 1 (`‾`) or bottom of the preceding line (`_`).
      local lnum = math.min(math.max(b_start - 1, 0), line_count - 1)
      local sign = b_start == 0 and "‾" or "_"
      vim.api.nvim_buf_set_extmark(buf, ns_signs, lnum, 0, {
        sign_text = sign,
        sign_hl_group = "FaltooDiffSignDelete",
        priority = 5, -- Below comment `*` signs (default priority 10) so comments stay visible.
      })
    elseif b_start <= line_count then
      local is_add = a_count == 0 or is_untracked
      local sign_hl = is_add and "FaltooDiffSignAdd" or "FaltooDiffSignChange"
      local line_hl = is_add and "FaltooDiffAddLine" or "FaltooDiffChangeLine"
      local sign = is_add and "+" or "~"
      local last = math.min(b_start + b_count - 1, line_count)

      -- Paint the hunk's line tint separately from `sign_text` (a multi-row extmark with
      -- `end_row` + `sign_text` repeats the sign onto `end_row`, adding an extra sign below).
      -- Using `hl_group` + `hl_eol` instead of `line_hl_group` lets `FaltooDiffWordAdd` render on top.
      vim.api.nvim_buf_set_extmark(buf, ns_signs, b_start - 1, 0, {
        end_row = last,
        end_col = 0,
        hl_group = line_hl,
        hl_eol = true,
        priority = 5,
      })

      for row = b_start, last do
        vim.api.nvim_buf_set_extmark(buf, ns_signs, row - 1, 0, {
          sign_text = sign,
          sign_hl_group = sign_hl,
          priority = 5,
        })
      end
    end
  end
end

---@param buf integer
---@param row integer 1-based buffer line
---@param spans integer[][]
local function apply_word_add_spans(buf, row, spans)
  for _, span in ipairs(spans) do
    vim.api.nvim_buf_set_extmark(buf, ns_inline, row - 1, span[1], {
      end_col = span[2],
      hl_group = "FaltooDiffWordAdd",
      priority = 150, -- Above line tint (5) and Treesitter (100) while preserving syntax fg.
    })
  end
end

---@param buf integer
---@param index_text string|nil
---@param hunks integer[][]
---@return integer rendered_count
local function render_inline(buf, index_text, hunks)
  vim.api.nvim_buf_clear_namespace(buf, ns_inline, 0, -1)
  if not index_text or #hunks == 0 then
    return 0
  end

  local old_lines = lines_of(index_text)
  local new_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local line_count = #new_lines
  if line_count == 0 then
    return 0
  end

  local rendered_count = 0
  for _, hunk in ipairs(hunks) do
    local a_start, a_count, b_start, b_count = hunk[1], hunk[2], hunk[3], hunk[4]
    if a_count > 0 then
      local virt_lines = {}

      if a_count == b_count then
        -- 1-to-1 replacement hunk: pair lines for word diffs, but group all old lines above `b_start`.
        local has_old_block = false
        for k = 1, a_count do
          local old_line = old_lines[a_start + k - 1] or ""
          local new_row = b_start + k - 1
          local new_line = new_lines[new_row] or ""
          local wd = word_diff(old_line, new_line)

          if new_row <= line_count then
            apply_word_add_spans(buf, new_row, wd.new_spans)
            rendered_count = rendered_count + #wd.new_spans
          end
          if wd.old_chunks then
            has_old_block = true
          end
          virt_lines[k] = wd.old_chunks or { { old_line, "FaltooDiffDeleteLine" } }
        end
        if not has_old_block then
          virt_lines = {}
        end
      else
        -- Pure deletion or unequal-size rewrite: show the whole old block intact without mismatched word diffs.
        for k = 1, a_count do
          virt_lines[k] = { { old_lines[a_start + k - 1] or "", "FaltooDiffDeleteLine" } }
        end
      end

      if #virt_lines > 0 then
        rendered_count = rendered_count + #virt_lines
        -- Pure deletions sit below the preceding line (or above line 1 for top-of-file deletes);
        -- replacement hunks sit as one grouped block right above `b_start`.
        local anchor = b_count == 0 and math.max(1, b_start) or b_start
        local lnum = math.min(math.max(anchor - 1, 0), line_count - 1)
        local above = b_count > 0 or b_start == 0
        vim.api.nvim_buf_set_extmark(buf, ns_inline, lnum, 0, {
          virt_lines = virt_lines,
          virt_lines_above = above,
        })
      end
    end
  end

  return rendered_count
end

---@param buf integer
local function clear(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_clear_namespace(buf, ns_signs, 0, -1)
    vim.api.nvim_buf_clear_namespace(buf, ns_inline, 0, -1)
  end
  state.inline_enabled[buf] = nil
end

-- Refresh unstaged diff highlights (and inline diff if toggled on) for `buf`.
---@param buf integer
local function refresh(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  if not state.git_highlights and not state.inline_enabled[buf] then
    vim.api.nvim_buf_clear_namespace(buf, ns_signs, 0, -1)
    return
  end

  local info, index_text, hunks = unstaged_diff(buf)
  if not info then
    clear(buf)
    return
  end

  render_signs(buf, hunks, index_text == nil)
  if state.inline_enabled[buf] then
    local count = render_inline(buf, index_text, hunks)
    if count == 0 then
      state.inline_enabled[buf] = nil
    end
  end
end

local function clear_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    clear(buf)
  end
end

-- Toggle inline word-diff and deleted-line preview for unstaged changes in `buf`.
---@param buf integer
local function toggle_inline(buf)
  if state.inline_enabled[buf] then
    state.inline_enabled[buf] = nil
    vim.api.nvim_buf_clear_namespace(buf, ns_inline, 0, -1)
    return
  end

  local info, index_text, hunks = unstaged_diff(buf)
  if not info then
    vim.notify("Not inside a git repository", vim.log.levels.WARN)
    return
  end
  if #hunks == 0 then
    vim.notify("No unstaged diff")
    return
  end

  local count = render_inline(buf, index_text, hunks)
  if count == 0 then
    vim.notify("No inline diff to show")
    return
  end
  state.inline_enabled[buf] = true
end

-- Map an index line number to its working-tree line number using unstaged hunks.
---@param idx_line integer
---@param unstaged_hunks integer[][]
---@return integer
local function index_to_work_line(idx_line, unstaged_hunks)
  local delta = 0
  for _, hunk in ipairs(unstaged_hunks) do
    local a_start, a_count, b_count = hunk[1], hunk[2], hunk[4]
    local hunk_end = a_count == 0 and a_start or (a_start + a_count - 1)
    if hunk_end < idx_line then
      delta = delta + (b_count - a_count)
    end
  end
  return math.max(1, idx_line + delta)
end

-- Jump to the next (`dir = 1`) or previous (`dir = -1`) git hunk.
-- `target = "unstaged"` jumps across unstaged changes; `"all"` includes staged hunks too.
---@param buf integer
---@param dir integer
---@param target "unstaged"|"all"
local function nav_hunk(buf, dir, target)
  local info, index_text, unstaged_hunks = unstaged_diff(buf)
  if not info then
    vim.notify("Not inside a git repository", vim.log.levels.WARN)
    return
  end

  local line_count = vim.api.nvim_buf_line_count(buf)
  if line_count == 0 then
    return
  end

  -- Collect unique hunk start lines (optionally including staged hunks mapped into working-tree lines).
  local seen, starts = {}, {}
  local function add_line(line)
    local clamped = math.max(1, math.min(line, line_count))
    if not seen[clamped] then
      seen[clamped] = true
      starts[#starts + 1] = clamped
    end
  end

  for _, hunk in ipairs(unstaged_hunks) do
    add_line(hunk[4] == 0 and math.max(1, hunk[3]) or hunk[3])
  end
  if target == "all" and index_text then
    local head_text = git_api.show(info, "HEAD") or ""
    for _, hunk in ipairs(git_api.diff_hunks(head_text, index_text)) do
      local idx_line = hunk[4] == 0 and math.max(1, hunk[3]) or hunk[3]
      add_line(index_to_work_line(idx_line, unstaged_hunks))
    end
  end

  if #starts == 0 then
    vim.notify(target == "all" and "No git changes in buffer" or "No unstaged changes in buffer")
    return
  end

  -- Pick the next/previous hunk index, wrapping around the ends of the buffer.
  table.sort(starts)
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  local dest_idx = nil
  if dir > 0 then
    for i, line in ipairs(starts) do
      if line > cur then
        dest_idx = i
        break
      end
    end
    dest_idx = dest_idx or 1
  else
    for i = #starts, 1, -1 do
      if starts[i] < cur then
        dest_idx = i
        break
      end
    end
    dest_idx = dest_idx or #starts
  end

  vim.api.nvim_win_set_cursor(0, { starts[dest_idx], 0 })
  -- Open any closed folds around the target hunk line.
  pcall(vim.cmd, "normal! zv")
  vim.api.nvim_echo({ { ("Hunk %d of %d"):format(dest_idx, #starts) } }, false, {})
end

return {
  setup = setup,
  refresh = refresh,
  clear = clear,
  clear_all = clear_all,
  toggle_inline = toggle_inline,
  nav_hunk = nav_hunk,
}
