local M = {}
local current_session_id = nil

-- Default configuration. Override any of these via `M.setup({ ... })`.
local config = {
  base_url = 'http://localhost:4096',
  username = 'opencode', -- Only used when `password` is set.
  password = nil, -- Set when the server runs with OPENCODE_SERVER_PASSWORD.
  agent = 'build', -- Agent to route prompts to.
  timeout = 30, -- curl --max-time in seconds.
}

-- Merge user options into the default config.
function M.setup(opts)
  config = vim.tbl_deep_extend('force', config, opts or {})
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
    table.insert(cmd, (config.username or 'opencode') .. ':' .. config.password)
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
            'OpenCode: request failed (HTTP '
              .. status_code
              .. ') '
              .. (payload ~= '' and payload or ''),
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

    -- Open a native selection prompt showing human-readable titles while
    -- keeping the full session object so we can attach using its real id.
    vim.ui.select(response, {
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

-- Build the context payload and fire it off to the agent. Origin editor
-- metrics (file/cursor) are passed in explicitly so this works even when the
-- caller was a floating window (where the "current" buffer would be the float).
local function send_query(query, file_path, row, col)
  if not query or query == '' then
    return
  end

  -- Formulate agentic payload context. Text parts must declare their type.
  -- Prefix with a succinct `{file}:L{row}:{col}` location, then the query.
  local context = query
  if file_path and file_path ~= '' then
    context = string.format('%s:L%d:%d\n\n%s', file_path, row, col, query)
  end

  local payload = {
    agent = config.agent,
    parts = {
      {
        type = 'text',
        text = context,
      },
    },
  }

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

-- Single-line prompt on the command line.
local function execute_agent_query()
  local file_path, row, col = capture_context()
  vim.ui.input({ prompt = 'Ask OpenCode Agent: ' }, function(query)
    send_query(query, file_path, row, col)
  end)
end

-- Multi-line prompt in a centered floating scratch buffer.
--  <C-s> (insert/normal) submits, <Esc>/q (normal) cancels, <CR> is a newline.
local function floating_input()
  -- Capture origin context before the float steals focus.
  local file_path, row, col = capture_context()

  local buf = vim.api.nvim_create_buf(false, true)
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
    title = ' Ask OpenCode Agent (<C-s> send, <Esc> cancel) ',
    title_pos = 'center',
  })

  local function close_win()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local query = table.concat(lines, '\n')
    close_win()
    send_query(query, file_path, row, col)
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ 'n', 'i' }, '<C-s>', submit, map_opts)
  vim.keymap.set('n', '<Esc>', close_win, map_opts)
  vim.keymap.set('n', 'q', close_win, map_opts)

  vim.cmd('startinsert')
end

-- Main entry point (single-line).
function M.query_agent()
  if not current_session_id then
    pick_session(execute_agent_query)
  else
    execute_agent_query()
  end
end

-- Multi-line entry point.
function M.query_agent_multiline()
  if not current_session_id then
    pick_session(floating_input)
  else
    floating_input()
  end
end

-- Reset session link manually if needed.
function M.disconnect_session()
  current_session_id = nil
  vim.notify('Disconnected from OpenCode session context.', vim.log.levels.INFO)
end

return M
