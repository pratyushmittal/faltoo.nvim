local M = {}

local function normalized_lhs(lhs)
  local leader = vim.g.mapleader or "\\"
  return lhs:gsub("<leader>", leader):gsub("<Leader>", leader)
end

function M.contains(text, expected)
  if not text:find(expected, 1, true) then
    error("Expected to find `" .. expected .. "` in:\n" .. text)
  end
end

function M.buffer_text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

function M.has_map(buf, mode, lhs)
  for _, item in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
    if item.lhs == lhs then
      return true
    end
  end
  return false
end

function M.has_global_map(mode, lhs)
  local normalized = normalized_lhs(lhs)
  for _, item in ipairs(vim.api.nvim_get_keymap(mode)) do
    if item.lhs == lhs or item.lhs == normalized then
      return true
    end
  end
  return false
end

-- Run one keymap entry returned by `nvim_buf_get_keymap` / `nvim_get_keymap`.
-- Prefers Lua `callback`; falls back to feeding `rhs` keystrokes.
---@param item { callback?: fun(), rhs?: string }
---@return boolean invoked
local function invoke_map(item)
  if item.callback then
    item.callback()
    return true
  end
  if item.rhs and item.rhs ~= "" then
    local keys = vim.api.nvim_replace_termcodes(item.rhs, true, false, true)
    vim.api.nvim_feedkeys(keys, "xt", false)
    return true
  end
  return false
end

-- Trigger a mapped key sequence in `mode`, checking `buf`-local maps before global maps.
-- Matches both raw `lhs` and `<leader>`-expanded forms; raises if no mapping is found.
---@param buf integer
---@param mode string
---@param lhs string
function M.press(buf, mode, lhs)
  local normalized = normalized_lhs(lhs)
  for _, list in ipairs({ vim.api.nvim_buf_get_keymap(buf, mode), vim.api.nvim_get_keymap(mode) }) do
    for _, item in ipairs(list) do
      if (item.lhs == lhs or item.lhs == normalized) and invoke_map(item) then
        return
      end
    end
  end
  error("Missing " .. mode .. " mapping: " .. lhs)
end

-- Type `text` into the Ask AI modal, save it, and submit.
function M.ask_submit(text)
  vim.cmd("Faltoo ask")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
  M.press(vim.api.nvim_get_current_buf(), "i", "<CR>")
  vim.cmd("Faltoo submit")
end

-- Wait until the running request finishes.
function M.wait_for_answer()
  vim.wait(5000, function()
    return not require("faltoo").status():find("answering", 1, true)
  end)
end

return M
