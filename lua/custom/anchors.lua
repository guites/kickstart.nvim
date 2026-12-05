-- Private code anchors, tied to a git commit.
--
-- An anchor records the commit HEAD pointed at, the file path and line range
-- in THAT commit, the snippet text and a note. A local ref refs/anchors/<id>
-- keeps the commit alive (a rebase or squash can't let `git gc` drop it), and
-- `git push` never sends refs/anchors/*, so nobody else sees it. The metadata
-- lives in stdpath('data')/anchors.json, outside every repository.
--
-- From an anchor you can always:
--   * open the original  -> `git show <sha>:<path>`, snippet highlighted
--   * jump to it today   -> snippet located in the working tree by content
--   * see what happened  -> `git log -p --reverse -S<line> <sha>..HEAD`

local M = {}

local data_file = vim.fn.stdpath 'data' .. '/anchors.json'
local ns = vim.api.nvim_create_namespace 'anchors'

-- storage -------------------------------------------------------------------

local function load()
  local f = io.open(data_file, 'r')
  if not f then
    return {}
  end
  local ok, data = pcall(vim.json.decode, f:read '*a')
  f:close()
  return (ok and type(data) == 'table') and data or {}
end

local function save(list)
  vim.fn.mkdir(vim.fs.dirname(data_file), 'p')
  local f = assert(io.open(data_file, 'w'))
  f:write(vim.json.encode(list))
  f:close()
end

local function update(anchor)
  local list = load()
  for i, a in ipairs(list) do
    if a.id == anchor.id then
      list[i] = anchor
    end
  end
  save(list)
end

-- git -----------------------------------------------------------------------

local function git(dir, args)
  local out = vim.fn.systemlist(vim.list_extend({ 'git', '-C', dir }, args))
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return out
end

local function repo_of(dir)
  local root = git(dir, { 'rev-parse', '--show-toplevel' })
  local common = git(dir, { 'rev-parse', '--path-format=absolute', '--git-common-dir' })
  if not root or not common then
    return nil
  end
  return { root = root[1], id = vim.fs.normalize(common[1]) }
end

-- Worktree to run git in: the current one if it belongs to the anchor's repo
-- (refs and objects are shared between worktrees), else the one it came from.
local function root_for(anchor)
  local cur = repo_of(vim.fn.getcwd())
  if cur and cur.id == anchor.repo then
    return cur.root
  end
  return anchor.root
end

-- matching ------------------------------------------------------------------

local function norm(s)
  s = s:gsub('%s+', ' ')
  s = s:gsub('^ ', '')
  s = s:gsub(' $', '')
  return s
end

local function snippet_of(lines)
  local out = {}
  for _, l in ipairs(lines) do
    local n = norm(l)
    if n ~= '' then
      out[#out + 1] = n
    end
  end
  return out
end

-- Best window of non-empty lines aligned with the snippet; nil when fewer than
-- `min_ratio` of its lines match. Returns first_line, last_line, exact.
local function locate(file_lines, snippet, hint, min_ratio)
  local n = #snippet
  if n == 0 then
    return nil
  end
  local normed, idx = {}, {}
  for i, l in ipairs(file_lines) do
    normed[i] = norm(l)
    if normed[i] ~= '' then
      idx[#idx + 1] = i
    end
  end
  local best, best_score, best_dist = nil, 0, math.huge
  for s = 1, #idx do
    local score = 0
    for k = 1, n do
      local j = idx[s + k - 1]
      if j and normed[j] == snippet[k] then
        score = score + 1
      end
    end
    if score > 0 then
      local dist = math.abs(idx[s] - (hint or 0))
      if score > best_score or (score == best_score and dist < best_dist) then
        best, best_score, best_dist = s, score, dist
      end
    end
  end
  if not best or best_score < math.ceil(n * (min_ratio or 0.5)) then
    return nil
  end
  return idx[best], idx[math.min(best + n - 1, #idx)], best_score == n
end

local function read_lines(abs)
  local buf = vim.fn.bufnr(abs)
  if buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  if vim.fn.filereadable(abs) == 1 then
    return vim.fn.readfile(abs)
  end
  return nil
end

local function longest(lines)
  local best = ''
  for _, l in ipairs(lines) do
    local t = vim.trim(l)
    if #t > #best then
      best = t
    end
  end
  return best ~= '' and best or nil
end

-- Where the snippet is in today's working tree (nil when it can't be found).
-- `track` is the text last seen there, so gradual drift is followed; the
-- original `snippet` from the commit is never overwritten.
local function find_now(anchor, opts)
  local root = root_for(anchor)
  local function try(rel, hint)
    local lines = read_lines(root .. '/' .. rel)
    if not lines then
      return nil
    end
    for _, snip in ipairs { anchor.track or anchor.snippet, anchor.snippet } do
      local first, last = locate(lines, snip, hint)
      if first then
        return {
          abs = root .. '/' .. rel,
          rel = rel,
          first = first,
          last = last,
          text = snippet_of(vim.list_slice(lines, first, last)),
        }
      end
    end
  end

  local seen = anchor.seen_path or anchor.path
  local hit = try(seen, anchor.seen_line or anchor.line1)
  if not hit and seen ~= anchor.path then
    hit = try(anchor.path, anchor.line1)
  end
  if not hit and not (opts and opts.local_only) and anchor.probe then
    for _, rel in ipairs(git(root, { 'grep', '-l', '-F', '-e', anchor.probe }) or {}) do
      hit = try(rel)
      if hit then
        break
      end
    end
  end
  return hit
end

local function short(sha)
  return sha:sub(1, 9)
end

-- scratch buffers -----------------------------------------------------------

local function scratch(name, lines, ft)
  local buf = vim.fn.bufnr(name)
  if buf == -1 then
    buf = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_name(buf, name)
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  if ft then
    vim.bo[buf].filetype = ft
  end
  vim.api.nvim_set_current_buf(buf)
  return buf
end

local function original_lines(anchor)
  return git(root_for(anchor), { 'show', anchor.sha .. ':' .. anchor.path })
end

-- actions -------------------------------------------------------------------

function M.open_original(anchor)
  local lines = original_lines(anchor)
  if not lines then
    vim.notify(('Anchor: %s:%s is unreadable (was refs/anchors/%s deleted?)'):format(short(anchor.sha), anchor.path, anchor.id), vim.log.levels.ERROR)
    return
  end
  local buf = scratch(('anchor://%s/%s'):format(short(anchor.sha), anchor.path), lines, vim.filetype.match { filename = anchor.path })
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, ns, anchor.line1 - 1, 0, {
    end_row = anchor.line2 - 1,
    end_col = #lines[anchor.line2],
    hl_group = 'Visual',
    hl_eol = true,
  })
  vim.api.nvim_buf_set_extmark(buf, ns, anchor.line1 - 1, 0, {
    virt_lines = { { { ('⚓ %s  (%s, %s)'):format(anchor.note, short(anchor.sha), anchor.created), 'DiagnosticHint' } } },
    virt_lines_above = true,
  })
  vim.api.nvim_win_set_cursor(0, { anchor.line1, 0 })
  vim.cmd 'normal! zz'
end

function M.history(anchor)
  local root = root_for(anchor)
  local range = anchor.sha .. '..HEAD'
  local log = git(root, { 'log', '-p', '--reverse', '-S' .. anchor.probe, range, '--' }) or {}
  local header = {
    ('# ⚓ %s'):format(anchor.note),
    ('# anchored at %s %s:%d-%d'):format(short(anchor.sha), anchor.path, anchor.line1, anchor.line2),
    ('# commits in %s that added or removed: %s'):format(range, anchor.probe),
    '# (git log -p --reverse -S<that line> ' .. range .. ')',
    '',
  }
  if #log == 0 then
    local file_log = git(root, { 'log', '--reverse', '--format=%h %ad %an  %s', '--date=short', '--name-status', range, '--', anchor.path }) or {}
    header[#header + 1] = '# No commit removed or moved that line. Commits touching the original file since then:'
    header[#header + 1] = ''
    log = #file_log > 0 and file_log or { '# none: the snippet is unchanged since the anchor (or the anchor commit is not an ancestor of HEAD)' }
  end
  scratch(('anchor-history://%s'):format(anchor.id), vim.list_extend(header, log), 'git')
end

function M.jump(anchor)
  local hit = find_now(anchor)
  if not hit then
    vim.notify(('Anchor "%s" is gone from the working tree: showing it at %s. <leader>ah for what happened.'):format(anchor.note, short(anchor.sha)), vim.log.levels.WARN)
    M.open_original(anchor)
    return
  end
  anchor.seen_path, anchor.seen_line, anchor.track = hit.rel, hit.first, hit.text
  update(anchor)
  vim.cmd.edit(vim.fn.fnameescape(hit.abs))
  vim.api.nvim_win_set_cursor(0, { hit.first, 0 })
  vim.cmd 'normal! zz'
  if not vim.deep_equal(hit.text, anchor.snippet) then
    vim.notify(('Anchor: the snippet changed since %s (<leader>ao original, <leader>ah history)'):format(short(anchor.sha)), vim.log.levels.INFO)
  end
end

function M.delete(anchor)
  git(root_for(anchor), { 'update-ref', '-d', 'refs/anchors/' .. anchor.id })
  save(vim.tbl_filter(function(a)
    return a.id ~= anchor.id
  end, load()))
  M.decorate()
end

function M.add(line1, line2, note)
  local buf = vim.api.nvim_get_current_buf()
  local abs = vim.api.nvim_buf_get_name(buf)
  local repo = abs ~= '' and repo_of(vim.fs.dirname(abs))
  if not repo then
    vim.notify('Anchor: buffer is not a file inside a git repo', vim.log.levels.WARN)
    return
  end
  local rel = abs:sub(#repo.root + 2)
  local raw = vim.api.nvim_buf_get_lines(buf, line1 - 1, line2, false)
  local snippet = snippet_of(raw)
  if #snippet == 0 then
    vim.notify('Anchor: select some non-blank lines', vim.log.levels.WARN)
    return
  end

  -- Pin to HEAD: the range must exist, unchanged, in the committed file.
  local sha = (git(repo.root, { 'rev-parse', 'HEAD' }) or {})[1]
  local committed = sha and git(repo.root, { 'show', sha .. ':' .. rel })
  local h1, h2 = nil, nil
  if committed then
    h1, h2 = locate(committed, snippet, line1, 1)
  end
  if not h1 then
    vim.notify('Anchor: these lines are not in HEAD yet (uncommitted or unsaved). Commit them first, or anchor committed code.', vim.log.levels.WARN)
    return
  end

  local function store(text)
    if not text or text == '' then
      return
    end
    local id = os.date '%Y%m%d%H%M%S' .. '-' .. tostring(math.random(100000, 999999))
    if not git(repo.root, { 'update-ref', 'refs/anchors/' .. id, sha }) then
      vim.notify('Anchor: could not create refs/anchors/' .. id, vim.log.levels.ERROR)
      return
    end
    local list = load()
    list[#list + 1] = {
      id = id,
      repo = repo.id,
      root = repo.root,
      sha = sha,
      path = rel,
      line1 = h1,
      line2 = h2,
      snippet = snippet,
      probe = longest(raw),
      note = text,
      created = os.date '%Y-%m-%d',
    }
    save(list)
    M.decorate(buf)
    if #snippet == 1 and #snippet[1] < 25 then
      vim.notify('Anchor: a single short line is ambiguous; select 2–5 lines for a sturdier anchor', vim.log.levels.INFO)
    end
  end

  if note and note ~= '' then
    store(note)
  else
    vim.ui.input({ prompt = ('Anchor note (@%s): '):format(short(sha)) }, store)
  end
end

-- decorations ---------------------------------------------------------------

function M.decorate(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local abs = vim.api.nvim_buf_get_name(buf)
  if abs == '' or vim.bo[buf].buftype ~= '' then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local repo = repo_of(vim.fs.dirname(abs))
  if not repo then
    return
  end
  local rel = abs:sub(#repo.root + 2)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for _, a in ipairs(load()) do
    if a.repo == repo.id and (a.seen_path or a.path) == rel then
      local first = locate(lines, a.track or a.snippet, a.seen_line or a.line1)
      if first then
        vim.api.nvim_buf_set_extmark(buf, ns, first - 1, 0, {
          sign_text = '⚓',
          sign_hl_group = 'DiagnosticHint',
          virt_text = { { ('  ⚓ %s @%s'):format(a.note, a.sha:sub(1, 7)), 'DiagnosticHint' } },
          virt_text_pos = 'eol',
        })
      end
    end
  end
end

-- anchor under the cursor in the current buffer (for <leader>ao / <leader>ah)
local function anchor_here()
  local buf = vim.api.nvim_get_current_buf()
  local abs = vim.api.nvim_buf_get_name(buf)
  local row = vim.fn.line '.'
  local anchor_id = abs:match '^anchor%-history://(.+)$'
  local repo = repo_of(vim.fn.getcwd())
  local best, best_dist = nil, math.huge
  for _, a in ipairs(load()) do
    if anchor_id and a.id == anchor_id then
      return a
    end
    if repo and a.repo == repo.id then
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local first, last = locate(lines, a.track or a.snippet, a.seen_line or a.line1)
      if first then
        local dist = (row >= first and row <= last) and 0 or math.min(math.abs(row - first), math.abs(row - last))
        if dist < best_dist then
          best, best_dist = a, dist
        end
      end
    end
  end
  return best
end

-- picker --------------------------------------------------------------------

function M.pick(all_repos)
  local repo = repo_of(vim.fn.getcwd())
  local items = {}
  for _, a in ipairs(load()) do
    if all_repos or (repo and a.repo == repo.id) then
      items[#items + 1] = a
    end
  end
  if #items == 0 then
    vim.notify('No anchors' .. (all_repos and '' or ' in this repo (:Anchors! lists all)'), vim.log.levels.INFO)
    return
  end

  local pickers = require 'telescope.pickers'
  local finders = require 'telescope.finders'
  local previewers = require 'telescope.previewers'
  local conf = require('telescope.config').values
  local actions = require 'telescope.actions'
  local state = require 'telescope.actions.state'

  local function with_selected(bufnr, fn)
    return function()
      local e = state.get_selected_entry()
      actions.close(bufnr)
      if e then
        fn(e.value)
      end
    end
  end

  local previewer = previewers.new_buffer_previewer {
    title = 'Anchor',
    define_preview = function(self, entry)
      local a, hit = entry.value, entry.hit
      local lines = hit and read_lines(hit.abs) or original_lines(a) or { '(unreadable)' }
      local first, last = (hit and hit.first or a.line1), (hit and hit.last or a.line2)
      vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, lines)
      local ft = vim.filetype.match { filename = hit and hit.rel or a.path }
      if ft then
        vim.bo[self.state.bufnr].filetype = ft
      end
      for l = first, math.min(last, #lines) do
        vim.api.nvim_buf_add_highlight(self.state.bufnr, ns, 'Visual', l - 1, 0, -1)
      end
      vim.api.nvim_win_call(self.state.winid, function()
        pcall(vim.api.nvim_win_set_cursor, 0, { first, 0 })
        vim.cmd 'normal! zz'
      end)
    end,
  }

  local function open()
    pickers
      .new({}, {
        prompt_title = 'Anchors  (<CR> jump · <C-o> original · <C-g> history · <C-d> delete)',
        finder = finders.new_table {
          results = items,
          entry_maker = function(a)
            local hit = find_now(a, { local_only = true })
            local status
            if not hit then
              status = 'gone? (<CR> searches the repo)'
            elseif vim.deep_equal(hit.text, a.snippet) then
              status = hit.rel .. ':' .. hit.first
            else
              status = hit.rel .. ':' .. hit.first .. ' (changed)'
            end
            return {
              value = a,
              hit = hit,
              ordinal = a.note .. ' ' .. a.path .. ' ' .. table.concat(a.snippet, ' '),
              display = ('%s  ·  @%s %s  ·  %s'):format(a.note, a.sha:sub(1, 7), a.created, status),
            }
          end,
        },
        sorter = conf.generic_sorter {},
        previewer = previewer,
        attach_mappings = function(bufnr, map)
          actions.select_default:replace(with_selected(bufnr, M.jump))
          map({ 'i', 'n' }, '<C-o>', with_selected(bufnr, M.open_original))
          map({ 'i', 'n' }, '<C-g>', with_selected(bufnr, M.history))
          map({ 'i', 'n' }, '<C-d>', function()
            local e = state.get_selected_entry()
            if not e then
              return
            end
            M.delete(e.value)
            items = vim.tbl_filter(function(a)
              return a.id ~= e.value.id
            end, items)
            actions.close(bufnr)
            if #items > 0 then
              open()
            end
          end)
          return true
        end,
      })
      :find()
  end
  open()
end

-- setup ---------------------------------------------------------------------

function M.setup()
  local function on_here(fn)
    return function()
      local a = anchor_here()
      if a then
        fn(a)
      else
        vim.notify('Anchor: no anchor in this buffer (use <leader>al)', vim.log.levels.INFO)
      end
    end
  end

  vim.api.nvim_create_user_command('Anchor', function(o)
    M.add(o.line1, o.line2, o.args)
  end, { range = true, nargs = '*', desc = 'Anchor the line/range at HEAD, with a note' })
  vim.api.nvim_create_user_command('Anchors', function(o)
    M.pick(o.bang)
  end, { bang = true, desc = 'List anchors of this repo (! = all repos)' })

  local map = vim.keymap.set
  map({ 'n', 'x' }, '<leader>aa', ':Anchor<CR>', { desc = '[A]nchor: [a]dd at HEAD', silent = true })
  map('n', '<leader>al', '<cmd>Anchors<CR>', { desc = '[A]nchor: [l]ist this repo' })
  map('n', '<leader>aL', '<cmd>Anchors!<CR>', { desc = '[A]nchor: [L]ist all repos' })
  map('n', '<leader>ao', on_here(M.open_original), { desc = '[A]nchor: [o]riginal at its commit' })
  map('n', '<leader>ah', on_here(M.history), { desc = '[A]nchor: [h]istory since its commit' })

  vim.api.nvim_create_autocmd({ 'BufWinEnter', 'BufWritePost' }, {
    group = vim.api.nvim_create_augroup('anchors', { clear = true }),
    callback = function(ev)
      M.decorate(ev.buf)
    end,
  })
end

return M
