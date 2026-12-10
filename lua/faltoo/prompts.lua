-- Saved slash-command prompts loaded from user-configured `prompts_dir` directories.
-- Each `<name>.md` file becomes `/<name>` in the Ask modal `/` picker and expands on submit.
local M = {}

---@type string[]
local prompt_dirs = {}

---@param dirs? string[]|string
function M.setup(dirs)
  if type(dirs) == "string" then
    prompt_dirs = { dirs }
  elseif type(dirs) == "table" then
    prompt_dirs = vim.deepcopy(dirs)
  else
    prompt_dirs = {}
  end
end

---@param dir string
---@return string
local function resolve_dir(dir)
  local expanded = vim.fn.expand(dir)
  if vim.startswith(expanded, "/") then
    return vim.fs.normalize(expanded)
  end
  return vim.fs.normalize(vim.fn.getcwd() .. "/" .. expanded)
end

---@param lines string[]
---@return string
local function preview_line(lines)
  for _, line in ipairs(lines) do
    local trimmed = vim.trim(line):gsub("%s+", " ")
    if trimmed ~= "" then
      return #trimmed > 80 and (trimmed:sub(1, 80) .. "...") or trimmed
    end
  end
  return ""
end

-- Map `/name` -> file path across configured directories; earlier directories take precedence.
---@param excluded? table<string, boolean>
---@return table<string, string>
local function discover(excluded)
  excluded = excluded or {}
  local found = {}
  for _, dir in ipairs(prompt_dirs) do
    local root = resolve_dir(dir)
    if vim.fn.isdirectory(root) == 1 then
      for name, kind in vim.fs.dir(root) do
        local path = root .. "/" .. name
        if (kind == "file" or kind == "link") and name:sub(-3) == ".md" and vim.fn.filereadable(path) == 1 then
          local command = "/" .. name:sub(1, -4)
          if command ~= "/" and not excluded[command] and not found[command] then
            found[command] = path
          end
        end
      end
    end
  end
  return found
end

---@param excluded? table<string, boolean>
---@return { command: string, preview: string }[]
function M.list(excluded)
  local found = discover(excluded)
  local names = vim.tbl_keys(found)
  table.sort(names)
  local commands = {}
  for _, command in ipairs(names) do
    local ok, lines = pcall(vim.fn.readfile, found[command])
    table.insert(commands, { command = command, preview = ok and preview_line(lines) or "" })
  end
  return commands
end

-- Expand a leading `/name` saved prompt; returns `text` unchanged when no saved prompt matches.
-- Supports `$ARGUMENTS` (all trailing text) and `$1`, `$2`, ... (whitespace-split args).
-- If trailing text is provided for a template without placeholders, it is appended below.
---@param text string
---@param excluded? table<string, boolean>
---@return string
function M.expand(text, excluded)
  local trimmed = vim.trim(text)
  local command, rest = trimmed:match("^(/%S+)%s*(.*)$")
  if not command then
    return text
  end

  local path = discover(excluded)[command]
  if not path then
    return text
  end

  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then
    return text
  end

  local template = vim.trim(table.concat(lines, "\n"))
  local args = rest ~= "" and vim.split(rest, "%s+", { trimempty = true }) or {}
  local used_placeholder = false

  -- Single pass so `$1` inside `$ARGUMENTS` values is not expanded a second time.
  local expanded = template:gsub("%$(%w+)", function(token)
    if token == "ARGUMENTS" then
      used_placeholder = true
      return rest
    end
    local index = tonumber(token)
    if index then
      used_placeholder = true
      return args[index] or ""
    end
    return nil
  end)

  if rest ~= "" and not used_placeholder then
    expanded = expanded .. "\n\n" .. rest
  end
  return vim.trim(expanded)
end

return M
