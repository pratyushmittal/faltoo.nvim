local diff_fn = vim.text and vim.text.diff or vim.diff

---@param args string[]
---@param stdin? string
---@return { code: integer, stdout?: string, stderr?: string }
local function git_exec(args, stdin)
  -- Git octal-quotes non-ASCII paths like `café.txt` unless quotePath is off.
  local cmd = { "git", "-c", "core.quotePath=false" }
  vim.list_extend(cmd, args)
  return vim.system(cmd, { text = false, stdin = stdin }):wait()
end

---@param args string[]
---@return string[]|nil
local function output(args)
  local result = git_exec(args)
  if result.code ~= 0 then
    -- This can be called outside a git repository.
    return nil
  end
  return vim.split(vim.trim(result.stdout or ""), "\n", { trimempty = true })
end

---@param dir? string
---@return string|nil
local function find_root(dir)
  local args = dir and { "-C", dir, "rev-parse", "--show-toplevel" } or { "rev-parse", "--show-toplevel" }
  local root_lines = output(args)
  return root_lines and root_lines[1] or nil
end

local function root()
  local repo_root = find_root()
  if not repo_root then
    -- Git file lists need a repository root to resolve paths.
    vim.notify("Not inside a git repository", vim.log.levels.WARN)
    return nil
  end
  return repo_root
end

-- Absolute paths of modified and untracked files that still have unstaged changes.
---@return string[]|nil
local function unstaged_files()
  local repo_root = root()
  if not repo_root then
    return nil
  end

  local files = output({ "-C", repo_root, "diff", "--name-only" }) or {}
  vim.list_extend(files, output({ "-C", repo_root, "ls-files", "--others", "--exclude-standard" }) or {})
  return vim.tbl_map(function(file)
    return repo_root .. "/" .. file
  end, files)
end

local function repo_files()
  local repo_root = root()
  if not repo_root then
    return {}
  end

  local files = output({ "-C", repo_root, "ls-files", "--cached", "--others", "--exclude-standard" }) or {}
  table.sort(files)
  return files
end

---@class FaltooGitFile
---@field root string
---@field relpath string
---@field path string

-- Resolve repository root and repo-relative path for `path`, or nil outside a git repo.
---@param path string
---@return FaltooGitFile|nil
local function file_info(path)
  if not path or path == "" then
    return nil
  end
  local real = vim.uv.fs_realpath(path) or vim.fn.fnamemodify(path, ":p")
  local dir = vim.fs.dirname(real)
  local repo_root = find_root(dir)
  if not repo_root then
    return nil
  end
  local real_root = vim.uv.fs_realpath(repo_root) or repo_root
  local relpath = vim.fs.relpath(real_root, real)
  if not relpath or relpath == "" then
    return nil
  end
  return { root = real_root, relpath = relpath, path = real }
end

-- Read raw contents of `rev:relpath` (`rev = ""` reads the git index, `"HEAD"` reads HEAD).
---@param info FaltooGitFile
---@param rev string
---@return string|nil
local function show(info, rev)
  local result = git_exec({ "-C", info.root, "show", rev .. ":" .. info.relpath })
  if result.code ~= 0 then
    return nil
  end
  return result.stdout or ""
end

---@param info FaltooGitFile
---@return boolean
local function is_ignored(info)
  return git_exec({ "-C", info.root, "check-ignore", "-q", "--", info.relpath }).code == 0
end

-- Read raw file bytes from disk so trailing newlines match `git show` exactly.
---@param path string
---@return string|nil
local function read_file(path)
  local file = io.open(path, "rb")
  if not file then
    return nil
  end
  local content = file:read("*a")
  file:close()
  return content or ""
end

-- Compute line-level diff hunks `{ a_start, a_count, b_start, b_count }` with histogram diff.
---@param old_text string
---@param new_text string
---@return integer[][]
local function diff_hunks(old_text, new_text)
  if old_text == new_text then
    return {}
  end
  ---@type integer[][]
  local hunks = diff_fn(old_text, new_text, {
    result_type = "indices",
    algorithm = "histogram",
  })
  return hunks or {}
end

---@param text string
---@return string[] lines
---@return boolean trailing_nl
local function split_lines(text)
  if text == "" then
    return {}, true
  end
  local trailing_nl = text:sub(-1) == "\n"
  local body = trailing_nl and text:sub(1, -2) or text
  return vim.split(body, "\n", { plain = true }), trailing_nl
end

---@param lines string[]
---@param trailing_nl boolean
---@return string
local function join_lines(lines, trailing_nl)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. (trailing_nl and "\n" or "")
end

---@param hunk integer[]
---@param sel_start integer
---@param sel_end integer
---@return boolean
local function hunk_overlaps(hunk, sel_start, sel_end)
  local b_start, b_count = hunk[3], hunk[4]
  if b_count == 0 then
    -- Delete-only hunks have no lines in `b`; anchor to the line above (or line 1 for top-of-file deletes).
    local anchor = math.max(1, b_start)
    return anchor >= sel_start and anchor <= sel_end
  end
  return b_start <= sel_end and (b_start + b_count - 1) >= sel_start
end

-- Apply or revert only the hunks/lines overlapping `[sel_start, sel_end]` (1-based in `b_lines`).
-- When `revert` is false, base is `a_lines` and selected lines come from `b_lines` (staging).
-- When `revert` is true, base is `b_lines` and selected lines revert to `a_lines` (unstaging).
---@param a_lines string[]
---@param b_lines string[]
---@param hunks integer[][]
---@param sel_start integer
---@param sel_end integer
---@param revert boolean
---@return string[]|nil
local function apply_line_selection(a_lines, b_lines, hunks, sel_start, sel_end, revert)
  local out = {}
  local pos_a = 1
  local changed = false

  local function emit_range(src, from, count)
    for i = from, from + count - 1 do
      out[#out + 1] = src[i]
    end
  end

  for _, hunk in ipairs(hunks) do
    local a_start, a_count, b_start, b_count = hunk[1], hunk[2], hunk[3], hunk[4]

    -- Copy unchanged lines from `a` up to this hunk.
    local unchanged_end = a_count == 0 and a_start or (a_start - 1)
    for i = pos_a, unchanged_end do
      out[#out + 1] = a_lines[i]
    end
    pos_a = unchanged_end + a_count + 1

    if not hunk_overlaps(hunk, sel_start, sel_end) then
      -- Hunk is outside the selection: keep its existing side untouched.
      if revert then
        emit_range(b_lines, b_start, b_count)
      else
        emit_range(a_lines, a_start, a_count)
      end
    else
      changed = true
      local covers_all = b_count == 0 or (sel_start <= b_start and sel_end >= b_start + b_count - 1)

      if covers_all then
        -- Whole hunk selected (or delete-only): switch the entire hunk to the target side.
        if revert then
          emit_range(a_lines, a_start, a_count)
        else
          emit_range(b_lines, b_start, b_count)
        end
      else
        -- Partial hunk selection: pair lines by offset; staging takes selected `b`, unstaging reverts selected to `a`.
        for k = 1, math.max(a_count, b_count) do
          local ai, bi = a_start + k - 1, b_start + k - 1
          local in_sel = k <= b_count and bi >= sel_start and bi <= sel_end
          local take_b = in_sel ~= revert
          if take_b and k <= b_count then
            out[#out + 1] = b_lines[bi]
          elseif not take_b and k <= a_count then
            out[#out + 1] = a_lines[ai]
          end
        end
      end
    end
  end

  if not changed then
    return nil
  end

  -- Append any remaining unchanged lines after the last hunk.
  for i = pos_a, #a_lines do
    out[#out + 1] = a_lines[i]
  end
  return out
end

-- Determine git file mode (`100644` or `100755`) from the index or working-tree permissions.
---@param info FaltooGitFile
---@return string
local function file_mode(info)
  local lines = output({ "-C", info.root, "ls-files", "-s", "--", info.relpath })
  local mode = lines and lines[1] and lines[1]:match("^(%d+)%s")
  if mode then
    return mode
  end
  local stat = vim.uv.fs_stat(info.path)
  -- Check owner execute bit (0o100 = 64) for newly staged untracked files.
  if stat and stat.mode and math.floor(stat.mode / 64) % 2 == 1 then
    return "100755"
  end
  return "100644"
end

-- Write `content` directly to the git index for `info`, preserving file mode.
---@param info FaltooGitFile
---@param content string
---@return boolean, string|nil
local function write_index(info, content)
  local hash = git_exec({ "-C", info.root, "hash-object", "-w", "--stdin" }, content)
  if hash.code ~= 0 then
    return false, vim.trim(hash.stderr or "git hash-object failed")
  end

  local oid = vim.trim(hash.stdout or "")
  local mode = file_mode(info)
  local upd =
    git_exec({ "-C", info.root, "update-index", "--add", "--cacheinfo", mode .. "," .. oid .. "," .. info.relpath })
  if upd.code ~= 0 then
    return false, vim.trim(upd.stderr or "git update-index failed")
  end
  return true, nil
end

-- Stage or unstage the entire file at `path`.
---@param path string
---@return boolean ok
---@return string message
local function toggle_stage_file(path)
  local info = file_info(path)
  if not info then
    return false, "Not inside a git repository"
  end

  -- Stage whenever the file is untracked or still has unstaged working-tree edits.
  local tracked = git_exec({ "-C", info.root, "ls-files", "--error-unmatch", "--", info.relpath }).code == 0
  local has_unstaged = not tracked or git_exec({ "-C", info.root, "diff", "--quiet", "--", info.relpath }).code ~= 0
  if has_unstaged then
    local res = git_exec({ "-C", info.root, "add", "--", info.relpath })
    if res.code ~= 0 then
      return false, vim.trim(res.stderr or "git add failed")
    end
    return true, "Staged " .. info.relpath
  end

  -- Already fully staged: reset back to HEAD, or remove from the index if never committed.
  local in_head = show(info, "HEAD") ~= nil
  if in_head and git_exec({ "-C", info.root, "diff", "--cached", "--quiet", "--", info.relpath }).code == 0 then
    return false, "No changes in " .. info.relpath
  end
  local args = in_head and { "-C", info.root, "reset", "-q", "HEAD", "--", info.relpath }
    or { "-C", info.root, "rm", "--cached", "-f", "-q", "--", info.relpath }
  local res = git_exec(args)
  if res.code ~= 0 then
    return false, vim.trim(res.stderr or "Failed to unstage file")
  end
  return true, "Unstaged " .. info.relpath
end

-- Toggle staging for 1-based working-tree line range `[start_line, end_line]`.
-- Stages overlapping unstaged hunks; if none overlap, unstages overlapping staged hunks.
---@param path string
---@param start_line integer
---@param end_line integer
---@return boolean ok
---@return string message
local function toggle_stage_lines(path, start_line, end_line)
  local info = file_info(path)
  if not info then
    return false, "Not inside a git repository"
  end

  local work_text = read_file(info.path)
  if not work_text then
    return false, "Could not read file"
  end

  -- 1. Try staging any unstaged hunks overlapping `[start_line, end_line]`.
  local index_text = show(info, "")
  if index_text == nil and is_ignored(info) then
    return false, "File is gitignored"
  end
  local base_index = index_text or ""
  local unstaged_hunks = diff_hunks(base_index, work_text)
  local index_lines, index_nl = split_lines(base_index)
  local work_lines, work_nl = split_lines(work_text)

  local staged_lines = apply_line_selection(index_lines, work_lines, unstaged_hunks, start_line, end_line, false)
  if staged_lines then
    local next_text = join_lines(staged_lines, index_text and index_nl or work_nl)
    local ok, err = write_index(info, next_text)
    return ok, ok and "Staged selection" or tostring(err)
  end

  if index_text == nil then
    return false, "No changes at cursor"
  end

  -- 2. Nothing unstaged at cursor: translate selection into index coordinates and unstage staged hunks.
  local delta = 0
  for _, hunk in ipairs(unstaged_hunks) do
    local a_count, b_start, b_count = hunk[2], hunk[3], hunk[4]
    local hunk_end = b_count == 0 and b_start or (b_start + b_count - 1)
    if hunk_end < start_line then
      delta = delta + (a_count - b_count)
    end
  end

  local head_text = show(info, "HEAD")
  local base_head = head_text or ""
  local staged_hunks = diff_hunks(base_head, index_text)
  local head_lines, head_nl = split_lines(base_head)
  local reverted_lines =
    apply_line_selection(head_lines, index_lines, staged_hunks, start_line + delta, end_line + delta, true)
  if not reverted_lines then
    return false, "No changes at cursor"
  end

  -- 3. Write reverted blob back to the index (or drop the entry if an untracked file is now empty).
  if #reverted_lines == 0 and head_text == nil then
    -- `-f` lets git drop a partially staged index entry without touching the working tree.
    local res = git_exec({ "-C", info.root, "rm", "--cached", "-f", "-q", "--", info.relpath })
    if res.code ~= 0 then
      return false, vim.trim(res.stderr or "Failed to unstage file")
    end
    return true, "Unstaged selection"
  end

  local next_text = join_lines(reverted_lines, head_text and head_nl or index_nl)
  local ok, err = write_index(info, next_text)
  return ok, ok and "Unstaged selection" or tostring(err)
end

return {
  unstaged_files = unstaged_files,
  repo_files = repo_files,
  file_info = file_info,
  show = show,
  is_ignored = is_ignored,
  diff_hunks = diff_hunks,
  toggle_stage_file = toggle_stage_file,
  toggle_stage_lines = toggle_stage_lines,
}
