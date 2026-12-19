# faltoo.nvim

A lightweight Neovim plugin for running AI code-review sessions directly inside Neovim.

## Requirements

- Neovim 0.10+
  - Neovim 0.12+ if you want to use built-in `vim.pack`
- One agent CLI backend on `$PATH`:
  - [Claude Code](https://docs.anthropic.com/en/docs/claude-code) CLI `claude` (default), logged in with your Claude subscription or an API key.
  - Or the Antigravity CLI `agy`, authenticated via an interactive `agy` session (plus `sqlite3` on `$PATH` to resume conversations and read history).
  - Or the [Codex CLI](https://github.com/openai/codex) `codex`, logged in with your OpenAI account or API key (plus `sqlite3` on `$PATH` to resume threads and read history).

### Claude Code backend (default)

```lua
require("faltoo").setup({ backend = "claude" }) -- or simply require("faltoo").setup()
```

Each submit continues your most recent Claude conversation in the current directory. `/reset` starts a new one.

#### Permissions

`claude -p` cannot ask for approval, so Faltoo runs it with `--permission-mode bypassPermissions` by default: Claude can edit files and run any command, like committing, without asking. Pick a stricter [permission mode](https://docs.anthropic.com/en/docs/claude-code/iam#permission-modes) with `permission_mode`:

```lua
require("faltoo").setup({ backend = "claude", permission_mode = "acceptEdits" })
```

With `acceptEdits`, edits are auto-accepted but commands not allowed in your Claude settings are denied. Allow the commands you trust in `.claude/settings.json` in your project, or in `~/.claude/settings.json` for all projects:

```json
{
  "permissions": {
    "allow": ["Bash(git status:*)", "Bash(git diff:*)", "Bash(git commit:*)", "Bash(git push:*)"]
  }
}
```

`Bash(git commit:*)` allows any command starting with `git commit`. Run `/permissions` inside an interactive `claude` session to review or edit the rules.

### Antigravity CLI backend

```lua
require("faltoo").setup({ backend = "agy" })
```

Each submit continues your most recent `agy` conversation for the current workspace (`--conversation <id>`), found through `sqlite3` in agy's conversation index. `/reset` starts a new one.

#### Permissions

Headless `agy` cannot prompt for approval, so Faltoo runs it with `--dangerously-skip-permissions` by default. Pick a stricter `agy --mode` (`accept-edits`, `auto`, or `plan`) with `permission_mode`; tools it would ask about are denied and show up as errors:

```lua
require("faltoo").setup({ backend = "agy", permission_mode = "accept-edits" })
```

### Codex CLI backend

```lua
require("faltoo").setup({ backend = "codex" })
```

Each submit resumes your most recent `codex` thread for the current workspace (`codex exec ... resume <id>`), found through `sqlite3` in `$CODEX_HOME/state_*.sqlite`. `/reset` starts a new one.

#### Permissions

Headless `codex exec` cannot prompt for approval, so Faltoo runs it with `--dangerously-bypass-approvals-and-sandbox` by default. Pick a `codex --sandbox` mode (`read-only`, `workspace-write`, or `danger-full-access`) with `permission_mode`:

```lua
require("faltoo").setup({ backend = "codex", permission_mode = "workspace-write" })
```

## Setup

With Neovim 0.12+ built-in `vim.pack`, add this to your `init.lua`:

```lua
vim.pack.add({ "https://github.com/pratyushmittal/faltoo.nvim" })
require("faltoo").setup()
```

Review mode auto-starts for `nvim .`. Opening a file directly, like `nvim some-file`, only registers commands.

If you use Neovim 0.10 or 0.11, `vim.pack` is not available. Use another plugin manager and call `require("faltoo").setup()`. For example, with lazy.nvim:

```lua
{
  "pratyushmittal/faltoo.nvim",
  config = function()
    require("faltoo").setup()
  end,
}
```

## Saved Prompts

Point `prompts_dir` at one or more directories of `<name>.md` files to expose them as `/<name>` slash commands across every backend:

```lua
require("faltoo").setup({
  prompts_dir = { ".prompts", "~/.config/faltoo/prompts" },
})
```

- Directories are searched in order; earlier directories take precedence, and relative paths resolve against the current workspace. Built-in commands like `/reset` are never shadowed.
- Templates support `$ARGUMENTS` (all trailing text) and `$1`, `$2`, ... (whitespace-split arguments). If you pass trailing text to a template without placeholders, it is appended after a blank line.

## Commands

```vim
:faltoo on
:faltoo off
:faltoo tree
```

`faltoo.nvim` also defines `:Faltoo`; the lowercase `:faltoo` form is a command-line abbreviation. `:Faltoo tree` opens the current workspace session transcript with the system `open` command.

## Keybindings in Review Mode

When review mode is on, review buffers are marked readonly / not modifiable.

Review commands:

- `:Faltoo comment` opens a multiline modal for a line review comment on the current line or visual selection.
- `:Faltoo file-comment` opens a multiline modal for a file-level review comment on the current buffer.
- `:Faltoo submit` submits a saved Ask AI question if one exists; otherwise it submits prepared review comments and reloads review buffers from disk.
- `:Faltoo history` opens a readable message-history modal at the latest message. If the assistant is answering, the modal shows the live assistant/tool stream as the latest message.
- `:Faltoo ask` opens a textarea modal to ask AI.
- `:Faltoo reset` starts a fresh agent session for the workspace.
- `:Faltoo stop` stops a running answer, e.g. when the agent waits on a background job. Comments and questions you added after submitting stay.
- `:Faltoo open-unstaged` opens current unstaged git files as buffers and closes saved normal buffers outside that set.
- `:Faltoo next-comment` / `:Faltoo prev-comment` jump between pending comments in the current buffer.
- `:Faltoo stage` / `:Faltoo stage-file` toggle git staging for the current line / visual selection or the whole file (no `gitsigns` dependency required).
- `:Faltoo next-hunk` / `:Faltoo prev-hunk` jump between unstaged git edits; `:Faltoo next-all-hunk` / `:Faltoo prev-all-hunk` include staged edits too.
- `:Faltoo inline-diff` toggles inline virtual deleted lines (with word-level highlights on modified lines).

Default review-mode keybindings:

```lua
require("faltoo").setup({
  git_highlights = true, -- set false if you prefer gitsigns/mini.diff highlights
  mappings = {
    comment = "c", -- line review comment
    file_comment = "C", -- file-level review comment
    history = "<leader>f", -- open message history
    ask = "<leader>a", -- ask AI directly
    submit = "<S-CR>", -- submit saved question or pending comments
    open_unstaged = "R", -- open unstaged git files
    next_comment = "]c", -- jump to next pending comment
    prev_comment = "[c", -- jump to previous pending comment
    stage = "s", -- toggle stage current line or visual selection
    stage_file = "S", -- toggle stage whole file
    next_hunk = "]e", -- jump to next unstaged git edit
    prev_hunk = "[e", -- jump to previous unstaged git edit
    next_all_hunk = "]E", -- jump to next git edit (staged + unstaged)
    prev_all_hunk = "[E", -- jump to previous git edit (staged + unstaged)
    inline_diff = "m", -- toggle inline word diff + deleted lines
    -- ask = false, -- disable one mapping
  },
})
```

Comment modal keybindings:

The comment modal shows the target file, line range, and selected code above the editor.

- `<Enter>` submits the comment.
- `<S-CR>` inserts a newline.
- `@` opens a repository file picker and inserts `` `relative/path` ``. It uses Telescope when available, otherwise `vim.ui.select`.
- `<C-s>` also submits the comment.
- Insert-mode `<Esc>` enters normal mode; normal-mode `<Esc>` or `q` cancels.

Re-commenting an already-marked line opens the existing comment for editing instead of adding a duplicate; submitting it empty deletes it.

Ask modal keybindings:

- `<Enter>` saves the question and closes the modal.
- `<S-CR>` inserts a newline.
- `@` opens a repository file picker and inserts `` `relative/path` ``. It uses Telescope when available, otherwise `vim.ui.select`.
- Leading `/` opens built-in and saved slash commands (`/reset` starts a fresh session; `<name>.md` files from `prompts_dir` expand on submit).
- `<C-s>` also saves the question.
- Normal-mode `<Esc>` or `q` cancels.

After saving a question, press `<S-CR>` from a review buffer or run `:Faltoo submit` to fetch the assistant response.

Message-history modal keybindings:

- `p` or `[` jumps to the previous message.
- `n` or `]` jumps to the next message.
- `m{a-z}` sets or toggles a mark on the current message; `'{a-z}` / `` `{a-z} `` jumps to that mark; `''` / `` `` `` jumps back to the previous message; `M` opens a picker of marked messages.
- `r` opens Ask Faltoo for a follow-up. In visual mode it quotes the selection, appending to any saved question.
- `<Esc>` or `q` closes the modal.

## Statusline and Indicators

- Lines with pending line comments show `*` in the gutter.
- The terminal title shows the workspace name and adds `・answering` while a response is running.
- A terminal bell rings when the response completes.
- Normal quit/restart is blocked while review comments, a saved Ask AI question, or a Faltoo request is pending.
- `require("faltoo").status()` returns answering state, saved question state, and pending comment count for statusline integration.

Statusline indicator example:

```lua
vim.o.statusline = vim.o.statusline .. "%{v:lua.require('faltoo').status()}"
```

## Development

Lua formatting, diagnostics, and headless E2E tests run through pre-commit (StyLua + LuaLS + headless Neovim tests):

```sh
brew install pre-commit lua-language-server
pre-commit install
pre-commit run --all-files
nvim --headless -u NONE -c "set rtp^=." -S tests/e2e.lua
nvim --headless -u NONE -c "set rtp^=." -S tests/claude_e2e.lua
nvim --headless -u NONE -c "set rtp^=." -S tests/agy_e2e.lua
nvim --headless -u NONE -c "set rtp^=." -S tests/codex_e2e.lua
nvim --headless -u NONE -c "set rtp^=." -S tests/git_e2e.lua
```

The LuaLS hook falls back to Mason's `~/.local/share/nvim/mason/bin/lua-language-server` when it is not on `$PATH`. All headless E2E tests are also wired into pre-commit.

This is intentionally minimal: pure Lua with no external runtime dependencies beyond the agent CLI you choose. See [lua/faltoo/cli.lua](lua/faltoo/cli.lua) if you want to plug in another CLI backend.
