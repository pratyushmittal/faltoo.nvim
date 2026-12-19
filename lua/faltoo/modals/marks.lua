-- Per-workspace Vim-style message marks (`m{a-z}`, `'{a-z}`, `''`, `M`) for the history modal.

---@class FaltooMarkEntry
---@field index integer 1-based position in the history message list
---@field role? string persisted message role (nil while streaming)
---@field text? string persisted message text (nil while streaming)

---@type table<string, table<string, FaltooMarkEntry>>
local marks_by_workspace = {}

---@param create? boolean
---@return table<string, FaltooMarkEntry>|nil
local function workspace_marks(create)
  local ws = vim.fn.getcwd()
  if create and not marks_by_workspace[ws] then
    marks_by_workspace[ws] = {}
  end
  return marks_by_workspace[ws]
end

-- Collapse whitespace and truncate preview text for the marks picker.
---@param text string
---@return string
local function preview_text(text)
  local compact = vim.trim(text:gsub("%s+", " "))
  if #compact <= 100 then
    return compact
  end
  return compact:sub(1, 100) .. "..."
end

-- Read one keypress without raising on Ctrl-C; returns nil when cancelled.
---@return string|nil
local function read_char()
  local ok, ch = pcall(vim.fn.getcharstr)
  if not ok or not ch or ch == "" or ch == "\27" then
    return nil
  end
  return ch
end

-- Resolve a saved mark to its current 1-based index in `messages`, or nil if missing.
---@param entry FaltooMarkEntry
---@param messages table[]
---@return integer|nil
local function resolve_index(entry, messages)
  local at = messages[entry.index]
  if at then
    if not entry.text then
      -- Upgrade marks placed mid-stream once the final message has persisted.
      if at.role ~= "assistant · streaming" then
        entry.role, entry.text = at.role, at.text
      end
      return entry.index
    end
    if at.role == entry.role and at.text == entry.text then
      return entry.index
    end
  end
  if entry.text then
    -- A sliding 100-message window only shifts indices downward, so scan downward from the old index.
    for i = math.min(entry.index, #messages), 1, -1 do
      local msg = messages[i]
      if msg.role == entry.role and msg.text == entry.text then
        entry.index = i
        return i
      end
    end
  end
  return nil
end

-- Clear all marks stored for the current workspace (e.g. on `/reset`).
local function clear()
  marks_by_workspace[vim.fn.getcwd()] = nil
end

-- Return sorted mark letters pointing at `index` in `messages`.
---@param index integer
---@param messages table[]
---@return string[]
local function labels_at(index, messages)
  local marks = workspace_marks()
  if not marks then
    return {}
  end
  local labels = {}
  for letter, entry in pairs(marks) do
    if resolve_index(entry, messages) == index then
      labels[#labels + 1] = letter
    end
  end
  table.sort(labels)
  return labels
end

-- Prompt for `{a-z}` and set or toggle that mark on `messages[index]`.
-- Returns true when marks changed so the caller can re-render.
---@param index integer
---@param messages table[]
---@param is_streaming boolean
---@return boolean
local function toggle_mark(index, messages, is_streaming)
  if #messages == 0 then
    vim.notify("No message to mark")
    return false
  end
  local ch = read_char()
  if not ch then
    return false
  end
  if not ch:match("^[a-z]$") then
    vim.notify("Use a-z for message marks", vim.log.levels.WARN)
    return false
  end

  local marks = workspace_marks(true)
  ---@cast marks -nil
  local existing = marks[ch]
  if existing and resolve_index(existing, messages) == index then
    marks[ch] = nil
    vim.notify(("Cleared mark '%s'"):format(ch))
    return true
  end

  -- Persist role+text for saved messages; keep index-only while streaming so it survives finish.
  local msg = messages[index]
  marks[ch] = is_streaming and { index = index } or { index = index, role = msg.role, text = msg.text }
  vim.notify(("Marked message %d as '%s'"):format(index, ch))
  return true
end

-- Prompt for `{a-z}` / `'` / `` ` `` and return the 1-based message index to jump to, or nil.
---@param prev_index integer|nil
---@param messages table[]
---@return integer|nil
local function resolve_jump(prev_index, messages)
  local ch = read_char()
  if not ch then
    return nil
  end
  if ch == "'" or ch == "`" then
    if not prev_index or prev_index < 1 or prev_index > #messages then
      vim.notify("No previous message to jump back to")
      return nil
    end
    return prev_index
  end
  if not ch:match("^[a-z]$") then
    vim.notify("Use a-z or '' to jump to a mark", vim.log.levels.WARN)
    return nil
  end

  local marks = workspace_marks()
  local entry = marks and marks[ch]
  if not entry then
    vim.notify(("Mark '%s' not set"):format(ch))
    return nil
  end
  local target = resolve_index(entry, messages)
  if not target then
    marks[ch] = nil
    vim.notify(("Mark '%s' is no longer in history"):format(ch))
    return nil
  end
  return target
end

-- Open a `vim.ui.select` picker for all valid marks and invoke `on_select(index)` on choice.
---@param messages table[]
---@param on_select fun(index: integer)
local function show_picker(messages, on_select)
  local marks = workspace_marks()
  local items = {}
  if marks then
    for letter, entry in pairs(marks) do
      local target = resolve_index(entry, messages)
      if target then
        local msg = messages[target] or {}
        local preview = preview_text(tostring(msg.text or ""))
        items[#items + 1] = {
          letter = letter,
          index = target,
          label = ("[%s] (%d/%d) %s: %s"):format(letter, target, #messages, tostring(msg.role or "message"), preview),
        }
      end
    end
  end
  if #items == 0 then
    vim.notify("No marked messages")
    return
  end
  table.sort(items, function(a, b)
    return a.letter < b.letter
  end)

  vim.ui.select(items, {
    prompt = "Faltoo marks",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      on_select(choice.index)
    end
  end)
end

return {
  clear = clear,
  labels_at = labels_at,
  toggle_mark = toggle_mark,
  resolve_jump = resolve_jump,
  show_picker = show_picker,
}
