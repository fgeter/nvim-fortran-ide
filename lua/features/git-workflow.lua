-- ============================================================
-- features/git-workflow.lua — Custom repository-level git workflow
--
-- Homegrown code (no plugin): lazygit launcher, commit/pull/push,
-- branch create/switch/delete/merge, discard-buffer-changes, the
-- diffview-driven review keymaps (<leader>gf/gv/gw/gh), and the remote-ahead
-- check (startup, :cd, periodic, and before every <leader>g* action).
--
-- Keymaps: <leader>g* — see the bottom of this file.
--
-- gitsigns (hunk-level operations, <leader>h*) is separate plugin
-- config in lua/plugins/gitsigns.lua.
-- ============================================================

-- `fresh = true` forces a live git query instead of trusting the cached
-- vim.g.git_branch. The cache is only updated by switch_branch/git_create_branch
-- and on VimEnter, so it goes stale after switching branches via lazygit or a
-- terminal — callers that compare against `current` to decide whether to act
-- (e.g. switch_branch's "already on this branch" guard) must pass true or they
-- can silently no-op against the wrong branch name.
local function current_branch(fresh)
  if not fresh and vim.g.git_branch then return vim.g.git_branch end
  local branch = vim.fn.system('git branch --show-current'):gsub('\n', '')
  -- On failure (not a repo, broken git) don't cache the error text as a
  -- "branch name" — it would show up in the statusline and every prompt.
  if vim.v.shell_error ~= 0 then
    return vim.g.git_branch or ''
  end
  vim.g.git_branch = branch
  return branch
end

local function list_branches(all)
  local branches = {}
  local cmd = all and "git branch --all --format='%(refname:short)'"
                   or "git branch --format='%(refname:short)'"
  local lines = vim.fn.systemlist(cmd)
  if vim.v.shell_error ~= 0 then
    vim.notify('git branch failed:\n' .. table.concat(lines, '\n'),
      vim.log.levels.WARN)
    return {}
  end
  for _, line in ipairs(lines) do
    line = line:match('^%s*(.-)%s*$')
    if line ~= '' then table.insert(branches, line) end
  end
  return branches
end

-- Bare `:checktime` only reloads buffers currently displayed in a window —
-- any buffer that's open but hidden (not visible in a split/tab right now)
-- is skipped and keeps showing stale content until manually closed and
-- reopened. Checking each loaded buffer individually reloads all of them.
local function checktime_all_buffers()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      vim.cmd('checktime ' .. buf)
    end
  end
end

-- ── lazygit ──────────────────────────────────────────────────
-- Full git UI launched in a dedicated terminal tab.
-- Closes automatically when you quit lazygit (q inside lazygit).
-- Functions use vim.system() (async, non-blocking) for operations
-- that may take time (pull, push) so Neovim's UI stays responsive.

if vim.g.loaded_lazygit then return end
vim.g.loaded_lazygit = true

-- Set true by any function below while one of its vim.ui.select/vim.ui.input
-- prompts is open. Neovim's cmdline can only serve one prompt at a time, so
-- check_remote_ahead's own confirm prompt checks this before popping up —
-- otherwise a background fetch finishing mid-commit steals the cmdline from
-- the commit-message prompt and the keystrokes/Enter go to the wrong one,
-- silently dropping the commit.
local git_ui_busy = false

-- Cached result of the last successful remote-ahead check. Read by
-- maybe_check_remote_on_keypress when the debounce skips a fresh fetch, so a
-- keypress shortly after a check (e.g. <leader>gR then <leader>gs within the
-- same 5-minute window) still surfaces what's already known instead of
-- silently reporting nothing. Reset to 0 after any pull.
local last_known_ahead = 0

-- Returns true if the current working directory is inside a git repo
local function is_git_repo()
  local result = vim.fn.systemlist(
    'git -C ' .. vim.fn.shellescape(vim.fn.getcwd()) .. ' rev-parse --is-inside-work-tree 2>/dev/null'
  )
  return result[1] == 'true'
end

-- Open lazygit in a new tab with a clean terminal buffer.
--
-- The menu bar takes the tabline row, so nothing shows that a new tab is
-- open: a winbar across the top of the lazygit window says what it is and
-- how to leave. When lazygit exits (q), the tab closes at once — before,
-- the terminal sat at "[Process exited 0]" until a second q, hence "qq".
-- A non-zero exit (lazygit missing, a crash) keeps the tab so the error
-- can be read; q then closes it.
local function open_lazygit()
  if not is_git_repo() then
    vim.notify('Not inside a Git repository.\nCurrent dir: ' .. vim.fn.getcwd(), vim.log.levels.WARN)
    return
  end
  vim.cmd('tabnew')
  vim.cmd('terminal lazygit')
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  vim.cmd('setlocal bufhidden=wipe nobuflisted nonumber norelativenumber signcolumn=no nocursorline')
  vim.wo[win].winbar = '%#DiagnosticWarn# ' .. (vim.g.have_nerd_font and '󰊢 ' or '') .. 'lazygit %*'
    .. '%#Comment#  q: quit and return to the editor  ·  Esc: close a lazygit popup  ·  ?: lazygit keys%*'
  vim.keymap.set('n', 'q', '<cmd>q<CR>', { buffer = buf, silent = true, nowait = true })
  vim.api.nvim_create_autocmd('TermClose', {
    buffer = buf, once = true,
    callback = function()
      local status = vim.v.event and vim.v.event.status or 0
      if status ~= 0 then
        vim.wo[win].winbar = '%#DiagnosticError# lazygit exited with status ' .. status
          .. ' %*%#Comment#  q: close this tab%*'
        return
      end
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then return end
        -- Wiping the buffer closes its window, and with it the tab. If it
        -- was the only tab, put an empty buffer in the window instead.
        if #vim.api.nvim_list_tabpages() == 1 and vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
          vim.wo[win].winbar = ''
        end
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end)
    end,
  })
  vim.cmd('startinsert')
end

-- Commit: choose which files to stage then enter a message.
-- Uses vim.fn.system (blocking) because the git add + commit is instant.
local function git_commit()
  if not is_git_repo() then return end
  -- `git status --porcelain` covers staged, unstaged, and untracked changes
  -- in one pass. Using `git diff --name-only` alone (as before) missed
  -- changes already staged via `git add` or gitsigns' <leader>hs, so a fully
  -- staged file looked like "nothing to commit" and was silently skipped.
  -- -z: NUL-separated and never quoted, so names with spaces or other
  -- special characters arrive as they are (without it git wraps them in
  -- quotes and `git add` then fails). A rename or copy is two entries, the
  -- new name then the old one. vim.system, because vim.fn.system turns the
  -- NULs into another byte.
  local files = {}
  local res = vim.system({ 'git', 'status', '--porcelain', '-z' }, { text = true }):wait()
  local entries = vim.split(res.code == 0 and res.stdout or '', '\0', { plain = true })
  local i = 1
  while i <= #entries do
    local status, name = entries[i]:match('^(..) (.+)$')
    if status and name then
      table.insert(files, { name = name, status = (status:gsub('%s', '')) })
      if status:find('[RC]') then i = i + 1 end   -- skip the old name
    end
    i = i + 1
  end
  if #files == 0 then
    vim.notify('No changes to commit', vim.log.levels.INFO)
    return
  end
  -- The checklist (core/checklist.lua), every file ticked to start with:
  -- <CR> commits the lot, as "Commit All Changes" did; untick what should
  -- stay out. It used to be one file or all of them, nothing in between.
  local items = {}
  local width = 0
  for _, f in ipairs(files) do width = math.max(width, #f.status) end
  for _, f in ipairs(files) do
    table.insert(items, {
      label = f.status .. (' '):rep(width - #f.status + 2) .. f.name,
      name = f.name, selected = true,
    })
  end
  git_ui_busy = true
  require('core.checklist').open {
    title      = 'Commit: files to include',
    items      = items,
    action     = function(n)
      return n == #items and ('Commit all ' .. n) or ('Commit ' .. n .. ' selected')
    end,
    action_key = 'm',
    action_hl  = 'Function',
    on_cancel  = function() git_ui_busy = false end,
    on_confirm = function(chosen)
      local add_cmd
      if #chosen == #items then
        add_cmd = 'git add -A'
      else
        -- The names git reports are relative to the top of the repository:
        -- ':(top,literal)' makes `git add` read them that way from any
        -- working directory.
        local specs = {}
        for _, c in ipairs(chosen) do
          table.insert(specs, vim.fn.shellescape(':(top,literal)' .. c.name))
        end
        add_cmd = 'git add -- ' .. table.concat(specs, ' ')
      end
      vim.ui.input({ prompt = 'Commit message: ' }, function(msg)
        git_ui_busy = false
        if not msg or msg == '' then return end
        local out = vim.fn.system(add_cmd .. ' && git commit -m ' .. vim.fn.shellescape(msg) .. ' 2>&1')
        if vim.v.shell_error == 0 then
          vim.notify('Committed ' .. #chosen .. ' file' .. (#chosen == 1 and '' or 's'),
            vim.log.levels.INFO)
          checktime_all_buffers()
        else
          vim.notify('Commit failed:\n' .. out, vim.log.levels.ERROR)
        end
      end)
    end,
  }
end

-- Pull: async so a slow network doesn't freeze the UI. Explicit --no-rebase
-- so this doesn't depend on pull.rebase/pull.ff being configured — with no
-- default set, a plain `git pull` errors out ("need to specify how to
-- reconcile divergent branches") instead of pulling whenever two machines
-- have each committed since the last sync.
local function git_pull()
  if not is_git_repo() then return end
  vim.notify('Pulling…', vim.log.levels.INFO)
  vim.system({ 'git', 'pull', '--no-rebase' }, {}, function(result)
    vim.schedule(function()
      if result.code == 0 then
        vim.notify('Git pull successful', vim.log.levels.INFO)
        last_known_ahead = 0
        checktime_all_buffers()
      else
        vim.notify('Git pull failed:\n' .. (result.stderr or ''), vim.log.levels.ERROR)
      end
    end)
  end)
end

-- Push: async for the same reason as pull
local function git_push()
  if not is_git_repo() then return end
  -- dev and main are shared branches: ask first, No is the default (<CR> = No).
  local branch = vim.trim(vim.fn.system({ 'git', 'branch', '--show-current' }))
  if branch == 'dev' or branch == 'main' then
    local up = vim.trim(vim.fn.system({ 'git', 'rev-parse', '--abbrev-ref', '--symbolic-full-name', '@{upstream}' }))
    if vim.v.shell_error ~= 0 or up == '' then up = 'origin/' .. branch end
    local answer = vim.fn.confirm(('You are on %s. Push it to %s?'):format(branch, up), '&yes\n&No', 2, 'Warning')
    if answer ~= 1 then vim.notify('Push cancelled; nothing pushed', vim.log.levels.INFO) return end
  end
  vim.notify('Pushing…', vim.log.levels.INFO)
  vim.system({ 'git', 'push' }, {}, function(result)
    vim.schedule(function()
      if result.code == 0 then
        vim.notify('Git push successful', vim.log.levels.INFO)
      else
        vim.notify('Git push failed:\n' .. (result.stderr or ''), vim.log.levels.ERROR)
      end
    end)
  end)
end

-- ── Remote-ahead check ──────────────────────────────────────────
-- On entering a repo (startup or :cd), periodically, and right before any
-- <leader>g* action, fetches in the background and asks whether to pull
-- if origin has moved ahead. Fetch
-- failures (no network, working offline) are swallowed silently — this is
-- advisory and shouldn't nag when there's nothing to fetch from. The
-- keypress-triggered path is also debounced (5 min), so a check made just
-- before the other laptop's push lands can leave this laptop "stale" for
-- up to 5 minutes — <leader>gR (force_check_remote below) bypasses that
-- for exactly this "did I miss something" moment, and reports an outcome
-- either way instead of staying silent.
local remote_check_in_progress = false
local last_remote_check        = 0
local KEYPRESS_DEBOUNCE_SECS   = 5 * 60
local PERIODIC_INTERVAL_MS     = 20 * 60 * 1000

-- fn's own prompt (e.g. switch_branch's picker) may already be open when the
-- fetch resolves — a competing vim.ui.input here would steal the cmdline
-- from it, so wait for git_ui_busy to clear before asking. The confirm
-- dialog (core/confirm.lua), Yes the default: <CR> or y pulls; n, <Esc> or
-- <C-c> skip it. Gives up after ~30s and falls back to a
-- passive notify if git_ui_busy is somehow never released.
local function prompt_pull_when_free(branch, ahead, retries_left)
  retries_left = retries_left or 100
  if git_ui_busy then
    if retries_left <= 0 then
      vim.notify(
        ('origin/%s is %d commit(s) ahead — pull manually or press <leader>gR'):format(branch, ahead),
        vim.log.levels.WARN)
      return
    end
    vim.defer_fn(function() prompt_pull_when_free(branch, ahead, retries_left - 1) end, 300)
    return
  end
  git_ui_busy = true
  local answer = vim.fn.confirm(
    ('origin/%s is %d commit%s ahead.\nPull now?'):format(branch, ahead, ahead == 1 and '' or 's'),
    '&Yes, pull\n&No', 1, 'Question')
  git_ui_busy = false
  if answer == 1 then git_pull() end
end

local function check_remote_ahead(verbose)
  if remote_check_in_progress then
    if verbose then vim.notify('Remote check already in progress…', vim.log.levels.INFO) end
    return
  end
  -- Only a *manual* call (<leader>gR) bails here: it wants an immediate
  -- answer, and another prompt is already occupying the cmdline. Keypress-
  -- triggered calls run after fn (see with_remote_check below), so fn's own
  -- prompt has almost always already set git_ui_busy by this point — that's
  -- expected, not a reason to skip the fetch; prompt_pull_when_free just
  -- waits for fn's prompt to close before asking about the pull.
  if verbose and git_ui_busy then
    vim.notify('Another git prompt is open — finish that first', vim.log.levels.WARN)
    return
  end
  if not is_git_repo() then return end
  remote_check_in_progress = true
  last_remote_check = os.time()
  if verbose then vim.notify('Checking origin…', vim.log.levels.INFO) end
  -- Bounded and non-interactive: a fetch that waits for a password has no
  -- terminal to ask on, and one that never returned left
  -- remote_check_in_progress set, stopping every later check until restart.
  local fetch_env = vim.fn.environ()
  fetch_env.GIT_TERMINAL_PROMPT = '0'
  vim.system({ 'git', 'fetch' }, { timeout = 60000, env = fetch_env }, function(result)
    remote_check_in_progress = false
    if result.code ~= 0 then
      if verbose then
        vim.schedule(function()
          vim.notify('Fetch failed (offline?):\n' .. (result.stderr or ''), vim.log.levels.WARN)
        end)
      end
      return -- offline or no remote — stay quiet when not verbose
    end
    vim.schedule(function()
      local ahead = tonumber(vim.fn.systemlist('git rev-list --count HEAD..@{u}')[1])
      if not ahead then
        if verbose then vim.notify('No upstream configured for current branch', vim.log.levels.WARN) end
        return
      end
      last_known_ahead = ahead
      if ahead == 0 then
        if verbose then vim.notify('Up to date with origin', vim.log.levels.INFO) end
        return
      end
      prompt_pull_when_free(current_branch(true), ahead)
    end)
  end)
end

-- Debounced so mashing several <leader>g* keymaps in a row doesn't fire a
-- fetch on every single one; the periodic timer below runs unconditionally
-- on its own schedule instead. But debounced must not mean silent: if a
-- prior check (e.g. <leader>gR moments ago) already found origin ahead,
-- still surface that cached result here instead of skipping entirely.
local function maybe_check_remote_on_keypress()
  if os.time() - last_remote_check >= KEYPRESS_DEBOUNCE_SECS then
    check_remote_ahead()
  elseif last_known_ahead > 0 then
    prompt_pull_when_free(current_branch(true), last_known_ahead)
  end
end

-- Manual, debounce-free check for <leader>gR — always reports an outcome.
local function force_check_remote()
  check_remote_ahead(true)
end

-- Runs fn FIRST, then decides whether to kick off a background check —
-- deliberately in that order. fn sets git_ui_busy synchronously before its
-- first vim.ui.select/input call, with no async gap, so by the time this
-- checks whether to fetch, git_ui_busy already reflects reality: an
-- interactive fn skips the fetch entirely (retried on a later keypress),
-- and a non-interactive one (pull/push/lazygit) just gets checked right
-- after. The other order — check-then-fn, or worse, waiting for the check
-- to fully resolve before running fn — either leaves a race window where
-- the fetch starts before fn has claimed the cmdline, or delays fn's own
-- prompt with no visible feedback; both let stray keystrokes land in the
-- underlying buffer instead of fn's prompt.
local function with_remote_check(fn)
  return function(...)
    local result = fn(...)
    maybe_check_remote_on_keypress()
    return result
  end
end

local uv = vim.uv or vim.loop
local remote_check_timer = uv.new_timer()
remote_check_timer:start(PERIODIC_INTERVAL_MS, PERIODIC_INTERVAL_MS, function()
  vim.schedule(check_remote_ahead)
end)

-- ── Check on entering a repo ────────────────────────────────────
-- Run the same origin-ahead check (fetch → "pull now?" prompt) as soon as
-- a git repo becomes the working directory: once at startup when Neovim
-- was launched inside a repo, and again whenever :cd / neo-tree navigation
-- lands in a *different* repo than the one last checked. Keyed on the git
-- root rather than raw cwd so cd-ing between subdirectories of the same
-- repo doesn't re-fetch on every move — staying current within one repo is
-- already covered by the keypress debounce and the periodic timer above.
local last_checked_root = nil

local function git_root()
  local out = vim.fn.systemlist('git rev-parse --show-toplevel 2>/dev/null')
  if vim.v.shell_error ~= 0 or not out[1] or out[1] == '' then return nil end
  return out[1]
end

local function check_if_entered_new_repo()
  local root = git_root()
  if not root or root == last_checked_root then return end
  last_checked_root = root
  check_remote_ahead()
end

-- UIEnter (not VimEnter): it is guaranteed to fire after every VimEnter
-- handler, including session.lua's restore, so the check sees the final
-- startup cwd. It also never fires headless, where a pull prompt would
-- have nowhere to go.
vim.api.nvim_create_autocmd('UIEnter', {
  once     = true,
  callback = check_if_entered_new_repo,
})

vim.api.nvim_create_autocmd('DirChanged', {
  callback = check_if_entered_new_repo,
})

local function git_create_branch()
  if not is_git_repo() then return end
  git_ui_busy = true
  -- Git doesn't remember what a branch was cut from (the reflog says only
  -- "Created from HEAD"), so record it: branch.<name>.parent. Git moves or
  -- removes the whole branch.<name> section on `branch -m` / `branch -d`.
  local parent = current_branch(true)
  vim.ui.input({ prompt = 'New branch name (from ' .. (parent ~= '' and parent or 'HEAD') .. '): ' }, function(name)
    git_ui_busy = false
    if not name or name == '' then return end
    local out = vim.fn.system('git checkout -b ' .. vim.fn.shellescape(name) .. ' 2>&1')
    if vim.v.shell_error == 0 then
      if parent ~= '' then
        vim.fn.system({ 'git', 'config', 'branch.' .. name .. '.parent', parent })
      end
      vim.g.git_branch = name
      vim.notify('Created and switched to: ' .. name, vim.log.levels.INFO)
      checktime_all_buffers()
    else
      vim.notify('Failed to create branch:\n' .. out, vim.log.levels.ERROR)
    end
  end)
end

local function switch_branch()
  if not is_git_repo() then return end
  local branches = list_branches(true)
  local current  = current_branch(true)
  git_ui_busy = true
  vim.ui.select(branches, { prompt = 'Switch to branch (current: ' .. current .. '):' },
    function(choice)
      git_ui_busy = false
      if not choice then return end
      if choice == current then
        vim.notify('Already on: ' .. choice, vim.log.levels.INFO)
        return
      end
      vim.system({ 'git', 'checkout', choice }, {}, function(result)
        vim.schedule(function()
          if result.code == 0 then
            vim.g.git_branch = choice
            vim.notify('Switched to: ' .. choice, vim.log.levels.INFO)
            checktime_all_buffers()
          else
            vim.notify('Failed to switch branch:\n' .. (result.stderr or ''), vim.log.levels.ERROR)
          end
        end)
      end)
    end)
end

local function delete_branch()
  if not is_git_repo() then return end
  local branches = list_branches(false)
  local current  = current_branch(true)
  local deletable = vim.tbl_filter(function(b) return b ~= current end, branches)
  if #deletable == 0 then
    vim.notify('No other branches to delete.', vim.log.levels.WARN)
    return
  end
  git_ui_busy = true
  vim.ui.select(deletable, { prompt = 'Delete branch (current: ' .. current .. '):' },
    function(choice)
      if not choice then git_ui_busy = false; return end
      vim.fn.system('git branch -d ' .. vim.fn.shellescape(choice) .. ' 2>&1')
      if vim.v.shell_error == 0 then
        git_ui_busy = false
        vim.notify('Deleted: ' .. choice, vim.log.levels.INFO)
      else
        local force = vim.fn.confirm('Not fully merged. Force delete "' .. choice .. '"?',
          '&Yes\n&No', 2, 'Warning') == 1
        git_ui_busy = false
        if force then
          local out = vim.fn.system('git branch -D ' .. vim.fn.shellescape(choice) .. ' 2>&1')
          if vim.v.shell_error == 0 then
            vim.notify('Force deleted: ' .. choice, vim.log.levels.INFO)
          else
            vim.notify('Force delete failed:\n' .. out, vim.log.levels.ERROR)
          end
        end
      end
    end)
end

-- ── branch parent (<leader>gi / gI) ──────────────────────────
-- Git stores no "parent branch". Three sources, most to least direct:
--   1. branch.<name>.parent — recorded by <leader>gb (or set by hand);
--   2. the reflog's creation entry, when it names a branch ("Created from
--      dev"; `git switch -c x dev`). "Created from HEAD" tells nothing;
--   3. history: among all local and remote-tracking branches, the one whose
--      tip is the closest ancestor of this branch (fewest commits on this
--      branch since). Branches already containing this one (children, or
--      where it was merged) are listed apart: they can't be its parent.
local function git_lines(args)
  local r = vim.system(vim.list_extend({ 'git' }, args), { text = true }):wait()
  if r.code ~= 0 then return nil end
  local t = {}
  for l in (r.stdout or ''):gmatch('[^\n]+') do t[#t + 1] = l end
  return t
end

local function ahead_behind(a, b)   -- commits only in a, only in b
  local o = git_lines({ 'rev-list', '--left-right', '--count', a .. '...' .. b })
  if not o or not o[1] then return nil end
  local l, r = o[1]:match('^(%d+)%s+(%d+)$')
  return tonumber(l), tonumber(r)
end

local function names_list(t, max)
  max = max or 6
  local s = table.concat(vim.list_slice(t, 1, max), ', ')
  if #t > max then s = s .. (' (+%d more)'):format(#t - max) end
  return s
end

local function show_branch_parent(branch)
  local ref = 'refs/heads/' .. branch
  local out = {}
  local function add(s) out[#out + 1] = s end

  -- 0. upstream (what pull/push use), with the remote's repository
  local up = git_lines({ 'rev-parse', '--abbrev-ref', '--symbolic-full-name', branch .. '@{upstream}' })
  up = up and up[1]
  if up then
    local remote = git_lines({ 'config', '--get', 'branch.' .. branch .. '.remote' })
    local url = remote and git_lines({ 'remote', 'get-url', remote[1] })
    local repo = url and url[1]:gsub('%.git$', ''):match('([^/:]+/[^/:]+)$')
    local mine, theirs = ahead_behind(ref, 'refs/remotes/' .. up)
    local state
    if not mine then state = 'gone on the remote (deleted?)'
    elseif mine == 0 and theirs == 0 then state = 'in sync'
    else state = ('%d to push, %d to pull'):format(mine, theirs) end
    add(('Upstream:         %s%s  (%s)'):format(up, repo and (' = ' .. repo) or '', state))
  else
    local same = git_lines({ 'for-each-ref', '--format=%(refname:short)', 'refs/remotes/*/' .. branch })
    if same and #same > 0 then
      add('Upstream:         none set (but ' .. table.concat(same, ', ') .. ' exists)')
    else
      add('Upstream:         none (not pushed yet)')
    end
  end

  -- 1. recorded
  local rec = git_lines({ 'config', '--get', 'branch.' .. branch .. '.parent' })
  rec = rec and rec[1]
  if rec then
    local pb, mine = ahead_behind(rec, ref)
    if pb then
      add(('Recorded parent:  %s  (%s has %d commit(s) of its own; %s has %d newer)')
        :format(rec, branch, mine, rec, pb))
    else
      add('Recorded parent:  ' .. rec .. '  (no longer exists)')
    end
  else
    add('Recorded parent:  none (branch not created with <leader>gb)')
  end

  -- 2. reflog
  local rl = git_lines({ 'reflog', 'show', '--date=format:%Y-%m-%d %H:%M',
    '--format=%gd%x09%gs', ref }) or {}
  if #rl > 0 then
    local gd, gs = rl[#rl]:match('^(.-)\t(.*)$')
    local when = gd and gd:match('@{(.-)}') or '?'
    local from = gs and gs:match('^branch: Created from (.+)$')
    if from and from:match('^%x+$') and #from >= 40 then from = from:sub(1, 9) end
    if from and from ~= 'HEAD' then
      add(('Created from:     %s  (%s)'):format(from, when))
    elseif from then
      add(('Created:          %s, from whatever was checked out (reflog says only "HEAD")'):format(when))
    else
      add(('Oldest reflog:    %s  %s'):format(when, gs or ''))
    end
  end

  -- 3. history
  local refs = git_lines({ 'for-each-ref', '--format=%(objectname) %(refname)',
    'refs/heads', 'refs/remotes' }) or {}
  local by_hash, order = {}, {}
  for _, l in ipairs(refs) do
    local h, full = l:match('^(%x+) (.+)$')
    if full and not full:match('/HEAD$') then
      local short, remote = full:match('^refs/heads/(.+)$'), false
      if not short then short, remote = full:match('^refs/remotes/(.+)$'), true end
      local same = short == branch or (remote and short:match('^[^/]+/(.+)$') == branch)
      if short and not same then
        if not by_hash[h] then by_hash[h] = { local_ = {}, remote = {} }; order[#order + 1] = h end
        table.insert(remote and by_hash[h].remote or by_hash[h].local_, short)
      end
    end
  end
  -- Every branch that shares the nearest fork point is a candidate (a branch
  -- cut from dev, when dev has since moved on, ties with every other branch
  -- that also passed through that commit). Local branches first, then by how
  -- little each has moved on since: (+0) means its tip IS the fork point.
  local cands, best_mine, contains = {}, math.huge, {}
  for _, h in ipairs(order) do
    local theirs, mine = ahead_behind(h, ref)
    if theirs then
      if mine == 0 and theirs > 0 then
        vim.list_extend(contains, by_hash[h].local_)
        vim.list_extend(contains, by_hash[h].remote)
      else
        if mine < best_mine then best_mine = mine end
        for _, n in ipairs(by_hash[h].local_) do cands[#cands + 1] = { n = n, mine = mine, theirs = theirs, loc = 1, h = h } end
        for _, n in ipairs(by_hash[h].remote) do cands[#cands + 1] = { n = n, mine = mine, theirs = theirs, loc = 2, h = h } end
      end
    end
  end
  local best = vim.tbl_filter(function(c) return c.mine == best_mine end, cands)
  table.sort(best, function(a, b)
    if a.loc ~= b.loc then return a.loc < b.loc end
    if a.theirs ~= b.theirs then return a.theirs < b.theirs end
    return a.n < b.n
  end)
  if #best > 0 then
    local mb = git_lines({ 'merge-base', best[1].h, ref })
    local fp = mb and git_lines({ 'log', '-1', '--date=short', '--format=%h %ad %s', mb[1] })
    add(('Forked at:        %s'):format(fp and fp[1] or '?'))
    add(('                  %s has %d commit(s) of its own since then'):format(branch, best_mine))
    local labels = vim.tbl_map(function(c)
      return c.theirs > 0 and ('%s (+%d)'):format(c.n, c.theirs) or c.n
    end, best)
    add('Branches with that commit: ' .. names_list(labels, 8))
    add('                  (+N = commits that branch has added since)')
  else
    add('Forked at:        no other branch shares history with it')
  end
  if #contains > 0 then
    add('Already contain it: ' .. names_list(contains))
  end
  -- A float that stays until dismissed (a notification vanishes too soon to
  -- read). Close: q, Esc or Enter, or by leaving the window.
  out[#out + 1] = ''
  out[#out + 1] = 'q / Esc / Enter: close'
  local width = 0
  for _, l in ipairs(out) do width = math.max(width, vim.fn.strdisplaywidth(l)) end
  width = math.min(width + 1, vim.o.columns - 4)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, out)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = 'wipe'
  local rows = 0
  for _, l in ipairs(out) do rows = rows + math.max(1, math.ceil(vim.fn.strdisplaywidth(l) / width)) end
  local h = math.min(rows, vim.o.lines - 4)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded',
    width = width, height = h,
    row = math.max(1, math.floor((vim.o.lines - h) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
    title = ' Parent of ' .. branch .. ' ', title_pos = 'center',
  })
  vim.wo[win].wrap = true
  local ns = vim.api.nvim_create_namespace('git-branch-parent')
  for i, l in ipairs(out) do
    local e = l:find(':', 1, true)
    if e and l:match('^%u') then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = e, hl_group = 'Title' })
    elseif l:match('^%s') or l:match('^q / Esc') then
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = #l, hl_group = 'Comment' })
    end
  end
  local function close() if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end end
  local o = { buffer = buf, nowait = true, silent = true }
  for _, k in ipairs({ 'q', '<Esc>', '<CR>' }) do vim.keymap.set({ 'n', 'i' }, k, close, o) end
  vim.api.nvim_create_autocmd('WinLeave', { buffer = buf, once = true, callback = close })
  -- Typing (Vim keys off) must not land in a file window: stay in normal mode here.
  vim.cmd('stopinsert')
end

local function branch_parent_current()
  if not is_git_repo() then return end
  local b = current_branch(true)
  if b == '' then vim.notify('Detached HEAD: no branch', vim.log.levels.WARN); return end
  show_branch_parent(b)
end

local function branch_parent_pick()
  if not is_git_repo() then return end
  local current = current_branch(true)
  local branches = list_branches(false)
  table.sort(branches, function(a, b)
    if a == current then return true elseif b == current then return false end
    return a < b
  end)
  git_ui_busy = true
  vim.ui.select(branches, { prompt = 'Show the parent of branch:' }, function(choice)
    git_ui_busy = false
    if choice then show_branch_parent(choice) end
  end)
end

local function merge_branch()
  if not is_git_repo() then return end
  local branches = list_branches(true)
  local current  = current_branch(true)
  local mergeable = vim.tbl_filter(function(b) return b ~= current end, branches)
  git_ui_busy = true
  vim.ui.select(mergeable, { prompt = 'Merge into "' .. current .. '":' },
    function(choice)
      git_ui_busy = false
      if not choice then return end
      local out = vim.fn.system('git merge ' .. vim.fn.shellescape(choice) .. ' 2>&1')
      if vim.v.shell_error == 0 then
        vim.notify('Merged ' .. choice, vim.log.levels.INFO)
        checktime_all_buffers()
      else
        vim.notify('Merge failed:\n' .. out, vim.log.levels.ERROR)
      end
    end)
end

-- Discards all changes (staged and unstaged) to the file behind the current
-- buffer, restoring it to HEAD. Destructive, so it requires confirmation and
-- refuses to run against an untracked file (there is no HEAD copy to restore
-- to — deleting it would be a different, more destructive operation).
local function discard_buffer_changes()
  if not is_git_repo() then return end
  local file = vim.fn.expand('%:p')
  if file == '' then
    vim.notify('No file in current buffer', vim.log.levels.WARN)
    return
  end
  local status = vim.fn.system('git status --porcelain -- ' .. vim.fn.shellescape(file))
  if status == '' then
    vim.notify('No changes to discard in this file', vim.log.levels.INFO)
    return
  end
  if status:match('^%?%?') then
    vim.notify('File is untracked — discard does not apply (delete it manually if intended)',
      vim.log.levels.WARN)
    return
  end
  local shortname = vim.fn.fnamemodify(file, ':t')
  git_ui_busy = true
  local discard = vim.fn.confirm('Discard ALL changes in ' .. shortname .. '?',
    '&Yes\n&No', 2, 'Warning') == 1
  git_ui_busy = false
  if not discard then return end
  local out = vim.fn.system('git checkout HEAD -- ' .. vim.fn.shellescape(file) .. ' 2>&1')
  if vim.v.shell_error == 0 then
    vim.notify('Discarded changes in: ' .. shortname, vim.log.levels.INFO)
    vim.cmd('edit!')
  else
    vim.notify('Failed to discard changes:\n' .. out, vim.log.levels.ERROR)
  end
end

-- ── Diff / review (diffview.nvim) ──────────────────────────────
-- The review engine is diffview.nvim (plugins/diffview.lua): native
-- side-by-side diff mode — do/dp still move hunks, ]c/[c still jump —
-- plus a persistent file panel, rename/binary handling, per-file
-- history, and q to close the whole review tab. The pickers below feed
-- it the same branch/ref choices the old hand-rolled workflow used
-- (that ~300-line quickfix-walk machinery was replaced by diffview).

-- Offer a branch picker plus a "type a ref…" option (HEAD^1 for
-- post-merge review, HEAD~2, a commit SHA, …), then call open(ref).
local function pick_ref_then(open)
  local current  = current_branch(true)
  local branches = vim.tbl_filter(function(b) return b ~= current end, list_branches(true))
  local type_ref = 'Type a ref… (e.g. HEAD^1, HEAD~2, a commit SHA)'
  table.insert(branches, type_ref)
  git_ui_busy = true
  vim.ui.select(branches, { prompt = 'Diff against branch/ref:' }, function(choice)
    if not choice then git_ui_busy = false; return end
    if choice == type_ref then
      vim.ui.input({ prompt = 'Git ref: ', default = 'HEAD^1' }, function(ref)
        git_ui_busy = false
        if ref and ref ~= '' then open(ref) end
      end)
    else
      git_ui_busy = false
      open(choice)
    end
  end)
end

-- Diff only the current file against a picked branch/ref.
local function diff_file_against_ref()
  if not is_git_repo() then return end
  local file = vim.fn.expand('%:p')
  if file == '' then
    vim.notify('No file in current buffer', vim.log.levels.WARN)
    return
  end
  pick_ref_then(function(ref)
    vim.cmd('DiffviewOpen ' .. vim.fn.fnameescape(ref) .. ' -- ' .. vim.fn.fnameescape(file))
  end)
end

-- Review every file changed against a picked branch/ref in one tab.
-- Tip: for what a merge just brought in, pick "type a ref" and enter
-- HEAD^1..HEAD (a range diffs two commits; a plain ref diffs against
-- the working tree).
local function review_changes_against_ref()
  if not is_git_repo() then return end
  pick_ref_then(function(ref)
    vim.cmd('DiffviewOpen ' .. vim.fn.fnameescape(ref))
  end)
end

-- Review the current working-tree changes (staged + unstaged vs HEAD).
local function review_working_tree()
  if not is_git_repo() then return end
  vim.cmd('DiffviewOpen')
end

-- History of the current file (normal) or the selected lines (visual):
-- every commit that touched it, each openable as a diff.
local function file_history()
  if not is_git_repo() then return end
  vim.cmd('DiffviewFileHistory %')
end

local function range_history()
  if not is_git_repo() then return end
  -- Leave visual mode first so '< and '> are set for the range form.
  vim.cmd([[execute "normal! \<Esc>"]])
  vim.cmd("'<,'>DiffviewFileHistory")
end

-- ── Git keymaps ───────────────────────────────────────────────
-- Every <leader>g* action is wrapped with with_remote_check so pressing any
-- of them also triggers the debounced origin-ahead check above.
vim.keymap.set('n', '<leader>gg', with_remote_check(open_lazygit),      { desc = 'Git: open lazygit' })
vim.keymap.set('n', '<leader>gc', with_remote_check(git_commit),        { desc = 'Git: commit' })
vim.keymap.set('n', '<leader>gb', with_remote_check(git_create_branch), { desc = 'Git: create branch' })
vim.keymap.set('n', '<leader>gp', with_remote_check(git_pull),          { desc = 'Git: pull' })
vim.keymap.set('n', '<leader>gP', with_remote_check(git_push),          { desc = 'Git: push' })
vim.keymap.set('n', '<leader>gs', with_remote_check(switch_branch),     { desc = 'Git: switch branch' })
vim.keymap.set('n', '<leader>gd', with_remote_check(delete_branch),     { desc = 'Git: delete branch' })
vim.keymap.set('n', '<leader>gm', with_remote_check(merge_branch),      { desc = 'Git: merge branch' })
vim.keymap.set('n', '<leader>gi', branch_parent_current,               { desc = "Git: this branch's parent" })
vim.keymap.set('n', '<leader>gI', branch_parent_pick,                  { desc = 'Git: parent of a branch…' })
vim.keymap.set('n', '<leader>gf', with_remote_check(diff_file_against_ref), { desc = 'Git: diff current file against branch/ref (diffview; do/dp to pull hunks)' })
vim.keymap.set('n', '<leader>gv', with_remote_check(review_changes_against_ref), { desc = 'Git: review all changes against branch/ref (diffview)' })
vim.keymap.set('n', '<leader>gw', with_remote_check(review_working_tree), { desc = 'Git: review working-tree changes (diffview)' })
vim.keymap.set('n', '<leader>gh', with_remote_check(file_history), { desc = 'Git: file history (diffview)' })
vim.keymap.set('v', '<leader>gh', range_history, { desc = 'Git: history of selected lines (diffview)' })
vim.keymap.set('n', '<leader>gx', with_remote_check(discard_buffer_changes), { desc = 'Git: discard changes in buffer' })
vim.keymap.set('n', '<leader>gR', force_check_remote, { desc = 'Git: check if origin is ahead (bypasses debounce)' })
