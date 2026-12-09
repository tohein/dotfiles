local M = {}
local current_session_id = nil
-- Per-prompt overrides selected via the pickers. `nil` falls back to config
-- defaults (agent) or the server/session default (model).
local current_agent = nil
local current_model = nil -- { providerID = ..., modelID = ... }

-- Default configuration. Override any of these via `M.setup({ ... })`.
local config = {
  base_url = 'http://localhost:4096',
  username = 'opencode', -- Only used when `password` is set.
  password = nil, -- Set when the server runs with OPENCODE_SERVER_PASSWORD.
  agent = 'build', -- Agent to route prompts to.
  timeout = 30, -- curl --max-time in seconds.
  -- Pluggable picker backend. Any table with a
  --   select(anchor_win, items, opts, on_choice)
  -- function works. Defaults to the bundled `opencode_picker` module.
  picker = nil,
  -- Buffer-local keymaps for the floating query window. Each action maps to a
  -- list of { mode, lhs } specs; override via `M.setup({ keys = { ... } })`.
  -- Setting an action to an empty list `{}` disables it.
  keys = {
    submit = { { 'i', '<C-s>' }, { 'n', '<CR>' } }, -- send the prompt
    cancel = { { 'n', 'q' } }, -- close without sending
    pick_agent = { { 'n', '<leader>ag' } }, -- re-pick agent, refresh footer
    pick_model = { { 'n', '<leader>am' } }, -- re-pick model, refresh footer
  },
}

-- Merge user options into the default config.
function M.setup(opts)
  opts = opts or {}
  -- Replace `keys` per-action rather than deep-merging (list values would merge
  -- index-wise and leave stale entries). Pull it out before the deep extend.
  local key_overrides = opts.keys
  opts.keys = nil
  config = vim.tbl_deep_extend('force', config, opts)
  if key_overrides then
    for action, specs in pairs(key_overrides) do
      config.keys[action] = specs
    end
  end
end

-- Resolve the active picker backend. Prefers an explicit `config.picker`,
-- otherwise the bundled `opencode_picker` module.
local function resolve_picker()
  return config.picker or require('opencode_picker')
end


-- Helper to execute non-blocking async HTTP calls via curl.
-- On success `callback` receives the decoded body (or raw string / nil for
-- empty bodies such as HTTP 204). Errors are surfaced via vim.notify and the
-- callback is not invoked.
local function http_request(method, endpoint, body, callback)
  -- `-w` appends the HTTP status on its own line so we can detect 4xx/5xx,
  -- which curl otherwise hides behind exit code 0 when using `-s`.
  local cmd = {
    'curl',
    '-s',
    '--max-time',
    tostring(config.timeout),
    '-w',
    '\n%{http_code}',
    '-X',
    method,
    config.base_url .. endpoint,
  }

  if config.password then
    table.insert(cmd, '-u')
    table.insert(cmd, config.username .. ':' .. config.password)
  end

  if body then
    table.insert(cmd, '-H')
    table.insert(cmd, 'Content-Type: application/json')
    table.insert(cmd, '-d')
    table.insert(cmd, vim.json.encode(body))
  end

  vim.system(cmd, { text = true }, function(obj)
    if obj.code ~= 0 then
      vim.schedule(function()
        vim.notify(
          'OpenCode: connection failed ('
            .. (obj.stderr ~= '' and obj.stderr or 'is the server running?')
            .. ')',
          vim.log.levels.ERROR
        )
      end)
      return
    end

    -- Split the trailing status line appended by `-w`.
    local raw = obj.stdout or ''
    local status_code = tonumber(raw:match('(%d+)%s*$')) or 0
    local payload = raw:gsub('%s*%d+%s*$', '')

    -- Surface API-level errors (bad payload, unknown session, auth failure).
    if status_code < 200 or status_code >= 300 then
      vim.schedule(function()
        callback(nil, status_code)
        if status_code ~= 404 then
          vim.notify(
            'OpenCode: request failed (HTTP ' .. status_code .. ') ' .. payload,
            vim.log.levels.ERROR
          )
        end
      end)
      return
    end

    -- Empty body (e.g. 204 No Content).
    if payload == '' then
      vim.schedule(function()
        callback(nil, status_code)
      end)
      return
    end

    -- Parse JSON response safely back onto Neovim's main thread.
    local success, decoded = pcall(vim.json.decode, payload)
    vim.schedule(function()
      callback(success and decoded or payload, status_code)
    end)
  end)
end

-- Step 1: Query server for open sessions and prompt the user to choose.
local function pick_session(on_success)
  http_request('GET', '/session', nil, function(response)
    -- GET /session returns a top-level Session[] array of objects.
    if type(response) ~= 'table' or #response == 0 then
      vim.notify(
        'No running OpenCode sessions found. Start one in your terminal first!',
        vim.log.levels.WARN
      )
      return
    end

    -- Only show top-level sessions (matches the TUI: parentID === undefined).
    -- Child sessions spawned by subagent Task calls are excluded.
    local sessions = {}
    for _, session in ipairs(response) do
      if session.parentID == nil then
        table.insert(sessions, session)
      end
    end
    if #sessions == 0 then
      vim.notify(
        'No top-level OpenCode sessions found. Start one in your terminal first!',
        vim.log.levels.WARN
      )
      return
    end

    -- Open a selection prompt showing human-readable titles while keeping the
    -- full session object so we can attach using its real id. anchor_win is nil
    -- here since no input float exists yet at this point in the flow.
    resolve_picker().select(nil, sessions, {
      prompt = 'Connect to OpenCode Session:',
      format_item = function(session)
        local title = session.title or '(untitled)'
        local short_id = tostring(session.id or ''):sub(1, 8)
        return title .. ' (' .. short_id .. ')'
      end,
    }, function(choice)
      if choice then
        current_session_id = choice.id
        vim.notify('Attached to session: ' .. (choice.title or choice.id), vim.log.levels.INFO)
        on_success()
      end
    end)
  end)
end

-- Create a brand-new session server-side and attach to it. No body is sent
-- (POST /session accepts a bodyless request and titles the session itself, as
-- in the TUI). We must not send `{}` here: vim.json.encode({}) yields `[]`, an
-- array, which the server rejects with BadRequest.
local function create_session(on_success)
  http_request('POST', '/session', nil, function(response)
    if type(response) ~= 'table' or not response.id then
      vim.notify('OpenCode: failed to create a new session.', vim.log.levels.ERROR)
      return
    end
    current_session_id = response.id
    vim.notify(
      'Started new OpenCode session (' .. tostring(response.id):sub(1, 8) .. ').',
      vim.log.levels.INFO
    )
    if on_success then
      on_success()
    end
  end)
end

-- Build the context payload and fire it off to the agent. Origin editor
-- metrics (file/cursor) are passed in explicitly so this works even when the
-- caller was a floating window (where the "current" buffer would be the float).
--
-- `selection` (optional) is a table describing a visual range:
--   { start_line, end_line, lines = { "..." } }
-- When present it is appended as a fenced code block after the location line.
local function send_query(query, file_path, row, col, selection)
  if not query or query == '' then
    return
  end

  -- Guard against a lost session (e.g. a prior 404 cleared it while a float was
  -- open). Without this the endpoint below would concatenate `nil` and error.
  if not current_session_id then
    vim.notify(
      'OpenCode: no active session. Reconnect with <leader>ao and try again.',
      vim.log.levels.WARN
    )
    return
  end

  -- Formulate agentic payload context. Text parts must declare their type.
  -- Lead with the `{file}:L{...}` location, then any selected code block, and
  -- finish with the query. Instruction-last keeps the task freshest for the
  -- model and mirrors how the TUI attaches file context ahead of the message.
  local context = query
  if file_path and file_path ~= '' then
    if selection and selection.lines and #selection.lines > 0 then
      -- Point the location at the selected range and embed the code block.
      local snippet = table.concat(selection.lines, '\n')
      context = string.format(
        '%s:L%d-%d\n\n```\n%s\n```\n\n%s',
        file_path,
        selection.start_line,
        selection.end_line,
        snippet,
        query
      )
    else
      context = string.format('%s:L%d:%d\n\n%s', file_path, row, col, query)
    end
  end

  local payload = {
    agent = current_agent or config.agent,
    parts = {
      {
        type = 'text',
        text = context,
      },
    },
  }

  -- Only send `model` when the user explicitly picked one; otherwise let the
  -- server use the session/global default.
  if current_model and current_model.providerID and current_model.modelID then
    payload.model = current_model
  end

  vim.notify('Sending context to OpenCode agent...', vim.log.levels.INFO)

  -- Fire-and-forget: prompt_async returns 204 immediately without waiting
  -- for the agent turn to complete. Watch the OpenCode TUI for the response.
  local endpoint = '/session/' .. current_session_id .. '/prompt_async'
  http_request('POST', endpoint, payload, function(_, status_code)
    if status_code == 404 then
      -- The cached session no longer exists server-side; force a re-pick.
      current_session_id = nil
      vim.notify(
        'OpenCode session no longer exists. Please reconnect with <leader>ao.',
        vim.log.levels.WARN
      )
      return
    end
    if status_code and status_code >= 200 and status_code < 300 then
      vim.notify('Prompt sent - watch the OpenCode TUI for the response.', vim.log.levels.INFO)
    end
  end)
end

-- Snapshot the active editor metrics for the current buffer/window.
local function capture_context()
  local file_path = vim.api.nvim_buf_get_name(0)
  local cursor = vim.api.nvim_win_get_cursor(0)
  return file_path, cursor[1], cursor[2] -- row is 1-indexed, col is 0-indexed.
end

-- Snapshot the current visual selection for the current buffer. Called while
-- still in visual mode (from an `x`-mode mapping), so we cannot rely on the
-- `'<`/`'>` marks (only set on exit). Instead read the selection anchor via
-- `getpos('v')` and the moving end via the cursor. Returns a selection table
-- or nil when not in a visual mode.
local function capture_selection()
  local mode = vim.fn.mode()
  if not mode:match('^[vV\022]') then -- v, V, or <C-v> (0x16)
    return nil
  end

  local start_line = vim.fn.line('v')
  local end_line = vim.fn.line('.')
  if start_line == 0 or end_line == 0 then
    return nil
  end
  if start_line > end_line then
    start_line, end_line = end_line, start_line
  end

  local lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
  if #lines == 0 then
    return nil
  end
  return { start_line = start_line, end_line = end_line, lines = lines }
end

-- Human-readable summary of the effective agent/model for the float footer.
-- Falls back to the config/server defaults when nothing has been picked yet.
local function status_footer()
  local agent = current_agent or (config.agent .. ' (default)')
  local model = '(server default)'
  if current_model and current_model.providerID and current_model.modelID then
    -- Prefer the TUI-style friendly names (e.g. "Claude Sonnet 5 Amazon Bedrock");
    -- fall back to raw ids if names weren't captured at pick time.
    if current_model.modelName and current_model.providerName then
      model = current_model.modelName .. ' ' .. current_model.providerName
    else
      model = current_model.providerID .. '/' .. current_model.modelID
    end
  end
  return ' agent: ' .. agent .. '  |  model: ' .. model .. ' '
end

-- Build the float title hint from the configured keymaps so it stays accurate
-- when users override them. Shows the first bound lhs for each action.
local function title_hint()
  local function first_lhs(action)
    local specs = config.keys[action]
    return specs and specs[1] and specs[1][2] or nil
  end
  local parts = {}
  local submit = first_lhs('submit')
  if submit then
    parts[#parts + 1] = submit .. ' send'
  end
  local cancel = first_lhs('cancel')
  if cancel then
    parts[#parts + 1] = cancel .. ' cancel'
  end
  local agent = first_lhs('pick_agent')
  local model = first_lhs('pick_model')
  if agent and model then
    parts[#parts + 1] = agent .. '/' .. model .. ' agent/model'
  elseif agent then
    parts[#parts + 1] = agent .. ' agent'
  elseif model then
    parts[#parts + 1] = model .. ' model'
  end
  if #parts == 0 then
    return ' Ask OpenCode Agent '
  end
  return ' Ask OpenCode Agent (' .. table.concat(parts, ', ') .. ') '
end

-- Fetch agents and prompt the user to pick one. `anchor_win` (optional) is the
-- window to dock the picker beneath. Sets `current_agent` and, on a successful
-- pick, invokes the optional `on_change` callback (used to refresh the query
-- float footer live). `on_done` (optional) always fires once the picker resolves
-- (chosen or dismissed), even on the early no-data returns, so callers can
-- reliably restore focus/state.
local function do_pick_agent(anchor_win, on_change, on_done)
  http_request('GET', '/agent', nil, function(response)
    if type(response) ~= 'table' or #response == 0 then
      vim.notify('OpenCode: no agents available.', vim.log.levels.WARN)
      if on_done then
        on_done()
      end
      return
    end
    -- Only expose primary agents (matches the TUI: mode ~= 'subagent' and not
    -- hidden). This filters out subagents (explore/general) and hidden system
    -- agents (compaction/summary/title).
    local agents = {}
    for _, agent in ipairs(response) do
      if agent.mode ~= 'subagent' and not agent.hidden then
        table.insert(agents, agent)
      end
    end
    if #agents == 0 then
      vim.notify('OpenCode: no primary agents available.', vim.log.levels.WARN)
      if on_done then
        on_done()
      end
      return
    end
    resolve_picker().select(anchor_win, agents, {
      prompt = 'OpenCode Agent:',
      format_item = function(agent)
        return agent.name or tostring(agent)
      end,
    }, function(choice)
      if choice and choice.name then
        current_agent = choice.name
        vim.notify('OpenCode agent set to: ' .. choice.name, vim.log.levels.INFO)
        if on_change then
          on_change()
        end
      end
      if on_done then
        on_done()
      end
    end)
  end)
end

-- Fetch providers, flatten their models into one list, and prompt the user to
-- pick one. `anchor_win` (optional) is the window to dock the picker beneath.
-- Sets `current_model` and, on a successful pick, invokes the optional
-- `on_change` callback (used to refresh the query float footer live).
-- `on_done` (optional) always fires once the picker resolves (see do_pick_agent).
local function do_pick_model(anchor_win, on_change, on_done)
  http_request('GET', '/config/providers', nil, function(response)
    if type(response) ~= 'table' or type(response.providers) ~= 'table' then
      vim.notify('OpenCode: could not load providers.', vim.log.levels.WARN)
      if on_done then
        on_done()
      end
      return
    end

    -- Build a flat list of { providerID, modelID, providerName, modelName, label }.
    local items = {}
    for _, provider in ipairs(response.providers) do
      local provider_id = provider.id
      local provider_name = provider.name or provider_id
      -- `models` is a map of modelID -> model info.
      if type(provider.models) == 'table' then
        for model_id, model in pairs(provider.models) do
          local model_name = (type(model) == 'table' and model.name) or model_id
          table.insert(items, {
            providerID = provider_id,
            modelID = model_id,
            providerName = provider_name,
            modelName = model_name,
            label = provider_name .. ' / ' .. model_name,
          })
        end
      end
    end

    if #items == 0 then
      vim.notify('OpenCode: no models available.', vim.log.levels.WARN)
      if on_done then
        on_done()
      end
      return
    end

    table.sort(items, function(a, b)
      return a.label < b.label
    end)

    resolve_picker().select(anchor_win, items, {
      prompt = 'OpenCode Model:',
      format_item = function(item)
        return item.label
      end,
    }, function(choice)
      if choice then
        current_model = {
          providerID = choice.providerID,
          modelID = choice.modelID,
          providerName = choice.providerName,
          modelName = choice.modelName,
        }
        vim.notify('OpenCode model set to: ' .. choice.label, vim.log.levels.INFO)
        if on_change then
          on_change()
        end
      end
      if on_done then
        on_done()
      end
    end)
  end)
end

-- Multi-line prompt in a centered floating scratch buffer. The submit/cancel/
-- pick-agent/pick-model keymaps are configurable via `config.keys` (see setup).
-- `selection` (optional) is forwarded to send_query.
local function floating_input(selection)
  -- Capture origin context before the float steals focus.
  local file_path, row, col = capture_context()

  local buf = vim.api.nvim_create_buf(false, true)
  -- Disable auto-hard-wrap inherited from the global `textwidth`/`formatoptions`
  -- (see init.lua). We keep soft `wrap` on via the window below, but never want
  -- real newlines injected while typing a prompt.
  vim.bo[buf].textwidth = 0
  vim.bo[buf].formatoptions = vim.bo[buf].formatoptions:gsub('[tca]', '')

  local width = math.min(80, math.floor(vim.o.columns * 0.7))
  local height = math.min(12, math.floor(vim.o.lines * 0.4))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = 'minimal',
    border = 'rounded',
    title = title_hint(),
    title_pos = 'center',
    footer = status_footer(),
    footer_pos = 'center',
  })

  -- Match the Telescope (vim.ui.select) picker's border/title accent so the
  -- two floating UIs look consistent. Scoped to this window only.
  vim.wo[win].winhighlight =
    'FloatBorder:TelescopeBorder,FloatTitle:TelescopeTitle,FloatFooter:TelescopeTitle'

  local function close_win()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end

  -- Re-render the footer to reflect a freshly picked agent/model.
  local function refresh_footer()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, { footer = status_footer(), footer_pos = 'center' })
    end
  end

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local query = table.concat(lines, '\n')
    close_win()
    send_query(query, file_path, row, col, selection)
  end

  -- Set while an in-float picker (agent/model) is open. The picker steals focus
  -- (it opens its own float), which would otherwise trip the WinLeave auto-close
  -- below. We suppress the close during a pick and re-focus the float after.
  local picking = false
  local function pick_then_refocus(picker)
    picking = true
    picker(
      win, -- anchor_win: dock the picker beneath this input float.
      -- on_change: only fires on an actual selection.
      refresh_footer,
      -- on_done: always fires when the picker resolves (chosen or dismissed).
      function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
        end
        picking = false
      end
    )
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  -- Apply configurable keymaps. Each action's specs are a list of { mode, lhs }.
  local function map_action(action, handler)
    for _, spec in ipairs(config.keys[action] or {}) do
      vim.keymap.set(spec[1], spec[2], handler, map_opts)
    end
  end
  map_action('submit', submit)
  map_action('cancel', close_win)
  -- Re-pick agent/model without leaving the float; footer updates live.
  map_action('pick_agent', function()
    pick_then_refocus(do_pick_agent)
  end)
  map_action('pick_model', function()
    pick_then_refocus(do_pick_model)
  end)

  -- Auto-close if focus leaves the float for any reason (e.g. the global
  -- <C-h>/<C-j>/<C-k>/<C-l> window-nav keys, or a stray click). Floating windows
  -- are excluded from directional window navigation, so a defocused float would
  -- otherwise become an unreachable orphan. We skip closing while an in-float
  -- picker is open (it legitimately steals focus). close_win is idempotent, so
  -- our own submit()/q closes trigger this harmlessly. The autocmd is cleared
  -- automatically when the buffer is deleted in close_win.
  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    callback = function()
      if not picking then
        close_win()
      end
    end,
  })

  vim.cmd('startinsert')
end

-- Ensure a session is attached, then run `fn`. If none is attached, prompt to
-- either pick an existing session or start a new one before continuing.
local function with_session(fn)
  if current_session_id then
    fn()
    return
  end
  resolve_picker().select(nil, { 'Attach to existing session', 'Start a new session' }, {
    prompt = 'No OpenCode session attached:',
  }, function(choice)
    if choice == 'Start a new session' then
      create_session(fn)
    elseif choice == 'Attach to existing session' then
      pick_session(fn)
    end
  end)
end

-- Main entry point: open the floating query window.
function M.query_agent()
  with_session(function()
    floating_input()
  end)
end

-- Visual-mode entry point: open the floating query window with the highlighted
-- lines attached as context. Must be mapped with `mode = 'x'` and called while
-- the selection is still active (capture_selection reads it via getpos('v')).
--   vim.keymap.set('x', '<leader>ao', function() require('opencode_client').query_agent_visual() end)
function M.query_agent_visual()
  local selection = capture_selection()
  -- Leave visual mode before opening any float/picker: those assume a clean
  -- normal-mode state, and opening them mid-visual-mode consumes input and can
  -- even overwrite the selected lines. Capture must happen first (above), since
  -- exiting visual clears the getpos('v') anchor.
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
  -- Defer so the mode transition is fully processed before windows open.
  vim.schedule(function()
    with_session(function()
      floating_input(selection)
    end)
  end)
end

-- Force the session picker to (re)select a session, regardless of whether one
-- is already attached. Useful for switching between running sessions.
function M.switch_session()
  pick_session(function() end)
end

-- Reset session link manually if needed.
function M.disconnect_session()
  current_session_id = nil
  vim.notify('Disconnected from OpenCode session context.', vim.log.levels.INFO)
end

return M
