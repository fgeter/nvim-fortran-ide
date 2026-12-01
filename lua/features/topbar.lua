-- ============================================================
-- features/topbar.lua — Clickable IDE menu bar (homegrown)
--
-- A menu bar across the very top of the screen, above the buffer tabs,
-- whose titles open left-click drop-down menus:
--
--     File   Edit   View   Find   Code   Build   Run   Debug   Git   Other   ← row 0 (tabline)
--    init.lua │ dap.lua │ ui.lua                ← screen row 1 (bufferline)
--
-- File / Edit / View / Find / Build / Debug / Git list the same actions as
-- their <leader> prefix (<leader>F / <leader>E / <leader>v / <leader>s /
-- <leader>c / <leader>d / <leader>g; View also takes in the <leader>t display
-- toggles).  Choosing an
-- entry feeds that keymap, so there is exactly one implementation of
-- every action — the bar is a second door onto the existing keymaps,
-- never a copy of their logic.
--
-- ── Which titles are shown ───────────────────────────────────
--   File     always — new, open, save, close, quit (features/file.lua)
--   Edit     always — indentation, language, file format (features/edit.lua)
--   View     always — layout and display toggles (features/view.lua)
--   Code     always — language-server actions (features/code.lua)
--   Find     always — searching is never out of place
--   Build    only inside a coding project (PROJECT_MARKERS below)
--   Run      always — run the built executable (<leader>cr) or the
--            current Python file (<leader>pr)
--   Debug    only inside a coding project
--   Git      only inside a git worktree (a .git in cwd or a parent)
--   Other    always, and always last: everything else bound to <leader>,
--            i.e. what which-key shows when you press <leader> alone
--
-- Visibility is re-evaluated on every :cd (cached per cwd, since the
-- tabline expression runs on each redraw).  "Other" deliberately skips
-- the prefixes that already have a title of their own *at that moment*,
-- so nothing becomes unreachable: outside a git repo, for instance, the
-- Git title is gone but <leader>g reappears inside Other as a group.
--
-- ── How two rows are won from a one-row budget ───────────────
-- Neovim reserves exactly one global row at the very top — the tabline —
-- and bufferline owns it by default.  Nothing can be drawn above the
-- tabline, so putting the menu above the tabs means the menu *is* the
-- tabline and the tabs have to move down a row:
--
--   • vim.o.tabline renders this module's menu (build_tabline).
--     Tablines support native %@fn@ click regions, so a click arrives
--     in ___topbar_click with the menu index — no mouse-position
--     arithmetic, and no global <LeftMouse> mapping to intercept.
--   • bufferline moves into the *statusline* of a carrier window pinned
--     across the top of the window area.  That window is squeezed to
--     zero height (which is what vim.o.winminheight = 0 buys), so it
--     contributes only its statusline — exactly one screen row — and
--     the tab strip keeps its own highlights, click handlers and
--     neo-tree offset because it is still rendered by the same
--     _G.nvim_bufferline() that the tabline used to call.
--
-- The cost of a real window is that any `topleft vsplit` (neo-tree's
-- sidebar, diffview, …) re-nests the layout and pushes the carrier
-- aside.  ensure() detects that — not at the top row, not at column 0,
-- or no longer spanning vim.o.columns — and rebuilds it, which restores
-- the full-width top row without disturbing the other windows or
-- stealing focus (nvim_open_win is called with enter = false).
--
-- LAZY: n/a — the module registers autocmds and two globals; the
--       carrier window is built on VimEnter.
-- ============================================================

if vim.g.loaded_topbar then return end
vim.g.loaded_topbar = true

local utils = require('core.utils')

-- Filetype stamped on the carrier buffer. Other modules key off this to
-- skip the bar when hunting for a "real" window (features/neotree-recovery).
local BAR_FT = 'topbar'

-- What the tabline shows when the bar is down. Captured at load time,
-- i.e. after plugins/ui.lua ran bufferline's setup, so this holds
-- bufferline's own '%!v:lua.nvim_bufferline()'.
local BUFFERLINE_TABLINE = vim.o.tabline

-- A directory counts as a coding project when it — or any parent — holds
-- one of these: what gates the Build and Debug titles. .git covers
-- repos of any language; the rest cover build systems that may live
-- outside a repo. .nvim.lua is this config's own per-project marker
-- (see core/options.lua exrc).
local PROJECT_MARKERS = {
  '.git', '.nvim.lua',
  'CMakeLists.txt', 'Makefile', 'GNUmakefile',
  'pyproject.toml', 'setup.py', 'package.json', 'Cargo.toml', 'go.mod',
}

-- ── Menu contents ────────────────────────────────────────────
-- The full inventory of each <leader> prefix. Entries whose keymap does
-- not exist in the current context are still listed, greyed out and
-- inert — so the menus stay a stable, predictable reference rather than
-- changing shape as cmake-tools activates or a filetype attaches.
--
-- `label` is only a fallback: when the keymap exists its own `desc` wins,
-- so renaming a keymap's description also renames the menu entry. The
-- "CMake: " / "Make: " / "DAP: " / … prefix is stripped (the menu title
-- already says which family it is).
--
-- `when` decides whether the title is shown at all: 'always', 'project'
-- (inside a coding project) or 'git' (inside a git worktree).
local function not_in_repo() return not require('features.github').in_repo() end

local MENUS = {
  {
    -- New / open / save / close / quit: <leader>F (features/file.lua), plus
    -- the existing recent-files and close-buffer keymaps.
    id = 'F', label = 'File', mnemonic = 'F', when = 'always',
    items = {
      { key = 'Fn', label = 'New file' },
      { key = 'Fo', label = 'Open… (browse folders)' },
      { key = 'Ff', label = 'Find file in project' },
      { key = 'rf', label = 'Recent files' },
      { key = 'Fe', label = 'Show in file explorer' },
      { key = 'Fs', label = 'Save' },
      { key = 'FS', label = 'Save as…' },
      { key = 'Fa', label = 'Save all' },
      { key = 'FR', label = 'Reload from disk' },
      { key = 'Fm', label = 'Rename / move file…' },
      { key = 'Fp', label = 'Copy file path' },
      { key = 'bd', label = 'Close file', fixed_label = true },
      { key = 'FC', label = 'Close all files (asks about unsaved)' },
      { key = 'Fr', label = 'Restart Neovim (asks about unsaved)' },
      { key = 'Fq', label = 'Quit (asks about unsaved files)' },
    },
  },
  {
    -- Indentation, language and file format: <leader>E (features/edit.lua).
    id = 'E', label = 'Edit', mnemonic = 'E', when = 'always',
    items = {
      { key = 'Ez', label = 'Undo' },
      { key = 'EZ', label = 'Redo' },
      { sep = true },
      { key = 'Ek', label = 'Cut (line, or selection)' },
      { key = 'Ey', label = 'Copy (line, or selection)' },
      { key = 'EV', label = 'Paste (replaces a selection)' },
      { key = 'Ea', label = 'Select all' },
      { key = 'E/', label = 'Comment / uncomment' },
      { sep = true },
      { key = 'Es', label = 'Find in file…' },
      { key = 'En', label = 'Find next' },
      { key = 'EN', label = 'Find previous' },
      { key = 'Er', label = 'Replace all in file…' },
      { key = 'ER', label = 'Replace one by one…' },
      { key = 'Eg', label = 'Go to line…' },
      { sep = true },
      { key = 'Ew', label = 'Tab width…' },
      { key = 'Et', label = 'Indent with spaces (toggle)' },
      { key = 'Ec', label = 'Convert indentation to current setting' },
      { key = 'Ed', label = 'Detect indentation from file' },
      { key = 'Ex', label = 'Trim trailing whitespace' },
      { sep = true },
      { key = 'El', label = 'Language / syntax…' },
      { key = 'Eh', label = 'Syntax highlighting (toggle)' },
      { key = 'Ee', label = 'Line endings LF / CRLF' },
      { key = 'Eu', label = 'File encoding…' },
      { sep = true },
      { key = 'Ep', label = 'Auto-close brackets (toggle)' },
      { key = 'f',  label = 'Format buffer' },
      { key = 'Ef', label = 'Format on save (toggle)' },
      { sep = true },
      { key = 'Em', label = 'Vim keybindings' },
    },
  },
  {
    -- Layout and display: <leader>v (features/view.lua) plus the existing
    -- <leader>t toggles, which `covers` keeps out of "Other".
    id = 'v', label = 'View', mnemonic = 'V', when = 'always', covers = { 't' },
    items = {
      { key = 've', label = 'File explorer (toggle)' },
      { key = '\\', label = 'Neo-tree: buffer list' },
      { key = 'vt', label = 'Terminal at the bottom (toggle)' },
      { key = 'vT', label = 'Terminal on the right (toggle)' },
      { key = 'vf', label = 'Floating terminal (toggle)' },
      { key = 'vv', label = 'Split side by side (vertical)' },
      { key = 'vs', label = 'Split stacked (horizontal)' },
      { key = 'vq', label = 'Close this split' },
      { key = 'vo', label = 'Close the other editor splits' },
      { key = 'v=', label = 'Make splits equal size' },
      { key = 'vz', label = 'Zoom this split (toggle)' },
      { key = 'vh', label = 'Neovim help (toggle)' },
      { key = 'vC', label = 'Theme…' },
      { key = 'vn', label = 'Line numbers (toggle)' },
      { key = 'tr', label = 'Relative line numbers (toggle)' },
      { key = 'vw', label = 'Soft line wrap (toggle)' },
      { key = 'tW', label = 'Hard wrap at textwidth (toggle)' },
      { key = 'vi', label = 'Show whitespace (toggle)' },
      { key = 'vc', label = 'Cursor line + column guide (toggle)' },
      { key = 'vd', label = 'Inline diagnostics (toggle)' },
      { key = 'th', label = 'Inlay hints (toggle, LSP)' },
      { key = 'ts', label = 'Spell check (toggle)' },
      { key = 'tL', label = 'Spell check language' },
      { key = 'tu', label = 'Undo history (undotree)' },
      { key = 'tn', label = 'Notification history' },
    },
  },
  {
    id = 's', label = 'Find', mnemonic = 'i', when = 'always',
    items = {
      { key = 'sf', label = 'Files (all, including hidden/ignored)' },
      { key = 'sg', label = 'Live grep' },
      { key = 'sw', label = 'Word under cursor' },
      { key = 's/', label = 'Grep in open buffers' },
      { key = 'sa', label = 'Files containing ALL words' },
      { key = 'sR', label = 'Project-wide replace (grug-far)' },
      { key = 'sn', label = 'Neovim config files' },
      { key = 'sd', label = 'Diagnostics' },
      { key = 'sh', label = 'Help tags' },
      { key = 'sk', label = 'Keymaps' },
      { key = 'sc', label = 'Commands' },
      { key = 'ss', label = 'Telescope pickers' },
      { key = 'sr', label = 'Resume last picker' },
    },
  },
  {
    -- Language-server actions: <leader>C (features/code.lua).
    id = 'C', label = 'Code', mnemonic = 'C', when = 'always',
    items = {
      { key = 'Cd', label = 'Go to definition' },
      { key = 'CD', label = 'Go to declaration' },
      { key = 'Ct', label = 'Go to type definition' },
      { key = 'Ci', label = 'Go to implementation' },
      { key = 'Cr', label = 'Find references' },
      { key = 'Cb', label = 'Go back' },
      { key = 'CB', label = 'Go forward' },
      { sep = true },
      { key = 'Cs', label = 'Symbols in this file' },
      { key = 'CS', label = 'Symbols in the project' },
      { key = 'Ch', label = 'Hover documentation' },
      { key = 'Cg', label = 'Signature help' },
      { sep = true },
      { key = 'Cn', label = 'Rename symbol…' },
      { key = 'Ca', label = 'Code actions…' },
      { key = 'f',  label = 'Format buffer' },
      { sep = true },
      { key = 'Ce', label = 'Problem at cursor' },
      { key = 'C]', label = 'Next problem' },
      { key = 'C[', label = 'Previous problem' },
      { key = 'Cq', label = 'Problems in this file' },
      { key = 'CQ', label = 'Problems in the project' },
      { key = 'vd', label = 'Inline diagnostics (toggle)' },
      { key = 'th', label = 'Inlay hints (toggle)' },
      { sep = true },
      { key = 'Cl', label = 'Language server info' },
      { key = 'CL', label = 'Restart language server' },
    },
  },
  {
    id = 'c', label = 'Build', mnemonic = 'B', when = 'project',
    items = {
      { key = 'cp', label = 'Select preset + generate' },
      { key = 'cg', label = 'Generate' },
      { key = 'cb', label = 'Build (all CPU cores)' },
      { key = 'cB', label = 'Build single-threaded' },
      { key = 'cS', label = 'Static build in distrobox (selected preset)' },
      { key = 'cx', label = 'Clean' },
      { key = 'cd', label = 'Delete build directory' },
    },
  },
  {
    -- Run what this project builds: the Fortran executable (<leader>cr,
    -- cmake/fortran tools) or the current Python file (<leader>pr,
    -- plugins/python.lua). id 'p' keeps <leader>p out of "Other".
    -- Each entry is greyed out until its language's tools have loaded.
    id = 'p', label = 'Run', mnemonic = 'R', when = 'always',
    items = {
      { key = 'cr', label = 'Run executable' },
      { key = 'pr', label = 'Run current Python file' },
      { key = 'pa', label = 'Run current Python file with arguments…' },
    },
  },
  {
    id = 'd', label = 'Debug', mnemonic = 'D', when = 'project',
    items = {
      -- Grouped: session, breakpoints, stepping, inspecting, windows.
      { key = 'ds', label = 'Start / continue - F5' },
      { key = 'dr', label = 'Restart' },
      { key = 'dq', label = 'Terminate - F10' },
      { sep = true },
      { key = 'db', label = 'Toggle breakpoint - F4' },
      { key = 'dB', label = 'Conditional breakpoint - F8' },
      { key = 'dL', label = 'Log point' },
      { key = 'dx', label = 'Remove all breakpoints - Shift-F4', fixed_label = true },
      { sep = true },
      { key = 'dn', label = 'Step over - F2' },
      { key = 'di', label = 'Step into - F1 during debug' },
      { key = 'do', label = 'Step out - F3' },
      { key = 'dc', label = 'Run to cursor - F6' },
      { sep = true },
      { key = 'de', label = 'Eval expression / selection' },
      { key = 'dw', label = 'Add to watches' },
      { key = 'dh', label = 'Toggle hover' },
      { sep = true },
      { key = 'dU', label = 'Toggle UI - F7' },
      { key = 'dC', label = 'Open console float' },
      { key = 'dR', label = 'Open REPL' },
      { key = 'dF', label = 'Show F-key reference' },
    },
  },
  {
    id = 'g', label = 'Git', mnemonic = 'G', when = 'git',
    items = {
      { key = 'gg', label = 'Open lazygit' },
      { key = 'gc', label = 'Commit' },
      { key = 'gp', label = 'Pull' },
      { key = 'gP', label = 'Push' },
      { key = 'gb', label = 'Create branch' },
      { key = 'gs', label = 'Switch branch' },
      { key = 'gm', label = 'Merge branch' },
      { key = 'gi', label = "This branch's parent" },
      { key = 'gI', label = 'Parent of a branch…' },
      { key = 'gd', label = 'Delete branch' },
      { key = 'gw', label = 'Review working-tree changes (diffview)' },
      { key = 'gv', label = 'Review changes against branch/ref (diffview)' },
      { key = 'gf', label = 'Diff current file against branch/ref (diffview)' },
      { key = 'gh', label = 'File history (diffview)' },
      { key = 'gx', label = 'Discard changes in buffer' },
      { key = 'gR', label = 'Check if origin is ahead' },
    },
  },
  {
    -- features/github.lua. `when` on an item hides it where it makes no
    -- sense (Clone inside a repository, Publish once it is on GitHub).
    id = 'G', label = 'GitHub', mnemonic = 'H', when = 'always',
    items = {
      { key = 'GC', label = 'Clone a repository…', when = not_in_repo },
      { sep = true, when = not_in_repo },
      { key = 'Go', label = 'Open repository on GitHub (browser)' },
      { key = 'Gi', label = 'Repository info (address, clone URLs, …)' },
      { key = 'Gf', label = 'Open this file on GitHub' },
      { key = 'Gy', label = 'Copy GitHub link to this line' },
      { sep = true },
      { key = 'Gp', label = 'Pull requests…' },
      { key = 'Gv', label = "This branch's pull request" },
      { key = 'GP', label = 'Create pull request…' },
      { sep = true },
      { key = 'Gs', label = 'Issues…' },
      { key = 'GI', label = 'New issue… (browser)' },
      { key = 'Ga', label = 'Actions: recent workflow runs…' },
      { sep = true },
      { key = 'GR', label = 'Publish this folder to GitHub…',
        when = function() local g = require('features.github') return g.in_repo() and not g.has_github() end },
      { key = 'GA', label = 'GitHub account / sign in' },
    },
  },
  {
    -- features/ai.lua: Claude Code in a right-hand split, connected to the
    -- editor (claudecode.nvim). The labels come from the keymaps' desc,
    -- which carry each command's signed-in email.
    id = 'i', label = 'AI', mnemonic = 'A', when = 'always',
    items = {
      { key = 'ic', label = 'Claude: continue (claude -c)' },
      { key = 'iC', label = 'Claude: new session (claude)' },
      { key = 'ip', label = 'Claude: continue (claude-personal -c)' },
      { key = 'iP', label = 'Claude: new session (claude-personal)' },
      { sep = true },
      { key = 'it', label = 'Show / hide panel - F9' },
      { key = 'if', label = 'Add current file to context' },
      { key = 'is', label = 'Send selection (visual mode)' },
      { sep = true },
      { key = 'ia', label = 'Accept proposed diff' },
      { key = 'id', label = 'Reject proposed diff' },
      { sep = true },
      { key = 'iq', label = 'Stop session' },
    },
  },
  -- Built from the live keymap table rather than a list (see other_items).
  { id = 'o', label = 'Other', mnemonic = 'O', when = 'always', dynamic = true },
}

-- ── Highlights ───────────────────────────────────────────────
-- Derived from the active colorscheme rather than hardcoded, so the bar
-- follows catppuccin (or anything else) automatically. :colorscheme runs
-- `hi clear`, which wipes these, hence the ColorScheme autocmd below.
local function setup_highlights()
  local function attr(group, key)
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
    return ok and hl and hl[key] or nil
  end

  -- Pmenu carries a solid background in every theme worth using — exactly
  -- what a menu bar needs on a transparent background.
  local bg   = attr('Pmenu', 'bg')
  local fg   = attr('Pmenu', 'fg') or attr('Normal', 'fg')
  local blue = attr('Function', 'fg') or attr('Directory', 'fg')
  local dim  = attr('Comment', 'fg')

  -- Selection bar for the drop-down. PmenuSel is no use here: with a
  -- transparent background (plugins/ui.lua) the menu floats on the
  -- terminal's own colour, and catppuccin's PmenuSel is only a shade above
  -- it — the selected row barely read. Mix the menu's own fg halfway into
  -- its background instead: light enough to spot at a glance, still dark
  -- enough to keep the item text (an unchanged extmark fg — extmarks win
  -- over the cursor line, so only the background is ours to set) legible.
  -- Raise the 0.65 for a lighter bar, lower it for a quieter one.
  local function blend(base, over, t)
    local out = 0
    for _, shift in ipairs({ 16, 8, 0 }) do
      local b = math.floor(base / 2 ^ shift) % 256
      local o = math.floor(over / 2 ^ shift) % 256
      out = out + math.floor(b + (o - b) * t + 0.5) * 2 ^ shift
    end
    return math.floor(out)
  end
  local sel = blend(bg or attr('Normal', 'bg') or 0x1e1e2f,
                    fg or 0x9399b3, 0.65)

  -- The menu bar row itself gets a shade of its own, so it stands apart
  -- from the buffer tabs right under it (with a transparent theme both
  -- would otherwise be the bare terminal background). ColorColumn is a
  -- subtle raised shade in most themes (catppuccin: surface0); CursorLine
  -- if a theme leaves it unset. Only the bar: the drop-downs keep `bg`.
  local bar_bg = attr('ColorColumn', 'bg') or attr('CursorLine', 'bg') or bg

  vim.api.nvim_set_hl(0, 'TopBar',        { bg = bg, fg = fg })
  vim.api.nvim_set_hl(0, 'TopBarFill',    { bg = bar_bg, fg = fg })
  vim.api.nvim_set_hl(0, 'TopBarTitle',   { bg = bar_bg, fg = blue, bold = true })
  vim.api.nvim_set_hl(0, 'TopBarIconDim', { bg = bar_bg, fg = dim })   -- undo / redo with nothing to do
  -- The open menu's title, wearing the same bar as its selected row so the
  -- title and the panel below it read as one object. Bright fg, not the
  -- blue of a closed title: when the menu is open the job is to show which
  -- one, and blue sits only 50 luma above the bar where this sits 100.
  vim.api.nvim_set_hl(0, 'TopBarTitleOn',
    { bg = sel, fg = attr('Normal', 'fg') or fg, bold = true })
  -- The Alt+letter of each title, underlined (closed and open title).
  vim.api.nvim_set_hl(0, 'TopBarTitleKey', { bg = bar_bg, fg = blue, bold = true, underline = true })
  vim.api.nvim_set_hl(0, 'TopBarTitleOnKey',
    { bg = sel, fg = attr('Normal', 'fg') or fg, bold = true, underline = true })
  vim.api.nvim_set_hl(0, 'TopBarKey',     { bg = bg, fg = blue })
  vim.api.nvim_set_hl(0, 'TopBarItem',    { bg = bg, fg = fg })
  vim.api.nvim_set_hl(0, 'TopBarDim',     { bg = bg, fg = dim })
  vim.api.nvim_set_hl(0, 'TopBarBorder',  { bg = bg, fg = blue })
  vim.api.nvim_set_hl(0, 'TopBarSel',     { bg = sel, bold = true })
end

setup_highlights()
vim.api.nvim_create_autocmd('ColorScheme', {
  desc     = 'Re-derive top-bar highlights after :hi clear',
  group    = vim.api.nvim_create_augroup('topbar-highlights', { clear = true }),
  callback = setup_highlights,
})

-- ── State ────────────────────────────────────────────────────
local ns        = vim.api.nvim_create_namespace('topbar')
local bar_buf   = nil    -- the single scratch buffer shown in every carrier
local bars      = {}     -- tabpage handle → carrier window handle
local segments  = {}     -- visible titles: { idx, menu, disp_start, disp_end }
local busy      = false  -- true while we create/close a carrier (blocks re-entry)
local pending   = false  -- an ensure() is already scheduled
local dirty     = false  -- an event arrived while ensure() was running
local menu      = nil    -- open drop-down (see open_dropdown for its shape)
local last_win  = nil    -- window focused before the menu opened
local user_off  = false  -- :TopbarToggle turned it off; stay off until toggled back
local origin    = {}     -- where focus (and terminal mode) was when a menu chain opened
local term_left = {}     -- { win, at }: the last exit from terminal mode
local saved_wmh = nil    -- winminheight from before the carrier squeezed to 0

local function leader()
  return vim.g.mapleader == nil and '\\' or vim.g.mapleader
end

local function is_bar_win(win)
  if not win or win == 0 or not vim.api.nvim_win_is_valid(win) then return false end
  return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == BAR_FT
end

-- Was `win` a live terminal the user was typing into, just before the
-- click currently being handled? Neovim leaves terminal mode the instant
-- a click lands outside the terminal window — before any click handler
-- runs — so mode() already says 'nt' by the time we are asked. TermLeave
-- fires on that very transition, so a fresh one for this window means the
-- click is what ended terminal mode, rather than the user having stepped
-- out of it earlier on purpose.
local TERM_LEAVE_GRACE_MS = 500

local function was_terminal_mode(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then return false end
  if vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= 'terminal' then return false end
  if vim.fn.mode():match('^t') then return true end
  return term_left.win == win
    and (vim.uv.now() - (term_left.at or 0)) < TERM_LEAVE_GRACE_MS
end

-- Put a terminal back into terminal mode, so keys reach the process again
-- (a build waiting at "press <CR> to close" being the case that matters).
local function restore_terminal_mode(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then return end
  if vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= 'terminal' then return end
  pcall(vim.api.nvim_set_current_win, win)
  -- Queued rather than :startinsert — the click that got us here is still
  -- being delivered (its release event lands after this runs) and would
  -- cancel a pending startinsert, leaving the terminal in normal mode.
  vim.api.nvim_feedkeys('i', 'n', false)
end

-- 'Git: commit' → 'Commit'. The menu title (or group heading) already
-- says which family an entry belongs to.
local function strip_prefix(desc)
  if type(desc) ~= 'string' or desc == '' then return nil end
  local s = desc:gsub('^%a[%w%+%-/ ]-:%s*', '')
  return s:sub(1, 1):upper() .. s:sub(2)
end

-- ── Which titles are visible ─────────────────────────────────
-- build_tabline runs on every redraw, so the filesystem probes behind
-- these questions are answered once per working directory and cached.
local vis = { cwd = nil, project = false, git = false }

local function visibility()
  local cwd = vim.fn.getcwd()
  if vis.cwd ~= cwd then
    vis.cwd     = cwd
    vis.project = #vim.fs.find(PROJECT_MARKERS,
      { path = cwd, upward = true, limit = 1 }) > 0
    vis.git     = #vim.fs.find({ '.git' },
      { path = cwd, upward = true, limit = 1 }) > 0
  end
  return vis
end

local function menu_visible(m)
  local v = visibility()
  if m.when == 'project' then return v.project end
  if m.when == 'git'     then return v.git end
  return true
end

-- ── Keymap lookup ────────────────────────────────────────────
-- On/off state for toggles comes from features/view.lua (loaded after
-- this file, hence looked up lazily). nil for anything that isn't a toggle.
local STATE_MODULES = { 'features.file', 'features.edit', 'features.view', 'features.theme', 'features.code', 'features.vimkeys', 'features.github', 'features.ai' }
local function menu_state(key, win, buf)
  for _, name in ipairs(STATE_MODULES) do
    local ok, mod = pcall(require, name)
    if ok and type(mod) == 'table' and mod.state then
      local v = mod.state(key, win, buf)
      if v ~= nil then return v end
    end
  end
  return nil
end

-- Resolve an item against the keymaps that actually exist right now.
-- Buffer-local maps (<leader>ds from the language files, the
-- gitsigns hunk maps, …) only resolve against the *editor* buffer, never
-- the carrier's scratch buffer, so the lookup runs inside nvim_buf_call.
local function resolve(item, buf, win)
  local lhs = leader() .. item.key
  local map
  if buf and vim.api.nvim_buf_is_valid(buf) then
    local ok, res = pcall(vim.api.nvim_buf_call, buf, function()
      return vim.fn.maparg(lhs, 'n', false, true)
    end)
    map = ok and res or {}
  else
    map = vim.fn.maparg(lhs, 'n', false, true)
  end

  local available = type(map) == 'table' and not vim.tbl_isempty(map)
  -- fixed_label: the menu's own wording wins over the keymap's desc (the
  -- same keymap can read differently in a different menu).
  local label     = (available and not item.fixed_label and strip_prefix(map.desc)) or item.label

  -- Toggles show whether they are on, and settings their current value
  -- (tab width, language, …), in a column of their own, so "(toggle)"
  -- in the label would only repeat it.
  local state
  if menu_state then state = menu_state(item.key, win, buf) end
  if state ~= nil and type(state) ~= 'table' then
    label = label:gsub('%s*%(toggle[^)]*%)', ''):gsub('^[Tt]oggle:?%s+', '')
    label = label:sub(1, 1):upper() .. label:sub(2)
  end
  return { key = item.key, disp = item.key, lhs = lhs,
           label = label, available = available, state = state }
end

-- ── The "Other" menu ─────────────────────────────────────────
-- Group headings come from the which-key spec in plugins/ui.lua, read
-- back through which-key's own config so the two can never drift.
--
-- which-key *empties* options.spec once it has folded the entries into
-- its own tree (shortly after VimEnter), so the headings are harvested
-- while they are still there — this module loads immediately after
-- plugins/ui.lua ran setup() — and cached. Later calls merge in anything
-- that has appeared since, which is why this is not simply a constant.
local wk_labels = nil

local function wk_group_labels()
  wk_labels = wk_labels or {}
  local ok, cfg = pcall(require, 'which-key.config')
  if ok then
    for _, entry in ipairs((cfg.options or {}).spec or {}) do
      local lhs = type(entry) == 'table' and entry[1] or nil
      if type(lhs) == 'string' and type(entry.group) == 'string' then
        local key = lhs:gsub('^<[Ll]eader>', '')
        if key:sub(1, 1) == leader() then key = key:sub(2) end
        if #key == 1 then wk_labels[key] = entry.group end
      end
    end
  end
  return wk_labels
end

wk_group_labels()   -- harvest before which-key clears the spec

-- Fallback heading for a prefix which-key never named: if every entry
-- under it introduces itself the same way ('Markdown: render to HTML',
-- 'Markdown: preview'), that shared word is the heading.
local function inferred_heading(items)
  local common
  for _, e in ipairs(items) do
    local word = type(e.raw_desc) == 'string' and e.raw_desc:match('^(%a[%w%+%-/ ]-):%s') or nil
    if not word then return nil end
    if common == nil then common = word elseif common ~= word then return nil end
  end
  return common
end

-- Every <leader> mapping that exists right now, keyed by what follows
-- the leader. Buffer-local maps are collected last so they win, exactly
-- as they do when the keys are typed.
local function leader_maps(ctx_buf)
  local L, out = leader(), {}
  local function collect(list)
    for _, m in ipairs(list) do
      local lhs, rest = m.lhs or '', nil
      if lhs:sub(1, #L) == L then
        rest = lhs:sub(#L + 1)
      elseif L == ' ' and lhs:lower():sub(1, 7) == '<space>' then
        rest = lhs:sub(8)
      end
      if rest and rest ~= '' and m.desc ~= 'which_key_ignore' then
        out[rest] = { desc = m.desc, rhs = m.rhs }
      end
    end
  end
  collect(vim.api.nvim_get_keymap('n'))
  if ctx_buf and vim.api.nvim_buf_is_valid(ctx_buf) then
    collect(vim.api.nvim_buf_get_keymap(ctx_buf, 'n'))
  end
  return out
end

-- Sort keys the way a menu should read: letters, then digits, then
-- punctuation; case-insensitive, with a stable tiebreak.
local function by_key(a, b)
  local function rank(k)
    local c = k:sub(1, 1)
    if c:match('%a') then return 1 elseif c:match('%d') then return 2 end
    return 3
  end
  local ra, rb = rank(a.key), rank(b.key)
  if ra ~= rb then return ra < rb end
  if a.key:lower() ~= b.key:lower() then return a.key:lower() < b.key:lower() end
  return a.key < b.key
end

local function other_items(ctx_buf)
  -- Skip the prefixes that currently have a title of their own; when one
  -- is hidden (no git repo, no project) its keys show up here instead.
  local covered = {}
  for _, m in ipairs(MENUS) do
    if not m.dynamic and menu_visible(m) then
      covered[m.id] = true
      for _, p in ipairs(m.covers or {}) do covered[p] = true end
    end
  end

  local L       = leader()
  local labels  = wk_group_labels()
  local entries = {}
  local groups  = {}

  for rest, info in pairs(leader_maps(ctx_buf)) do
    local head = rest:sub(1, 1)
    if not covered[head] then
      if #rest == 1 then
        -- Top level: keep the full description ('Harpoon: add file'),
        -- since there is no heading here to supply the context.
        table.insert(entries, {
          key   = rest,
          disp  = rest == ' ' and '␣' or rest,
          lhs   = L .. rest,
          label = info.desc or info.rhs or '(no description)',
          available = true,
        })
      else
        groups[head] = groups[head] or {}
        table.insert(groups[head], {
          key      = rest,
          disp     = rest,
          lhs      = L .. rest,
          label    = strip_prefix(info.desc) or info.rhs or '(no description)',
          raw_desc = info.desc,
          available = true,
        })
      end
    end
  end

  for head, items in pairs(groups) do
    table.sort(items, by_key)
    local heading = labels[head] or inferred_heading(items) or (L .. head)
    table.insert(entries, {
      key   = head,
      disp  = head,
      label = heading .. '  ›',
      group = true,
      items = items,
      title = heading,
      available = true,
    })
  end

  table.sort(entries, by_key)
  if #entries == 0 then
    entries = { { key = '', disp = '', label = 'No other <leader> mappings here',
                  available = false } }
  end
  return entries
end

local function menu_items(m, ctx_buf, ctx_win)
  if m.dynamic then return other_items(ctx_buf) end
  local items = {}
  for _, item in ipairs(m.items) do
    if item.when and not item.when() then
      -- hidden here (item-level `when`)
    elseif item.sep then
      -- { sep = true }: a divider line between groups; never selectable.
      table.insert(items, { sep = true, key = '', disp = '', label = '', available = false })
    else
      table.insert(items, resolve(item, ctx_buf, ctx_win))
    end
  end
  return items
end

-- ── The menu bar itself (the tabline) ────────────────────────
-- Rebuilt on every redraw, which keeps `segments` — the display-column
-- range of each visible title, used to place its drop-down and to
-- hit-test the clicks that arrive while a drop-down holds focus — always
-- current.  %N@fn@…%X wraps each title in a click region carrying its
-- MENUS index, so Neovim delivers the click to ___topbar_click with no
-- coordinate maths.
-- ── Undo / redo buttons ──────────────────────────────────────
-- Two icons after the menus. They act on the file window the user is in
-- (or was last in, when focus is in a terminal), and are dimmed when that
-- file has nothing to undo / redo. With the file tree focused they undo /
-- redo file operations instead (features/file-history.lua).
local function editor_target()
  local cur = vim.api.nvim_get_current_win()
  for _, w in ipairs({ cur, last_win }) do
    if w and vim.api.nvim_win_is_valid(w) and not is_bar_win(w)
      and vim.api.nvim_win_get_config(w).relative == ''
      and utils.is_editor_buf(vim.api.nvim_win_get_buf(w)) then
      return w
    end
  end
  return utils.find_editor_win()
end

local UNDO_ICON = vim.g.have_nerd_font and '󰕌' or '↶'
local REDO_ICON = vim.g.have_nerd_font and '󰑎' or '↷'

_G.___topbar_undo = function(minwid, _, button)
  if button ~= 'l' then return end
  local cur = vim.api.nvim_get_current_win()
  local term = was_terminal_mode(cur)
  vim.schedule(function()
    local redo = minwid == 2
    -- In the file tree: undo / redo file operations (features/file-history.lua).
    if vim.bo[vim.api.nvim_win_get_buf(cur)].filetype == 'neo-tree' then
      local h = require('features.file-history')
      if redo then h.redo() else h.undo() end
      pcall(vim.cmd, 'redrawtabline')
      return
    end
    local win = editor_target()
    if win then
      if win == cur and vim.fn.mode():match('^i') then
        -- While typing: close the current typing step first, as Ctrl+Z does.
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(
          redo and '<C-o><C-r>' or '<C-g>u<C-o>u', true, false, true), 'n', false)
      else
        vim.api.nvim_win_call(win, function() pcall(vim.cmd, redo and 'redo' or 'undo') end)
      end
    end
    if term then restore_terminal_mode(cur) end
    pcall(vim.cmd, 'redrawtabline')
  end)
end

local function build_tabline()
  local parts, disp = {}, 1
  segments = {}
  for i, m in ipairs(MENUS) do
    if menu_visible(m) then
      -- Text only: icons beside the titles were distracting (2026-11-03).
      local lead  = ' '
      local text  = lead .. m.label .. ' '
      local width = vim.fn.strdisplaywidth(text)
      table.insert(segments,
        { idx = i, menu = m, disp_start = disp, disp_end = disp + width - 1 })
      local on = menu and menu.id == m.id
      local hl = on and 'TopBarTitleOn' or 'TopBarTitle'
      -- Underline the Alt+letter: first occurrence of it in the label.
      local label = m.label
      local at = m.mnemonic and label:find(m.mnemonic, 1, true)
      if at then
        label = label:sub(1, at - 1)
          .. ('%%#%s#%s%%#%s#'):format(on and 'TopBarTitleOnKey' or 'TopBarTitleKey', label:sub(at, at), hl)
          .. label:sub(at + 1)
      end
      parts[#parts + 1] = ('%%#%s#%%%d@v:lua.___topbar_click@%s%%X'):format(
        hl, i, lead .. label .. ' ')
      disp = disp + width
    end
  end
  do
    local win = editor_target()
    local can_undo, can_redo = false, false
    local cur = vim.api.nvim_get_current_win()
    if vim.bo[vim.api.nvim_win_get_buf(cur)].filetype == 'neo-tree' then
      local ok, h = pcall(require, 'features.file-history')
      if ok then can_undo, can_redo = h.can_undo(), h.can_redo() end
    elseif win then
      local u = vim.fn.undotree(vim.api.nvim_win_get_buf(win))
      can_undo, can_redo = u.seq_cur > 0, u.seq_cur < u.seq_last
    end
    for n, b in ipairs({ { UNDO_ICON, can_undo }, { REDO_ICON, can_redo } }) do
      local text = ' ' .. b[1] .. ' '
      parts[#parts + 1] = ('%%#%s#%%%d@v:lua.___topbar_undo@%s%%X'):format(
        b[2] and 'TopBarTitle' or 'TopBarIconDim', n, text)
      disp = disp + vim.fn.strdisplaywidth(text)
    end
  end
  -- The bar's empty stretch is a click region too (index 0, matching no
  -- title). Without it a click out there would silently cost a focused
  -- terminal its terminal mode with nothing to put it back. A click
  -- region only covers the text inside it, so the remaining width is
  -- spelled out in spaces rather than left to the tabline's own padding.
  local rest = math.max(0, vim.o.columns - (disp - 1))
  parts[#parts + 1] = ('%%#TopBarFill#%%0@v:lua.___topbar_click@%s%%X')
    :format(string.rep(' ', rest))
  return table.concat(parts)
end

_G.___topbar_tabline = build_tabline

local function segment_by_idx(idx)
  for _, s in ipairs(segments) do
    if s.idx == idx then return s end
  end
end

-- Forward local: the click handler is installed with the tabline, but
-- toggle_menu needs the drop-down machinery defined further down.
local toggle_menu

_G.___topbar_click = function(minwid, _, button)
  if button ~= 'l' then return end
  local seg = segment_by_idx(minwid)
  if not seg then
    -- The bar's empty stretch: nothing to open, but the click has already
    -- knocked a focused terminal out of terminal mode. Put it back.
    local cur = vim.api.nvim_get_current_win()
    if was_terminal_mode(cur) then
      vim.schedule(function() restore_terminal_mode(cur) end)
    end
    return
  end
  -- Opening a window from inside a tabline expression is not allowed;
  -- run it once Neovim is back in a normal state.
  vim.schedule(function() toggle_menu(seg) end)
end

-- ── Carrier window lifecycle ─────────────────────────────────
local function make_buf()
  if bar_buf and vim.api.nvim_buf_is_valid(bar_buf) then return bar_buf end
  bar_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[bar_buf].buftype   = 'nofile'
  vim.bo[bar_buf].bufhidden = 'hide'
  vim.bo[bar_buf].swapfile  = false
  vim.bo[bar_buf].filetype  = BAR_FT
  return bar_buf
end

local function create_bar()
  -- A zero-height window contributes only its statusline, and Neovim
  -- only allows that with winminheight = 0. Remember the user's value so
  -- taking the bar down can put it back.
  if saved_wmh == nil then saved_wmh = vim.o.winminheight end
  vim.o.winminheight = 0

  local buf = make_buf()
  -- win = -1 makes the split span the whole tabpage width at its top.
  -- enter = false keeps focus where the user left it.
  local ok, win = pcall(vim.api.nvim_open_win, buf, false,
    { split = 'above', win = -1, height = 1 })
  if not ok then return nil end

  vim.wo[win].winfixheight   = true
  vim.wo[win].winfixbuf      = true
  vim.wo[win].number         = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn     = 'no'
  vim.wo[win].foldcolumn     = '0'
  vim.wo[win].cursorline     = false
  vim.wo[win].list           = false
  vim.wo[win].wrap           = false
  vim.wo[win].spell          = false
  vim.wo[win].winbar         = ''
  -- The whole point of the carrier: its statusline is the buffer-tab
  -- strip. _G.nvim_bufferline is the same renderer the tabline used to
  -- call (plugins/ui.lua wraps it for the clickable left arrow), so
  -- offsets, diagnostics, highlights and click handlers are unchanged.
  vim.wo[win].statusline = _G.nvim_bufferline and '%!v:lua.nvim_bufferline()' or ' '
  -- Whatever the tab strip does not paint (the gap after the last tab)
  -- falls back to the statusline groups, which in this config are a
  -- solid lavender rule — use bufferline's own fill instead.
  vim.wo[win].winhighlight =
    'Normal:TopBar,EndOfBuffer:TopBar,StatusLine:BufferLineFill,StatusLineNC:BufferLineFill'
  -- A statusline pads to the window width with the stl/stlnc fillchars,
  -- which this config sets to '─' to draw its window separators. On the
  -- tab strip that would trail a rule after the last tab; pad with blanks
  -- (carrying BufferLineFill from winhighlight above) instead.
  vim.wo[win].fillchars = 'stl: ,stlnc: '

  pcall(vim.api.nvim_win_set_height, win, 0)

  vim.o.showtabline = 2
  vim.o.tabline     = '%!v:lua.___topbar_tabline()'
  return win
end

local function close_bar(tab)
  local win = bars[tab]
  bars[tab] = nil
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

-- Hand the top row back to bufferline and undo the global option the
-- carrier needed. Called whenever the last carrier goes away.
local function restore_tabline()
  if next(bars) ~= nil then return end
  if vim.o.tabline == '%!v:lua.___topbar_tabline()' then
    vim.o.tabline = BUFFERLINE_TABLINE
  end
  if saved_wmh ~= nil then
    vim.o.winminheight = saved_wmh
    saved_wmh = nil
  end
end

-- The carrier is healthy only when it still owns the full top row:
-- column 0, full width, and no non-floating window above it.
local function bar_is_placed(win)
  if not win or not vim.api.nvim_win_is_valid(win) then return false end
  local pos = vim.api.nvim_win_get_position(win)
  if pos[2] ~= 0 then return false end
  if vim.api.nvim_win_get_width(win) ~= vim.o.columns then return false end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if w ~= win and vim.api.nvim_win_get_config(w).relative == ''
        and vim.api.nvim_win_get_position(w)[1] < pos[1] then
      return false
    end
  end
  return true
end

-- Create, rebuild or remove the bar for the current tabpage. The bar
-- itself is always up (Find and Other are never hidden); which titles it
-- shows is build_tabline's business.
local function ensure()
  -- Re-entered from inside our own window juggling: remember that the
  -- layout moved again and settle it once this pass is done, rather than
  -- dropping the event and leaving the carrier stale.
  if busy then dirty = true; return end
  if vim.fn.getcmdwintype() ~= '' then return end   -- command-line window: hands off
  if vim.v.exiting ~= vim.NIL then return end

  local tab = vim.api.nvim_get_current_tabpage()
  busy = true
  local ok, err = pcall(function()
    if user_off then
      close_bar(tab)
      restore_tabline()
      return
    end

    local win = bars[tab]
    if win and not vim.api.nvim_win_is_valid(win) then win, bars[tab] = nil, nil end

    -- Nothing but the carrier left (the last editor window was quit).
    local others = 0
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      if w ~= win and vim.api.nvim_win_get_config(w).relative == '' then
        others = others + 1
      end
    end
    if win and others == 0 then
      -- nvim_win_close refuses on the very last window (E444), which is
      -- exactly the case that matters: the user typed :q on their last
      -- editor window and, without the bar, Neovim would have exited.
      -- Quit it instead so :q keeps meaning what it always meant.
      local closed = pcall(vim.api.nvim_win_close, win, true)
      bars[tab] = nil
      restore_tabline()
      if not closed then vim.cmd('confirm quit') end
      return
    end
    if others == 0 then return end   -- nothing to anchor to yet

    if bar_is_placed(win) then
      -- Equalising after a new split can hand the carrier a row back;
      -- take it away again rather than tearing the window down for it.
      if vim.api.nvim_win_get_height(win) ~= 0 then
        pcall(vim.api.nvim_win_set_height, win, 0)
      end
      return
    end
    close_bar(tab)
    bars[tab] = create_bar()
  end)
  busy = false
  if not ok then
    vim.notify('topbar: ' .. tostring(err), vim.log.levels.DEBUG)
  end
  if dirty then
    dirty = false
    vim.schedule(ensure)
  end
end

-- Coalesce the storm of Win* events a single :Neotree or :DiffviewOpen
-- produces into one rebuild, and run it after Neovim has settled the
-- layout rather than in the middle of it.
local function schedule_ensure()
  if busy then dirty = true; return end
  if pending then return end
  pending = true
  vim.schedule(function()
    pending = false
    ensure()
  end)
end

-- ── Drop-down menu ───────────────────────────────────────────
-- `restore` asks for focus to go back where the menu was opened from. It
-- matters for one case in particular: a drop-down opened while a terminal
-- had focus takes that focus into the float, which drops the terminal out
-- of terminal mode. Handing focus back is not enough — the terminal would
-- sit in normal mode, where keys no longer reach the process, so a build
-- waiting at "press <CR> to close" would ignore every <CR>. Re-enter
-- terminal mode explicitly. Not done when focus moved on deliberately
-- (the user clicked another window, or an action ran): that would yank
-- the cursor back.
local function close_menu(restore)
  if not menu then return end
  local m = menu
  menu = nil
  if m.win and vim.api.nvim_win_is_valid(m.win) then
    pcall(vim.api.nvim_win_close, m.win, true)
  end
  if m.buf and vim.api.nvim_buf_is_valid(m.buf) then
    pcall(vim.api.nvim_buf_delete, m.buf, { force = true })
  end
  if restore and origin.term then restore_terminal_mode(origin.win) end
  if restore and origin.insert then
    local win, pos = origin.win, origin.insert
    vim.schedule(function()
      if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_set_current_win, win)
        _G.___topbar_resume_insert(win, pos)
      end
    end)
  end
  pcall(vim.cmd, 'redrawtabline')   -- drop the open title's highlight
end

local open_dropdown

-- Hand the action back to the keymap that owns it. Focus returns to the
-- window the user came from first, and a visual selection is restored
-- with gv so the visual-mode variants (<leader>sR, <leader>de, …) behave
-- exactly as they do from the keyboard.
local function run_item(entry)
  if not entry or entry.sep then return end
  local m = menu

  -- A group heading drills into its own list rather than running.
  if entry.group then
    close_menu(false)
    open_dropdown({
      id = m.id, idx = m.idx, col = m.col, items = entry.items,
      title = entry.title, parent = m, from_win = m.from_win, from_mode = m.from_mode,
      prefix = entry.key,
    })
    return
  end

  close_menu(false)
  if not entry.available then
    if entry.lhs then
      vim.notify(entry.label .. '  —  no keymap for <leader>' .. entry.key
        .. ' in this context', vim.log.levels.INFO)
    end
    return
  end

  local target = m and m.from_win
  if not (target and vim.api.nvim_win_is_valid(target)) then
    target = utils.find_editor_win()
  end
  if target then pcall(vim.api.nvim_set_current_win, target) end

  local keys = entry.lhs
  -- Reselect only when the chord has a visual-mode mapping. A normal-only
  -- one typed over a selection runs as plain keys instead: <Space>, then
  -- d (delete the selection), then the rest.
  if m and m.from_mode and m.from_mode:match('^[vV\22sS\19]') then
    local vmap = vim.fn.maparg(vim.api.nvim_replace_termcodes(keys, true, false, true), 'x', false, true)
    if type(vmap) == 'table' and not vim.tbl_isempty(vmap) then keys = 'gv' .. keys end
  end
  -- Started from typing: once the action has finished (SafeState: no
  -- keys pending, no prompt open), go back to typing — but only if focus
  -- is still in that window in normal mode (a picker that took focus, or
  -- a selection the action made, wins). Not done by appending keys: a
  -- prompt the action opens (Save as…, save/discard?) would read them.
  if origin.insert and target == origin.win then
    local pos = origin.insert
    vim.api.nvim_create_autocmd('SafeState', {
      once = true,
      callback = function()
        -- An action can ask not to (Edit › Vim keybindings turning them on).
        if vim.g.topbar_skip_resume then vim.g.topbar_skip_resume = nil return end
        _G.___topbar_resume_insert(target, pos)
      end,
    })
  end
  vim.api.nvim_feedkeys(
    vim.api.nvim_replace_termcodes(keys, true, false, true), 'mt', false)
end

local function menu_entry_at(mp)
  if not menu or mp.winid ~= menu.win then return nil end
  if mp.line < 1 or mp.line > #menu.items then return nil end
  return mp.line
end

-- Which menu title (if any) sits under a mouse position. The tabline is
-- screen row 1 in getmousepos()'s 1-based coordinates, and it is not a
-- window, so this is the only way to hit-test it from a mapping.
local function title_at(mp)
  if mp.screenrow ~= 1 then return nil end
  if #segments == 0 then build_tabline() end
  for _, s in ipairs(segments) do
    if mp.screencol >= s.disp_start and mp.screencol <= s.disp_end then return s end
  end
  return nil
end

-- spec = { id, idx, col, items, title?, parent?, from_win, from_mode }
function open_dropdown(spec)
  local entries = spec.items

  -- Layout: two leading spaces, the chord, two spaces, the label.
  local key_w, label_w = 0, 0
  for _, e in ipairs(entries) do
    key_w   = math.max(key_w,   vim.fn.strdisplaywidth(e.disp or e.key or ''))
    label_w = math.max(label_w, vim.fn.strdisplaywidth(e.label))
  end
  -- State column: 'on' / 'off' for toggles, the value for settings.
  local function state_text(e)
    if e.state == true then return 'on' elseif e.state == false then return 'off' end
    if type(e.state) == 'table' then return e.state.text or '' end
    return type(e.state) == 'string' and e.state or ''
  end
  local has_state, STATE_W = false, 3
  for _, e in ipairs(entries) do
    if e.state ~= nil then
      has_state = true
      STATE_W = math.max(STATE_W, vim.fn.strdisplaywidth(state_text(e)))
    end
  end
  local width = 2 + key_w + 2 + label_w + 2 + (has_state and (STATE_W + 2) or 0)

  -- %-Ns pads by bytes, and both icons and multi-byte keys break that;
  -- pad by display width instead.
  local function pad(text, want)
    return text .. string.rep(' ', math.max(0, want - vim.fn.strdisplaywidth(text)))
  end
  local lines = {}
  for _, e in ipairs(entries) do
    if e.sep then
      lines[#lines + 1] = ' ' .. string.rep('─', width - 2) .. ' '
    else
      local state = ''
      if has_state then
        state = pad(state_text(e), STATE_W) .. '  '
      end
      lines[#lines + 1] = '  ' .. pad(e.disp or e.key or '', key_w)
        .. '  ' .. pad(e.label, label_w) .. '  ' .. state
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden  = 'wipe'
  -- Its own filetype so which-key (plugins/ui.lua, disable.ft) leaves it
  -- alone: its buffer-local triggers (<Space>, ', `, [, ], z, …) would
  -- replace the type-ahead maps below.
  vim.bo[buf].filetype   = 'topbar-menu'

  for i, e in ipairs(entries) do
    if e.sep then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = #lines[i], hl_group = 'TopBarDim' })
      goto continue
    end
    local key_bytes = #(e.disp or e.key or '')
    vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 2, {
      end_col  = 2 + key_bytes,
      hl_group = e.available and 'TopBarKey' or 'TopBarDim',
    })
    vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 2 + key_bytes, {
      end_col  = #lines[i],
      hl_group = e.available and 'TopBarItem' or 'TopBarDim',
    })
    -- The state column: "on" and values in the title blue, "off" dimmed.
    if e.state ~= nil then
      local word = state_text(e)
      local s = #lines[i] - 2 - (STATE_W + #word - vim.fn.strdisplaywidth(word))
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, s, {
        end_col  = s + #word,
        hl_group = (e.available and e.state ~= false and not (type(e.state) == 'table' and e.state.dim))
          and 'TopBarKey' or 'TopBarDim',
        priority = 4200,
      })
    end
    ::continue::
  end

  -- The menu bar is the tabline (screen row 0), so the drop-down hangs
  -- from row 1: its top border replaces the tab strip while it is open,
  -- the way a menu overlays whatever is beneath it.
  local row    = 1
  local height = math.min(#lines, math.max(3, vim.o.lines - row - 4))
  local col    = math.max(0, math.min(spec.col, vim.o.columns - width - 2))

  local cfg = {
    relative = 'editor',
    row      = row,
    col      = col,
    width    = width,
    height   = height,
    style    = 'minimal',
    border   = 'rounded',
    zindex   = 200,   -- above the horizontal scrollbar (zindex 10)
  }
  if spec.title then
    cfg.title     = ' ' .. spec.title .. ' '
    cfg.title_pos = 'left'
  end
  local win = vim.api.nvim_open_win(buf, true, cfg)
  vim.wo[win].cursorline   = true
  -- The cursor line IS the selection marker here, and this window has no
  -- line numbers, so ask for the line itself whatever the global
  -- cursorlineopt happens to be (core/options.lua).
  vim.wo[win].cursorlineopt = 'line'
  vim.wo[win].winhighlight = 'Normal:TopBar,FloatBorder:TopBarBorder,CursorLine:TopBarSel'

  menu = vim.tbl_extend('force', spec, { win = win, buf = buf, items = entries })
  pcall(vim.cmd, 'redrawtabline')   -- light up the open title

  -- ── menu keys ──
  local function map(lhs, fn) vim.keymap.set('n', lhs, fn, { buffer = buf, nowait = true }) end
  map('<CR>', function()
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    run_item(menu and menu.items[lnum])
  end)
  for _, k in ipairs({ 'q', '<Esc>' }) do map(k, function() close_menu(true) end) end

  -- Type-ahead: typing the chord shown beside an entry ("cp" in Build)
  -- runs it, as if <leader>cp had been pressed. The highlight follows
  -- what has been typed so far. When the chord is also the start of a
  -- longer one, it runs after 'timeoutlen' unless more is typed. Inside a
  -- group, typing starts from the group's key, so either "x" or the full
  -- "gx" reaches <leader>gx. A key that starts no chord here keeps its
  -- usual meaning (j/k move, q closes).
  local base  = spec.prefix or ''
  local typed = base
  local timer = nil
  local function stop_timer()
    if timer then
      timer:stop()
      if not timer:is_closing() then timer:close() end
      timer = nil
    end
  end
  local function matches(prefix)
    local out = {}
    for i, e in ipairs(entries) do
      if not e.sep and e.key and e.key ~= '' and e.key:sub(1, #prefix) == prefix then
        out[#out + 1] = i
      end
    end
    return out
  end
  local function type_key(ch, fallback)
    stop_timer()
    local try = typed .. ch
    local hits = matches(try)
    if #hits == 0 and typed ~= base then   -- a fresh start
      try = base .. ch
      hits = matches(try)
    end
    if #hits == 0 then
      typed = base
      if fallback then fallback() end
      return
    end
    typed = try
    local exact
    for _, i in ipairs(hits) do if entries[i].key == typed then exact = i end end
    pcall(vim.api.nvim_win_set_cursor, win, { exact or hits[1], 0 })
    if exact and #hits == 1 then
      typed = base
      run_item(menu and menu.items[exact])
    elseif exact then
      timer = vim.uv.new_timer()
      timer:start(vim.o.timeoutlen, 0, vim.schedule_wrap(function()
        stop_timer()
        if menu and menu.buf == buf and typed == entries[exact].key then
          typed = base
          run_item(menu.items[exact])
        end
      end))
    end
  end
  -- Map every printable character used in this menu's chords. Chords in
  -- <special> notation (<leader><Tab>) are left to the mouse and <CR>.
  local NOTATION = { [' '] = '<Space>', ['<'] = '<lt>', ['|'] = '<Bar>', ['\\'] = '<Bslash>' }
  local chars = {}
  for _, e in ipairs(entries) do
    local k = (not e.sep) and e.key or ''
    if not k:find('<%a[%w%-]*>') then
      for ch in k:gmatch('[%g ]') do chars[ch] = true end
    end
  end
  for ch in pairs(chars) do
    local fallback
    if ch == 'q' then
      fallback = function() close_menu(true) end
    else
      fallback = function() vim.api.nvim_feedkeys(ch, 'n', false) end
    end
    map(NOTATION[ch] or ch, function() type_key(ch, fallback) end)
  end
  -- Typed quickly, a whole chord reaches Neovim at once, and then a global
  -- map spelling the same keys (nvim-surround's cS, the built-in gc) wins
  -- over the one-key maps above. A buffer-local map for every chord (and
  -- each longer prefix of one) wins over those, and feeds the same
  -- type-ahead one character at a time.
  local multi = {}
  for _, e in ipairs(entries) do
    local k = (not e.sep) and e.key or ''
    if #k > 1 and not k:find('<%a[%w%-]*>') and not k:find('[^%g ]') then
      for i = 2, #k do multi[k:sub(1, i)] = true end
    end
  end
  for seq in pairs(multi) do
    local lhs = seq:gsub('.', function(c) return NOTATION[c] or c end)
    map(lhs, function()
      for c in seq:gmatch('.') do
        if not (menu and menu.buf == buf) then return end   -- it ran
        type_key(c, nil)
      end
    end)
  end

  -- Back out of a group into the list it came from. Mid-chord, <BS>
  -- deletes the last typed character instead.
  map('<BS>', function()
    if typed ~= base then
      stop_timer()
      typed = typed:sub(1, -2)
      return
    end
    local parent = menu and menu.parent
    if not parent then return end
    close_menu(false)
    open_dropdown(parent)
  end)
  -- Left: out of a group, else the menu to the left. Right: into a group
  -- under the cursor, else the menu to the right.
  map('<Left>', function()
    local parent = menu and menu.parent
    if parent then
      close_menu(false)
      open_dropdown(parent)
      return
    end
    vim.schedule(function() _G.___topbar_neighbour(-1) end)
  end)
  map('<Right>', function()
    local entry = menu and menu.items[vim.api.nvim_win_get_cursor(win)[1]]
    if entry and entry.group then run_item(entry) return end
    vim.schedule(function() _G.___topbar_neighbour(1) end)
  end)
  map('<LeftMouse>', function()
    local mp   = vim.fn.getmousepos()
    local lnum = menu_entry_at(mp)
    if lnum then
      run_item(menu.items[lnum])
      return
    end
    -- Click outside the drop-down. While the menu holds focus this
    -- buffer-local mapping also swallows tabline clicks (the native
    -- click region never runs), so another title is matched by hand;
    -- anything else closes the menu and hands focus to where the user
    -- pointed.
    local hit = title_at(mp)
    local target_win, target_pos = mp.winid, { mp.line, math.max(0, mp.column - 1) }
    local open_id = menu and menu.id
    local elsewhere = target_win and target_win ~= 0
      and vim.api.nvim_win_is_valid(target_win) and not is_bar_win(target_win)
    -- A click that lands nowhere in particular (the bar's empty stretch)
    -- should leave the user where they started, terminal mode included.
    close_menu(not hit and not elsewhere)
    if hit then
      -- keep_origin: the chain is only switching titles, so where it was
      -- opened from — and whether that was a terminal — still applies.
      if hit.menu.id ~= open_id then vim.schedule(function() toggle_menu(hit, true) end) end
      return
    end
    if target_win and target_win ~= 0 and vim.api.nvim_win_is_valid(target_win)
        and not is_bar_win(target_win) then
      pcall(vim.api.nvim_set_current_win, target_win)
      if target_pos[1] and target_pos[1] > 0 then
        pcall(vim.api.nvim_win_set_cursor, target_win, target_pos)
      end
    end
  end)
  -- Pointer follows the highlight, the way a real menu behaves. This
  -- buffer-local map shadows the global <MouseMove> of features/edge-scroll
  -- only while the menu is open.
  map('<MouseMove>', function()
    local lnum = menu_entry_at(vim.fn.getmousepos())
    if lnum and not (menu.items[lnum] or {}).sep then pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 }) end
  end)

  -- Keyboard: step over separators in the direction of travel.
  local last_lnum = 1
  vim.api.nvim_create_autocmd('CursorMoved', {
    buffer   = buf,
    callback = function()
      if not (menu and vim.api.nvim_win_is_valid(win)) then return end
      local lnum = vim.api.nvim_win_get_cursor(win)[1]
      local n = #menu.items
      if (menu.items[lnum] or {}).sep then
        local step = (lnum >= last_lnum) and 1 or -1
        local to = lnum + step
        while menu.items[to] and menu.items[to].sep do to = to + step end
        if to < 1 or to > n then to = lnum - step end
        lnum = math.max(1, math.min(n, to))
        pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
      end
      last_lnum = lnum
    end,
  })

  -- Any other route out of the menu (a :command, <C-w>, a plugin stealing
  -- focus) closes it too. Scoped to *this* drop-down: drilling into a
  -- group closes the parent and opens the child in the same tick, and an
  -- unscoped handler would then close the child it just fired for.
  vim.api.nvim_create_autocmd('WinLeave', {
    buffer   = buf,
    once     = true,
    callback = function()
      vim.schedule(function()
        if menu and menu.buf == buf then close_menu(false) end
      end)
    end,
  })
end

-- Declared as a forward local above so ___topbar_click can reach it.
-- `keep_origin` is set when one title hands over to another: the chain is
-- still the same visit, so where it started stays where it started.
function toggle_menu(seg, keep_origin)
  local open_id = menu and menu.id
  -- Switching from one open menu to another: the mode the visit began in
  -- (a visual selection) carries over; the drop-down itself is normal mode.
  local prev_mode = keep_origin and menu and menu.from_mode

  -- Remember where this visit began. Closing the menu without running
  -- anything hands focus — and terminal mode — back there.
  if not keep_origin and menu == nil then
    local cur = vim.api.nvim_get_current_win()
    origin = { win = cur, term = was_terminal_mode(cur) }
    -- Opened while typing (Alt+letter in insert mode): note where, so
    -- closing the menu or finishing the action puts the user back to typing.
    if vim.fn.mode():match('^i') then origin.insert = vim.api.nvim_win_get_cursor(cur) end
  end

  if vim.fn.mode():match('^i') then vim.cmd('stopinsert') end
  close_menu(seg.menu.id == open_id)
  if seg.menu.id == open_id then return end

  -- Where the action will run, and whose buffer decides which entries are
  -- live. Clicking the tabline does not move focus, so the window the user
  -- is in is normally the answer — but never the carrier, a float, or a
  -- terminal: a <leader> action belongs in an editor window, and feeding
  -- its keys at a terminal would type them into the process instead.
  local function usable(win)
    if not (win and vim.api.nvim_win_is_valid(win)) then return false end
    if is_bar_win(win) then return false end
    if vim.api.nvim_win_get_config(win).relative ~= '' then return false end
    return vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= 'terminal'
  end

  local candidates = { vim.api.nvim_get_current_win() }
  if origin.win then candidates[#candidates + 1] = origin.win end
  if last_win   then candidates[#candidates + 1] = last_win end
  local from_win
  for _, w in ipairs(candidates) do
    if usable(w) then from_win = w break end
  end
  from_win = from_win or utils.find_editor_win()

  open_dropdown({
    id        = seg.menu.id,
    idx       = seg.idx,
    col       = math.max(0, seg.disp_start - 1),
    items     = menu_items(seg.menu, from_win and vim.api.nvim_win_get_buf(from_win) or nil, from_win),
    from_win  = from_win,
    from_mode = prev_mode or vim.fn.mode(),
  })
end

-- ── Back to typing ───────────────────────────────────────────
-- Leaving insert mode with stopinsert moves the cursor one left. If the
-- cursor is still where the user stopped typing, put it back exactly
-- (appending at end of line); if the action moved it (go to definition,
-- go to line), start typing where it now is.
local resuming = false
vim.api.nvim_create_autocmd('InsertEnter', {
  group = vim.api.nvim_create_augroup('topbar-resume', { clear = true }),
  callback = function() resuming = false end,
})
_G.___topbar_resume_insert = function(win, pos)
  if not (win and vim.api.nvim_win_is_valid(win)) then return end
  if vim.api.nvim_get_current_win() ~= win or vim.fn.mode() ~= 'n' then return end
  local buf = vim.api.nvim_win_get_buf(win)
  local cur = vim.api.nvim_win_get_cursor(win)
  local row, col = cur[1], cur[2]
  if pos and pos[1] == row and math.abs(cur[2] - pos[2]) <= 1 then col = pos[2] end
  local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ''
  -- Fed keys, not :startinsert (which, from an idle autocmd, waits for
  -- the next key to run as a command first). Several callers may ask in
  -- one go (features/vimkeys.lua too); only the first feeds, or a second
  -- "i" would be typed as text.
  if resuming then return end
  resuming = true
  vim.defer_fn(function() resuming = false end, 500)
  if col >= #line and #line > 0 then
    pcall(vim.api.nvim_win_set_cursor, win, { row, #line - 1 })
    vim.api.nvim_feedkeys('a', 'n', false)
  else
    pcall(vim.api.nvim_win_set_cursor, win, { row, col })
    vim.api.nvim_feedkeys('i', 'n', false)
  end
end

-- ── Alt+letter ───────────────────────────────────────────────
-- Alt+<underlined letter> opens that menu from normal, insert and visual
-- mode; again closes it, another switches. Not in terminal mode: shells
-- use Alt+F / Alt+B / Alt+D to move by word.
local function open_by_index(i)
  if #segments == 0 then build_tabline() end
  local seg = segment_by_idx(i)
  if not seg then
    vim.notify(MENUS[i].label .. ' is not available here', vim.log.levels.INFO)
    return
  end
  toggle_menu(seg, menu ~= nil)
end

for i, m in ipairs(MENUS) do
  if m.mnemonic then
    vim.keymap.set({ 'n', 'i', 'x', 's' }, '<M-' .. m.mnemonic:lower() .. '>', function()
      -- Not from inside a drop-down's visual/insert edge cases: schedule so
      -- the mapping has finished before windows change.
      vim.schedule(function() open_by_index(i) end)
    end, { desc = 'Menu: ' .. m.label, silent = true })
  end
end

-- Left / Right inside an open drop-down: the neighbouring menu (Left still
-- backs out of a group first). Installed per drop-down in open_dropdown.
_G.___topbar_neighbour = function(step)
  if not menu then return end
  if #segments == 0 then build_tabline() end
  for k, seg in ipairs(segments) do
    if seg.menu.id == menu.id then
      local nxt = segments[(k - 1 + step) % #segments + 1]
      if nxt then toggle_menu(nxt, true) end
      return
    end
  end
end

-- ── Autocmds ─────────────────────────────────────────────────
local group = vim.api.nvim_create_augroup('topbar', { clear = true })

-- Keep the undo / redo buttons' dimming current.
vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufEnter', 'WinEnter', 'BufWritePost' }, {
  group = group,
  callback = function() pcall(vim.cmd, 'redrawtabline') end,
})

-- Rebuild whenever the layout could have displaced the carrier.
vim.api.nvim_create_autocmd({ 'WinNew', 'WinClosed', 'WinResized', 'VimResized', 'TabEnter' }, {
  desc     = 'Keep the tab-strip carrier spanning the top row',
  group    = group,
  callback = schedule_ensure,
})

-- :cd changes which titles apply (project / git repo); the tabline is
-- rebuilt on the next redraw, but ask for one so it never lags.
vim.api.nvim_create_autocmd('DirChanged', {
  desc     = 'Re-evaluate which menu titles apply after :cd',
  group    = group,
  callback = function()
    vis.cwd = nil
    schedule_ensure()
    pcall(vim.cmd, 'redrawtabline')
  end,
})

vim.api.nvim_create_autocmd('VimEnter', {
  desc     = 'Create the menu bar at startup',
  group    = group,
  callback = schedule_ensure,
})

-- Track the exit from terminal mode so a click on the bar can tell "the
-- user was typing in this terminal a moment ago" from "the user stepped
-- out of it earlier" — see was_terminal_mode.
vim.api.nvim_create_autocmd('TermLeave', {
  group    = group,
  callback = function()
    term_left = { win = vim.api.nvim_get_current_win(), at = vim.uv.now() }
  end,
})

vim.api.nvim_create_autocmd('TermEnter', {
  group    = group,
  callback = function() term_left = {} end,
})

-- The carrier must never hold focus: <C-k>, :wincmd t and friends would
-- otherwise park the cursor in a zero-height scratch window.
vim.api.nvim_create_autocmd('WinLeave', {
  group    = group,
  callback = function()
    local win = vim.api.nvim_get_current_win()
    if not is_bar_win(win) then last_win = win end
  end,
})

vim.api.nvim_create_autocmd('WinEnter', {
  desc     = 'Bounce focus out of the tab-strip carrier',
  group    = group,
  callback = function()
    if not is_bar_win(vim.api.nvim_get_current_win()) then return end
    local target = (last_win and vim.api.nvim_win_is_valid(last_win)
                    and not is_bar_win(last_win)) and last_win or utils.find_editor_win()
    if not target then return end
    vim.schedule(function()
      -- Re-check: WinEnter also fires for the transient context switches
      -- other code makes (nvim_win_call, nvim_eval_statusline{winid=…}),
      -- and by now focus is back where it belongs. Bouncing regardless
      -- would yank the cursor out of whatever window — a drop-down of
      -- ours included — legitimately holds it.
      if not is_bar_win(vim.api.nvim_get_current_win()) then return end
      if vim.api.nvim_win_is_valid(target) then pcall(vim.api.nvim_set_current_win, target) end
    end)
  end,
})

-- Drop the carrier before :mksession runs in plugins/session.lua
-- (VimLeave), so a restored session never comes back with a stray
-- zero-height window.
vim.api.nvim_create_autocmd('VimLeavePre', {
  group    = group,
  callback = function()
    close_menu()
    for tab, _ in pairs(bars) do
      if vim.api.nvim_tabpage_is_valid(tab) then close_bar(tab) end
    end
    restore_tabline()
  end,
})

vim.api.nvim_create_user_command('TopbarToggle', function()
  user_off = not user_off
  if user_off then
    close_menu()
    for tab, _ in pairs(bars) do
      if vim.api.nvim_tabpage_is_valid(tab) then close_bar(tab) end
    end
    restore_tabline()
    vim.notify('Top menu bar off', vim.log.levels.INFO)
  else
    ensure()
    vim.notify('Top menu bar on', vim.log.levels.INFO)
  end
end, { desc = 'Toggle the top menu bar' })

-- Open a menu without the mouse: require('features.topbar').open('g').
-- Handy for a keyboard binding, and what the tests drive. Menu ids are
-- their <leader> prefix — s, c, d, g — plus 'o' for Other.
local function open_by_id(id)
  ensure()
  close_menu()
  -- segments are a by-product of drawing the tabline; build them now in
  -- case nothing has redrawn since the bar came up.
  if #segments == 0 then build_tabline() end
  for _, s in ipairs(segments) do
    if s.menu.id == id then
      toggle_menu(s)
      return true
    end
  end
  return false
end

return { ensure = ensure, is_bar_win = is_bar_win, open = open_by_id }

-- vim: ts=2 sts=2 sw=2 et
