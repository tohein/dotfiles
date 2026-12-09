-- opencode_picker.lua
--
-- Default "docked" picker backend for the OpenCode client. Implements a single
-- `select` contract that mirrors `vim.ui.select` but adds an `anchor_win` so it
-- can dock a small floating list directly beneath an existing window (making the
-- input float + picker feel like one app). When `anchor_win` is nil/invalid it
-- gracefully falls back to centering on the editor.
--
-- Filtering uses Telescope's standalone fuzzy algorithm when available, and
-- degrades to case-insensitive substring matching otherwise, so this module has
-- no hard dependency on Telescope.
--
-- Contract:
--   M.select(anchor_win, items, opts, on_choice)
--     anchor_win : integer|nil  -- dock below this window; nil = center on editor
--     items      : any[]
--     opts       : { prompt?: string, format_item?: fun(item):string }|nil
--     on_choice  : fun(item: any|nil)  -- item on select, nil on cancel

local M = {}

-- Resolve the fuzzy matcher once. Falls back to substring matching if Telescope
-- (specifically its UI-independent fzy algorithm) is not installed.
local fzy_ok, fzy = pcall(require, 'telescope.algos.fzy')

-- Score `line` against `needle`. Higher is better; returns nil for no match.
-- Empty needle matches everything with a neutral score (preserves input order).
local function score_line(needle, line)
  if needle == '' then
    return 0
  end
  if fzy_ok then
    if not fzy.has_match(needle, line) then
      return nil
    end
    return fzy.score(needle, line)
  end
  -- Substring fallback: case-insensitive; earlier match ranks higher.
  local hay = line:lower()
  local pos = hay:find(needle:lower(), 1, true)
  if not pos then
    return nil
  end
  return -pos
end

-- Filter + rank `entries` (each { item, text }) by `needle`, returning a new
-- ordered list of the matching entries. Stable for equal scores / empty needle.
local function filter_entries(entries, needle)
  local scored = {}
  for idx, entry in ipairs(entries) do
    local s = score_line(needle, entry.text)
    if s ~= nil then
      table.insert(scored, { entry = entry, score = s, idx = idx })
    end
  end
  table.sort(scored, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    return a.idx < b.idx -- stable: preserve original order on ties
  end)
  local result = {}
  for _, s in ipairs(scored) do
    result[#result + 1] = s.entry
  end
  return result
end

function M.select(anchor_win, items, opts, on_choice)
  opts = opts or {}
  on_choice = on_choice or function() end
  local format_item = opts.format_item or tostring

  if type(items) ~= 'table' or #items == 0 then
    on_choice(nil)
    return
  end

  -- Pre-render display text for each item once.
  local entries = {}
  for _, item in ipairs(items) do
    entries[#entries + 1] = { item = item, text = tostring(format_item(item)) }
  end

  -- Layout geometry. Dock beneath `anchor_win` when it is valid; otherwise
  -- center on the editor.
  local docked = anchor_win ~= nil and vim.api.nvim_win_is_valid(anchor_win)
  local max_rows = math.min(#entries, 10)
  local list_height = math.max(max_rows, 1)

  local width, prompt_cfg, list_cfg
  if docked then
    local acfg = vim.api.nvim_win_get_config(anchor_win)
    local apos = vim.api.nvim_win_get_position(anchor_win)
    local arow, acol = apos[1], apos[2]
    local aheight = acfg.height or vim.api.nvim_win_get_height(anchor_win)
    width = acfg.width or vim.api.nvim_win_get_width(anchor_win)
    -- Place prompt just below the anchor's bottom border, then the list below.
    -- +1 accounts for the anchor's bottom border row.
    local base_row = arow + aheight + 1
    prompt_cfg = {
      relative = 'editor',
      width = width,
      height = 1,
      row = base_row,
      col = acol,
    }
    list_cfg = {
      relative = 'editor',
      width = width,
      height = list_height,
      row = base_row + 3, -- prompt(1) + its top+bottom border(2)
      col = acol,
    }
  else
    width = math.min(80, math.floor(vim.o.columns * 0.7))
    local total_h = 1 + list_height + 4 -- prompt + list + borders
    local top = math.floor((vim.o.lines - total_h) / 2)
    local col = math.floor((vim.o.columns - width) / 2)
    prompt_cfg = { relative = 'editor', width = width, height = 1, row = top, col = col }
    list_cfg = {
      relative = 'editor',
      width = width,
      height = list_height,
      row = top + 3,
      col = col,
    }
  end

  local common = {
    style = 'minimal',
    border = 'rounded',
    focusable = true,
  }
  prompt_cfg = vim.tbl_extend('force', prompt_cfg, common)
  list_cfg = vim.tbl_extend('force', list_cfg, common)
  prompt_cfg.title = ' ' .. ((opts.prompt or 'Select'):gsub(':%s*$', '')) .. ' '
  prompt_cfg.title_pos = 'center'

  local prompt_buf = vim.api.nvim_create_buf(false, true)
  local list_buf = vim.api.nvim_create_buf(false, true)
  local prompt_win = vim.api.nvim_open_win(prompt_buf, false, prompt_cfg)
  local list_win = vim.api.nvim_open_win(list_buf, false, list_cfg)

  local hl = 'FloatBorder:TelescopeBorder,FloatTitle:TelescopeTitle'
  vim.wo[prompt_win].winhighlight = hl
  vim.wo[list_win].winhighlight = hl
  vim.wo[list_win].cursorline = true

  -- Disable auto-wrap in the prompt buffer (inherits global textwidth otherwise).
  vim.bo[prompt_buf].textwidth = 0
  vim.bo[prompt_buf].formatoptions = vim.bo[prompt_buf].formatoptions:gsub('[tca]', '')

  -- Mutable view state.
  local filtered = entries
  local selected = 1
  local closed = false

  local function render_list()
    local lines = {}
    for _, entry in ipairs(filtered) do
      lines[#lines + 1] = entry.text
    end
    if #lines == 0 then
      lines = { '  (no matches)' }
    end
    vim.bo[list_buf].modifiable = true
    vim.api.nvim_buf_set_lines(list_buf, 0, -1, false, lines)
    vim.bo[list_buf].modifiable = false
    -- Clamp + move the cursorline to the selected row.
    if #filtered > 0 then
      selected = math.max(1, math.min(selected, #filtered))
      if vim.api.nvim_win_is_valid(list_win) then
        vim.api.nvim_win_set_cursor(list_win, { selected, 0 })
      end
    end
  end

  local function close(item)
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(prompt_win) then
      vim.api.nvim_win_close(prompt_win, true)
    end
    if vim.api.nvim_win_is_valid(list_win) then
      vim.api.nvim_win_close(list_win, true)
    end
    if vim.api.nvim_buf_is_valid(prompt_buf) then
      vim.api.nvim_buf_delete(prompt_buf, { force = true })
    end
    if vim.api.nvim_buf_is_valid(list_buf) then
      vim.api.nvim_buf_delete(list_buf, { force = true })
    end
    -- Return focus to the anchor if it is still around.
    if docked and vim.api.nvim_win_is_valid(anchor_win) then
      vim.api.nvim_set_current_win(anchor_win)
    end
    -- Defer the callback so window teardown settles first (mirrors telescope).
    vim.schedule(function()
      on_choice(item)
    end)
  end

  local function confirm()
    local entry = filtered[selected]
    close(entry and entry.item or nil)
  end

  local function move(delta)
    if #filtered == 0 then
      return
    end
    selected = selected + delta
    if selected < 1 then
      selected = #filtered
    elseif selected > #filtered then
      selected = 1
    end
    if vim.api.nvim_win_is_valid(list_win) then
      vim.api.nvim_win_set_cursor(list_win, { selected, 0 })
    end
  end

  render_list()

  -- Re-filter as the prompt text changes.
  vim.api.nvim_create_autocmd('TextChangedI', {
    buffer = prompt_buf,
    callback = function()
      local needle = (vim.api.nvim_buf_get_lines(prompt_buf, 0, 1, false)[1] or ''):gsub('^%s+', '')
      filtered = filter_entries(entries, needle)
      selected = 1
      render_list()
    end,
  })

  local map_opts = { buffer = prompt_buf, silent = true, nowait = true }
  vim.keymap.set({ 'i', 'n' }, '<CR>', confirm, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<C-n>', function()
    move(1)
  end, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<Down>', function()
    move(1)
  end, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<C-p>', function()
    move(-1)
  end, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<Up>', function()
    move(-1)
  end, map_opts)
  vim.keymap.set({ 'i', 'n' }, '<C-c>', function()
    close(nil)
  end, map_opts)
  vim.keymap.set('n', '<Esc>', function()
    close(nil)
  end, map_opts)
  vim.keymap.set('n', 'q', function()
    close(nil)
  end, map_opts)

  -- Safety net: if focus leaves the prompt for any reason (window-nav keys,
  -- stray click), close the picker rather than leaving orphan floats.
  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = prompt_buf,
    once = true,
    callback = function()
      close(nil)
    end,
  })

  -- Focus the prompt and start typing.
  vim.api.nvim_set_current_win(prompt_win)
  vim.cmd('startinsert')
end

return M
