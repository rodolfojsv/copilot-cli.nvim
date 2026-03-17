-- copilot-chat: Neovim chat plugin using GitHub Copilot's API
-- Routes requests through your Copilot subscription so you can
-- use premium models (Claude Opus 4.6, etc.) without separate API keys.

local M = {}

-- Default configuration -------------------------------------------------------
M.config = {
  model = 'claude-opus-4.6',
  available_models = {
    'claude-opus-4.6',
    'claude-sonnet-4',
    'gpt-4o',
    'o3-mini',
  },
  system_prompt = 'You are a helpful AI programming assistant powered by GitHub Copilot. '
    .. 'You assist with coding tasks including writing, debugging, explaining, and reviewing code. '
    .. 'When asked to modify, fix, or change code, ALWAYS output the COMPLETE updated file content '
    .. 'in a single fenced code block. Do NOT use partial snippets or "..." omissions. '
    .. 'Include the full file so the user can apply it directly.',
  chat_width = 80,
  input_height = 5,
  auto_include_buffer = true, -- automatically include current buffer in context
  agent_dirs = {},  -- extra directories to search for .github/agents/ (e.g. 'C:/Dev/NeoSMIB/SMIB')
  allowed_agents = nil,  -- nil = show all, or a list like {'create_plan','research_codebase'}
  thoughts_dir = nil,  -- path to thoughts dir; auto-open new .md files after agent responses
}

-- Internal state --------------------------------------------------------------
local state = {
  chat_buf = nil,
  input_buf = nil,
  chat_win = nil,
  input_win = nil,
  messages = {},
  session_token = nil,
  token_expires_at = 0,
  current_job = nil,
  streaming = false,
  spinner_timer = nil,
  spinner_frame = 1,
  first_chunk_received = false,
  source_buf = nil,   -- buffer that was active when chat opened
  source_win = nil,   -- window that was active when chat opened
  current_session = 'default',  -- name of current chat session
  current_agent = nil,  -- currently active agent (nil = default)
  prompt_history = {},  -- list of previous user prompts
  prompt_history_idx = 0,  -- 0 = not browsing history
}

-- Spinner frames for the thinking indicator
local spinner_frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' }

-- Forward declarations
local stop_spinner
local get_source_context

--- Start the thinking spinner in the chat buffer.
local function start_spinner()
  state.first_chunk_received = false
  state.spinner_frame = 1
  -- Append initial thinking line
  if state.chat_buf and vim.api.nvim_buf_is_valid(state.chat_buf) then
    vim.bo[state.chat_buf].modifiable = true
    local count = vim.api.nvim_buf_line_count(state.chat_buf)
    vim.api.nvim_buf_set_lines(state.chat_buf, count, count, false, { spinner_frames[1] .. ' Thinking...' })
  end
  state.spinner_timer = vim.uv.new_timer()
  state.spinner_timer:start(80, 80, vim.schedule_wrap(function()
    if state.first_chunk_received then
      stop_spinner()
      return
    end
    state.spinner_frame = (state.spinner_frame % #spinner_frames) + 1
    if state.chat_buf and vim.api.nvim_buf_is_valid(state.chat_buf) then
      vim.bo[state.chat_buf].modifiable = true
      local count = vim.api.nvim_buf_line_count(state.chat_buf)
      local last = vim.api.nvim_buf_get_lines(state.chat_buf, count - 1, count, false)[1] or ''
      if last:match('Thinking') then
        vim.api.nvim_buf_set_lines(state.chat_buf, count - 1, count, false,
          { spinner_frames[state.spinner_frame] .. ' Thinking...' })
      end
    end
  end))
end

--- Stop the thinking spinner and remove the spinner line.
stop_spinner = function()
  if state.spinner_timer then
    state.spinner_timer:stop()
    state.spinner_timer:close()
    state.spinner_timer = nil
  end
  -- Remove the "Thinking..." line from the buffer
  if state.chat_buf and vim.api.nvim_buf_is_valid(state.chat_buf) then
    vim.bo[state.chat_buf].modifiable = true
    local count = vim.api.nvim_buf_line_count(state.chat_buf)
    local last = vim.api.nvim_buf_get_lines(state.chat_buf, count - 1, count, false)[1] or ''
    if last:match('Thinking') then
      vim.api.nvim_buf_set_lines(state.chat_buf, count - 1, count, false, { '' })
    end
  end
end

--- Abort streaming: stop spinner, reset state, optionally append error to chat.
local function abort_streaming(err_msg)
  stop_spinner()
  if state.current_job then
    pcall(vim.fn.jobstop, state.current_job)
    state.current_job = nil
  end
  state.streaming = false
  if err_msg then
    if state.chat_buf and vim.api.nvim_buf_is_valid(state.chat_buf) then
      vim.bo[state.chat_buf].modifiable = true
      local count = vim.api.nvim_buf_line_count(state.chat_buf)
      vim.api.nvim_buf_set_lines(state.chat_buf, count, count, false, {
        '**Error:** ' .. err_msg, '', '---', '',
      })
    end
    vim.notify('Copilot Chat: ' .. err_msg, vim.log.levels.ERROR)
  end
end

-- ═══════════════════════════════════════════════════════════════════════
-- Authentication
-- ═══════════════════════════════════════════════════════════════════════

--- Locate the Copilot OAuth token that copilot.lua / gh-copilot writes.
local function get_oauth_token()
  local candidates = {}

  -- Windows paths
  if vim.fn.has('win32') == 1 then
    local la = vim.fn.expand('$LOCALAPPDATA')
    table.insert(candidates, la .. '/github-copilot/apps.json')
    table.insert(candidates, la .. '/github-copilot/hosts.json')
  end

  -- XDG / Unix paths
  local xdg = vim.env.XDG_CONFIG_HOME or (vim.fn.expand('~') .. '/.config')
  table.insert(candidates, xdg .. '/github-copilot/apps.json')
  table.insert(candidates, xdg .. '/github-copilot/hosts.json')

  for _, path in ipairs(candidates) do
    if vim.fn.filereadable(path) == 1 then
      local raw = table.concat(vim.fn.readfile(path), '\n')
      local ok, data = pcall(vim.json.decode, raw)
      if ok and type(data) == 'table' then
        for _, entry in pairs(data) do
          if type(entry) == 'table' and entry.oauth_token then
            return entry.oauth_token
          end
        end
      end
    end
  end
  return nil
end

--- curl executable — use curl.exe on Windows to avoid the PowerShell alias.
local function curl_cmd()
  return vim.fn.has('win32') == 1 and 'curl.exe' or 'curl'
end

--- Exchange the long-lived OAuth token for a short-lived Copilot session token.
--- Calls callback(token) on success, or on_error(msg) on failure.
local function refresh_token(callback, on_error)
  local oauth = get_oauth_token()
  if not oauth then
    on_error('No OAuth token found. Run :Copilot auth to authenticate first.')
    return
  end

  local chunks = {}
  local callback_fired = false

  vim.fn.jobstart({
    curl_cmd(), '-sS',
    '-H', 'Authorization: token ' .. oauth,
    '-H', 'Accept: application/json',
    '-H', 'User-Agent: GithubCopilot/1.155.0',
    'https://api.github.com/copilot_internal/v2/token',
  }, {
    on_stdout = function(_, data)
      for _, chunk in ipairs(data) do
        if chunk ~= '' then
          table.insert(chunks, chunk)
        end
      end
    end,
    on_stderr = function(_, data)
      local err = vim.trim(table.concat(data, ''))
      if err ~= '' then
        vim.schedule(function()
          if not callback_fired then
            callback_fired = true
            on_error('curl error during auth: ' .. err)
          end
        end)
      end
    end,
    on_exit = function(_, exit_code)
      vim.schedule(function()
        if callback_fired then return end

        if exit_code ~= 0 then
          callback_fired = true
          on_error('Token exchange failed (curl exit ' .. exit_code .. ')')
          return
        end

        local raw = table.concat(chunks, '')
        if raw == '' then
          callback_fired = true
          on_error('Token exchange returned empty response')
          return
        end

        local ok, resp = pcall(vim.json.decode, raw)
        if ok and resp.token then
          callback_fired = true
          state.session_token = resp.token
          local exp = resp.expires_at
          state.token_expires_at = (type(exp) == 'number' and exp) or (os.time() + 1500)
          callback(resp.token)
        elseif ok and resp.message then
          callback_fired = true
          on_error('Token error: ' .. resp.message)
        else
          callback_fired = true
          on_error('Unexpected token response: ' .. raw:sub(1, 200))
        end
      end)
    end,
  })
end

--- Ensure a valid session token, then invoke callback(token).
--- Calls on_error(msg) if authentication fails.
local function with_token(callback, on_error)
  if state.session_token and os.time() < (state.token_expires_at - 60) then
    callback(state.session_token)
  else
    refresh_token(callback, on_error)
  end
end

-- ═══════════════════════════════════════════════════════════════════════
-- Tool calling (agentic mode)
-- ═══════════════════════════════════════════════════════════════════════

local tool_defs = {
  {
    type = 'function',
    ['function'] = {
      name = 'read_file',
      description = 'Read the full contents of a file at the given path',
      parameters = {
        type = 'object',
        properties = {
          path = { type = 'string', description = 'Absolute or relative file path to read' },
        },
        required = { 'path' },
      },
    },
  },
  {
    type = 'function',
    ['function'] = {
      name = 'list_directory',
      description = 'List files and subdirectories in a directory',
      parameters = {
        type = 'object',
        properties = {
          path = { type = 'string', description = 'Directory path to list' },
        },
        required = { 'path' },
      },
    },
  },
  {
    type = 'function',
    ['function'] = {
      name = 'find_files',
      description = 'Search for files matching a glob pattern recursively',
      parameters = {
        type = 'object',
        properties = {
          pattern = { type = 'string', description = 'Glob pattern (e.g. "**/*.cs", "*.md")' },
          path = { type = 'string', description = 'Base directory to search from (default: cwd)' },
        },
        required = { 'pattern' },
      },
    },
  },
  {
    type = 'function',
    ['function'] = {
      name = 'grep_search',
      description = 'Search for a text pattern across files. Returns matching lines with file paths and line numbers.',
      parameters = {
        type = 'object',
        properties = {
          pattern = { type = 'string', description = 'Text pattern to search for (case-insensitive)' },
          path = { type = 'string', description = 'Directory or file to search in (default: cwd)' },
          include = { type = 'string', description = 'File glob to limit search, e.g. "*.cs" or "*.md"' },
        },
        required = { 'pattern' },
      },
    },
  },
  {
    type = 'function',
    ['function'] = {
      name = 'write_file',
      description = 'Create or overwrite a file with new content. Creates parent directories as needed.',
      parameters = {
        type = 'object',
        properties = {
          path = { type = 'string', description = 'File path to write' },
          content = { type = 'string', description = 'Full content to write to the file' },
        },
        required = { 'path', 'content' },
      },
    },
  },
}

--- Execute a tool by name with the given arguments. Returns string result.
local function execute_tool(name, raw_args)
  local ok, args = pcall(vim.json.decode, raw_args)
  if not ok then return 'Error: invalid JSON arguments: ' .. raw_args end

  if name == 'read_file' then
    local path = vim.fn.expand(args.path)
    if vim.fn.filereadable(path) == 0 then return 'Error: file not found: ' .. path end
    local lines = vim.fn.readfile(path)
    local content = table.concat(lines, '\n')
    -- Truncate very large files
    if #content > 100000 then
      content = content:sub(1, 100000) .. '\n\n... (truncated at 100KB)'
    end
    return content

  elseif name == 'list_directory' then
    local path = vim.fn.expand(args.path or vim.fn.getcwd())
    if vim.fn.isdirectory(path) == 0 then return 'Error: directory not found: ' .. path end
    local entries = vim.fn.readdir(path)
    local result = {}
    for _, e in ipairs(entries) do
      local full = path .. '/' .. e
      if vim.fn.isdirectory(full) == 1 then
        result[#result + 1] = e .. '/'
      else
        result[#result + 1] = e
      end
    end
    return table.concat(result, '\n')

  elseif name == 'find_files' then
    local base = vim.fn.expand(args.path or vim.fn.getcwd())
    local pattern = base .. '/' .. args.pattern
    local files = vim.fn.glob(pattern, false, true)
    if #files > 200 then
      local truncated = {}
      for i = 1, 200 do truncated[i] = files[i] end
      truncated[201] = '... (' .. (#files - 200) .. ' more files)'
      return table.concat(truncated, '\n')
    end
    return #files > 0 and table.concat(files, '\n') or 'No files found matching: ' .. args.pattern

  elseif name == 'grep_search' then
    local path = vim.fn.expand(args.path or vim.fn.getcwd())
    local pattern = args.pattern
    local cmd
    if vim.fn.executable('rg') == 1 then
      cmd = 'rg --no-heading -n -i --max-count=200'
      if args.include then cmd = cmd .. ' --glob "' .. args.include .. '"' end
      cmd = cmd .. ' -- ' .. vim.fn.shellescape(pattern) .. ' ' .. vim.fn.shellescape(path)
    elseif vim.fn.has('win32') == 1 then
      local search_path = path
      if args.include then search_path = path .. '\\' .. args.include end
      cmd = 'findstr /S /I /N /C:' .. vim.fn.shellescape(pattern) .. ' ' .. vim.fn.shellescape(search_path)
    else
      cmd = 'grep -rn -i --max-count=200'
      if args.include then cmd = cmd .. ' --include="' .. args.include .. '"' end
      cmd = cmd .. ' -- ' .. vim.fn.shellescape(pattern) .. ' ' .. vim.fn.shellescape(path)
    end
    local result = vim.fn.system(cmd)
    if vim.v.shell_error ~= 0 and result == '' then
      return 'No matches found for: ' .. pattern
    end
    return result

  elseif name == 'write_file' then
    local path = vim.fn.expand(args.path)
    local dir = vim.fn.fnamemodify(path, ':h')
    if vim.fn.isdirectory(dir) == 0 then
      vim.fn.mkdir(dir, 'p')
    end
    local lines = vim.split(args.content, '\n', { plain = true })
    vim.fn.writefile(lines, path)
    return 'File written successfully: ' .. path

  else
    return 'Error: unknown tool: ' .. name
  end
end

-- ═══════════════════════════════════════════════════════════════════════
-- Streaming Chat Completions
-- ═══════════════════════════════════════════════════════════════════════

local function send_to_api(token, on_chunk, on_done, on_error, opts)
  opts = opts or {}
  local request = {
    model = M.config.model,
    messages = state.messages,
    stream = true,
    temperature = 0.1,
    n = 1,
  }
  if opts.tools then
    request.tools = opts.tools
  end

  local body = vim.json.encode(request)

  -- Write body to a temp file so we never have to shell-escape JSON.
  local tmpfile = vim.fn.tempname()
  vim.fn.writefile({ body }, tmpfile)

  local pending = ''
  local pending_tool_calls = {}  -- accumulate tool_calls from SSE deltas (keyed by index)
  local tool_call_count = 0      -- track how many tool calls we've seen

  --- Helper to process a single SSE data line.
  local function process_sse(payload)
    if payload == '[DONE]' then
      -- Convert sparse table to dense array, skip incomplete entries
      local tcs = {}
      for _, v in pairs(pending_tool_calls) do
        if type(v) == 'table' and v.id and v.id ~= '' and v['function'] and v['function'].name ~= '' then
          tcs[#tcs + 1] = v
        end
      end
      vim.schedule(function() on_done(#tcs > 0 and tcs or nil) end)
    elseif payload ~= '' then
      local ok2, chunk = pcall(vim.json.decode, payload)
      if ok2 and chunk and chunk.choices and chunk.choices[1] then
        local delta = chunk.choices[1].delta
        -- Regular content
        if delta and delta.content and type(delta.content) == 'string' then
          vim.schedule(function() on_chunk(delta.content) end)
        end
        -- Tool calls (streamed incrementally)
        if delta and delta.tool_calls then
          for _, tc in ipairs(delta.tool_calls) do
            local idx = (tc.index or 0) + 1  -- Lua is 1-indexed
            if not pending_tool_calls[idx] then
              tool_call_count = tool_call_count + 1
              pending_tool_calls[idx] = {
                id = '',
                type = 'function',
                ['function'] = {
                  name = '',
                  arguments = '',
                },
              }
            end
            local ptc = pending_tool_calls[idx]
            if tc.id and tc.id ~= '' then ptc.id = tc.id end
            if tc.type then ptc.type = tc.type end
            if tc['function'] then
              if tc['function'].name and tc['function'].name ~= '' then
                ptc['function'].name = tc['function'].name
              end
              if tc['function'].arguments then
                ptc['function'].arguments = ptc['function'].arguments .. tc['function'].arguments
              end
            end
          end
        end
      end
    end
  end

  state.current_job = vim.fn.jobstart({
    curl_cmd(), '-sS', '--no-buffer',
    '-X', 'POST',
    '-H', 'Authorization: Bearer ' .. token,
    '-H', 'Content-Type: application/json',
    '-H', 'Editor-Version: Neovim/' .. tostring(vim.version()),
    '-H', 'Copilot-Integration-Id: vscode-chat',
    '-H', 'OpenAI-Intent: conversation-panel',
    '-d', '@' .. tmpfile,
    'https://api.githubcopilot.com/chat/completions',
  }, {
    on_stdout = function(_, data)
      if not data then return end
      data[1] = pending .. data[1]
      pending = data[#data]

      for i = 1, #data - 1 do
        local line = data[i]
        if line:match('^data: ') then
          process_sse(line:sub(7))
        elseif line:match('^{') then
          local ok2, obj = pcall(vim.json.decode, line)
          if ok2 and obj and obj.error then
            vim.schedule(function()
              on_error(obj.error.message or vim.inspect(obj.error))
            end)
          end
        end
      end
    end,
    on_stderr = function(_, data)
      local err = vim.trim(table.concat(data, ''))
      if err ~= '' then
        vim.schedule(function() on_error('curl: ' .. err) end)
      end
    end,
    on_exit = function(_, exit_code)
      vim.fn.delete(tmpfile)
      state.current_job = nil
      if pending ~= '' then
        local line = pending
        pending = ''
        if line:match('^data: ') then
          process_sse(line:sub(7))
        elseif line:match('^{') then
          local ok2, obj = pcall(vim.json.decode, line)
          if ok2 and obj and obj.error then
            vim.schedule(function()
              on_error(obj.error.message or vim.inspect(obj.error))
            end)
          end
        end
      end
      if exit_code ~= 0 and not state.first_chunk_received then
        vim.schedule(function()
          on_error('API request failed (curl exit ' .. exit_code .. ')')
        end)
      end
      state.streaming = false
    end,
  })
end

-- ═══════════════════════════════════════════════════════════════════════
-- UI helpers
-- ═══════════════════════════════════════════════════════════════════════

local function buf_ok(b) return b and vim.api.nvim_buf_is_valid(b) end
local function win_ok(w) return w and vim.api.nvim_win_is_valid(w) end

--- Append text (may contain newlines) at the very end of the chat buffer.
local function chat_append(text)
  if not buf_ok(state.chat_buf) then return end

  vim.bo[state.chat_buf].modifiable = true
  local parts = vim.split(text, '\n', { plain = true })
  local count = vim.api.nvim_buf_line_count(state.chat_buf)
  local last  = vim.api.nvim_buf_get_lines(state.chat_buf, count - 1, count, false)[1] or ''

  -- Merge first fragment onto the current last line
  vim.api.nvim_buf_set_lines(state.chat_buf, count - 1, count, false, { last .. parts[1] })

  -- Append remaining complete lines
  if #parts > 1 then
    local rest = {}
    for i = 2, #parts do rest[#rest + 1] = parts[i] end
    vim.api.nvim_buf_set_lines(state.chat_buf, count, count, false, rest)
  end

  -- Auto-scroll
  if win_ok(state.chat_win) then
    local new_count = vim.api.nvim_buf_line_count(state.chat_buf)
    vim.api.nvim_win_set_cursor(state.chat_win, { new_count, 0 })
  end
end

--- Overwrite the chat buffer entirely.
local function chat_set(lines)
  if not buf_ok(state.chat_buf) then return end
  vim.bo[state.chat_buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.chat_buf, 0, -1, false, lines)
end

-- ═══════════════════════════════════════════════════════════════════════
-- Persistent storage & session management
-- ═══════════════════════════════════════════════════════════════════════

--- Return the directory used for storing chat sessions.
local function get_data_dir()
  local dir = vim.fn.stdpath('data') .. '/copilot-chat'
  if vim.fn.isdirectory(dir) == 0 then
    vim.fn.mkdir(dir, 'p')
  end
  return dir
end

--- Return the full path for a named session file.
local function session_file(name)
  return get_data_dir() .. '/' .. name .. '.json'
end

--- Save current messages to the named session (defaults to current session).
local function save_session(name)
  name = name or state.current_session
  if not name or #state.messages == 0 then return end
  local data = {
    messages = state.messages,
    model = M.config.model,
    timestamp = os.time(),
  }
  local ok, json = pcall(vim.json.encode, data)
  if ok then
    vim.fn.writefile({ json }, session_file(name))
  end
end

--- Load a named session. Returns true on success.
local function load_session(name)
  local path = session_file(name)
  if vim.fn.filereadable(path) == 0 then return false end
  local raw = table.concat(vim.fn.readfile(path), '\n')
  local ok, data = pcall(vim.json.decode, raw)
  if not ok or not data or not data.messages then return false end
  state.messages = data.messages
  state.current_session = name
  return true
end

--- List all saved sessions with metadata.
local function list_sessions()
  local dir = get_data_dir()
  local files = vim.fn.glob(dir .. '/*.json', false, true)
  local sessions = {}
  for _, f in ipairs(files) do
    local name = vim.fn.fnamemodify(f, ':t:r')
    local raw = table.concat(vim.fn.readfile(f), '\n')
    local ok2, data = pcall(vim.json.decode, raw)
    local ts = (ok2 and data and data.timestamp) or 0
    local model = (ok2 and data and data.model) or '?'
    local msg_count = (ok2 and data and data.messages) and #data.messages or 0
    table.insert(sessions, { name = name, timestamp = ts, model = model, message_count = msg_count })
  end
  table.sort(sessions, function(a, b) return a.timestamp > b.timestamp end)
  return sessions
end

--- Delete a session file by name.
local function delete_session_file(name)
  local path = session_file(name)
  if vim.fn.filereadable(path) == 1 then
    vim.fn.delete(path)
    return true
  end
  return false
end

--- Build the header line showing model, session, and active agent.
local function header_line(model, session)
  model = model or M.config.model
  session = session or state.current_session or 'unsaved'
  local agent_str = state.current_agent and ('  @' .. state.current_agent.name) or ''
  return '# Copilot Chat  (' .. model .. ')  [' .. session .. ']' .. agent_str
end

--- Render the chat buffer from the current messages array.
local function render_messages()
  if not buf_ok(state.chat_buf) then return end
  local lines = {
    header_line(),
    '',
    '_Type in the input buffer below, then press_ `<CR>` _to send._',
    '_`gm` model  `gr` reset  `gs` stop  `gn` new  `gl` sessions  `go` agent  `q` close_',
    '_`/file <path>` include file  `/dir <path>` list dir  `/agent <name>` switch agent_',
    '',
    '---',
    '',
  }
  for _, msg in ipairs(state.messages) do
    if msg.role == 'user' and msg.content then
      table.insert(lines, '## You')
      table.insert(lines, '')
      for _, l in ipairs(vim.split(msg.content, '\n', { plain = true })) do
        table.insert(lines, l)
      end
      table.insert(lines, '')
    elseif msg.role == 'assistant' and msg.content then
      table.insert(lines, '## Copilot')
      table.insert(lines, '')
      for _, l in ipairs(vim.split(msg.content, '\n', { plain = true })) do
        table.insert(lines, l)
      end
      table.insert(lines, '')
      table.insert(lines, '---')
      table.insert(lines, '')
    end
  end
  chat_set(lines)
  -- scroll to bottom
  if win_ok(state.chat_win) then
    local count = vim.api.nvim_buf_line_count(state.chat_buf)
    vim.api.nvim_win_set_cursor(state.chat_win, { count, 0 })
  end
end

--- Process /file and /dir slash commands in user input.
local function process_slash_commands(text)
  local result_lines = {}
  local extra_context = {}

  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    local file_path = line:match('^/file%s+(.+)$')
    local dir_path = line:match('^/dir%s+(.+)$')
    local agent_name = line:match('^/agent%s+(.+)$')
    if agent_name then
      agent_name = vim.trim(agent_name)
      if agent_name == 'none' or agent_name == 'off' then
        state.current_agent = nil
        table.insert(result_lines, '_Agent deactivated._')
      else
        local agents = list_agents()
        local found = nil
        for _, a in ipairs(agents) do
          if a.name == agent_name then found = a; break end
        end
        if found then
          state.current_agent = found
          -- Reset messages so agent instructions go into the system prompt
          state.messages = {}
          table.insert(result_lines, '_Using agent: **' .. found.name .. '**_')
        else
          table.insert(result_lines, line .. '  _(agent not found)_')
        end
      end
    elseif file_path then
      file_path = vim.fn.expand(vim.trim(file_path))
      if vim.fn.filereadable(file_path) == 1 then
        local content = table.concat(vim.fn.readfile(file_path), '\n')
        local ft = vim.filetype.match({ filename = file_path }) or ''
        table.insert(extra_context,
          'Contents of `' .. file_path .. '`:\n```' .. ft .. '\n' .. content .. '\n```')
      else
        table.insert(result_lines, line .. '  _(file not found)_')
      end
    elseif dir_path then
      dir_path = vim.fn.expand(vim.trim(dir_path))
      if vim.fn.isdirectory(dir_path) == 1 then
        local entries = vim.fn.readdir(dir_path)
        local listing = {}
        for _, entry in ipairs(entries) do
          local full = dir_path .. '/' .. entry
          if vim.fn.isdirectory(full) == 1 then
            table.insert(listing, entry .. '/')
          else
            table.insert(listing, entry)
          end
        end
        table.insert(extra_context,
          'Directory listing of `' .. dir_path .. '`:\n```\n' .. table.concat(listing, '\n') .. '\n```')
      else
        table.insert(result_lines, line .. '  _(directory not found)_')
      end
    else
      table.insert(result_lines, line)
    end
  end

  local final = table.concat(result_lines, '\n')
  if #extra_context > 0 then
    final = final .. '\n\n' .. table.concat(extra_context, '\n\n')
  end
  return final
end

-- ═══════════════════════════════════════════════════════════════════════
-- Custom agent support
-- ═══════════════════════════════════════════════════════════════════════

--- Discover all .github/agents/ directories by walking up from cwd and
--- checking configured extra dirs.  Returns a de-duplicated list of dirs.
local function find_agent_dirs()
  local seen = {}
  local dirs = {}
  local function add(d)
    local norm = vim.fn.fnamemodify(d, ':p'):gsub('[/\\]+$', '')
    if not seen[norm] then
      seen[norm] = true
      dirs[#dirs + 1] = norm
    end
  end

  -- Walk upward from cwd looking for .github/agents/
  local dir = vim.fn.getcwd()
  for _ = 1, 20 do
    local candidate = dir .. '/.github/agents'
    if vim.fn.isdirectory(candidate) == 1 then
      add(candidate)
    end
    local parent = vim.fn.fnamemodify(dir, ':h')
    if parent == dir then break end
    dir = parent
  end

  -- Check each configured extra dir for .github/agents/
  for _, base in ipairs(M.config.agent_dirs or {}) do
    local expanded = vim.fn.expand(base)
    local candidate = expanded .. '/.github/agents'
    if vim.fn.isdirectory(candidate) == 1 then
      add(candidate)
    end
  end

  return dirs
end

--- List all available agents.  Returns { { name, path, description }, ... }
local function list_agents()
  local agent_dirs = find_agent_dirs()
  local agents = {}
  local seen = {}
  for _, d in ipairs(agent_dirs) do
    local files = vim.fn.glob(d .. '/*.agent.md', false, true)
    for _, f in ipairs(files) do
      local name = vim.fn.fnamemodify(f, ':t'):gsub('%.agent%.md$', '')
      if not seen[name] then
        seen[name] = true
        -- Parse description from YAML frontmatter
        local desc = ''
        local lines = vim.fn.readfile(f, '', 10)
        local in_frontmatter = false
        for _, line in ipairs(lines) do
          if line:match('^%-%-%-') then
            if in_frontmatter then break end
            in_frontmatter = true
          elseif in_frontmatter then
            local d_match = line:match("^description:%s*['\"]?(.-)['\"]?%s*$")
            if d_match then desc = d_match end
          end
        end
        agents[#agents + 1] = { name = name, path = f, description = desc }
      end
    end
  end
  table.sort(agents, function(a, b) return a.name < b.name end)

  -- Filter by allowed_agents whitelist if configured
  if M.config.allowed_agents then
    local allowed = {}
    for _, name in ipairs(M.config.allowed_agents) do allowed[name] = true end
    local filtered = {}
    for _, a in ipairs(agents) do
      if allowed[a.name] then filtered[#filtered + 1] = a end
    end
    agents = filtered
  end

  return agents
end

--- Read an agent file and return its full markdown content (without frontmatter).
local function load_agent_content(path)
  if vim.fn.filereadable(path) == 0 then return nil end
  local raw_lines = vim.fn.readfile(path)
  local result = {}
  local in_frontmatter = false
  local past_frontmatter = false
  for _, line in ipairs(raw_lines) do
    if not past_frontmatter then
      if line:match('^%-%-%-') then
        if in_frontmatter then
          past_frontmatter = true
        else
          in_frontmatter = true
        end
      end
    else
      result[#result + 1] = line
    end
  end
  -- If no frontmatter found, return all lines
  if not past_frontmatter then
    return table.concat(raw_lines, '\n')
  end
  return table.concat(result, '\n')
end

--- Build the effective system prompt, incorporating active agent if any.
local function build_system_prompt()
  local sys = M.config.system_prompt

  if state.current_agent then
    local content = load_agent_content(state.current_agent.path)
    if content then
      sys = content .. '\n\n---\n\n' .. sys
    end
  end

  if M.config.auto_include_buffer then
    local ctx = get_source_context()
    if ctx then
      sys = sys .. '\n\nThe user is currently editing this file:\n'
        .. 'File: ' .. ctx.path .. '\n'
        .. 'Filetype: ' .. ctx.filetype .. '\n'
        .. 'Lines: ' .. ctx.line_count .. '\n\n'
        .. '```' .. ctx.filetype .. '\n' .. ctx.content .. '\n```'
    end
  end

  return sys
end

-- ═══════════════════════════════════════════════════════════════════════
-- Buffer / Window management
-- ═══════════════════════════════════════════════════════════════════════

--- Wipe any existing buffer with the given name so we can reuse it.
local function wipe_stale_buf(name)
  local existing = vim.fn.bufnr(name)
  if existing ~= -1 then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end
end

local function ensure_chat_buf()
  if buf_ok(state.chat_buf) then return state.chat_buf end
  wipe_stale_buf('copilot-chat://chat')
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, 'copilot-chat://chat')
  vim.bo[buf].filetype  = 'markdown'
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].swapfile  = false
  vim.bo[buf].buflisted = false
  state.chat_buf = buf
  return buf
end

local function ensure_input_buf()
  if buf_ok(state.input_buf) then return state.input_buf end
  wipe_stale_buf('copilot-chat://input')
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, 'copilot-chat://input')
  vim.bo[buf].buftype   = 'nofile'
  vim.bo[buf].swapfile  = false
  vim.bo[buf].filetype  = 'markdown'
  vim.bo[buf].buflisted = false
  state.input_buf = buf
  return buf
end

local function setup_buf_keymaps()
  -- ── Input buffer ──────────────────────────────────────────────────
  local iopts = { buffer = state.input_buf, noremap = true, silent = true }
  vim.keymap.set('n', '<CR>',  function() M.send() end, iopts)
  vim.keymap.set('i', '<C-CR>', function() vim.cmd('stopinsert'); M.send() end, iopts)
  vim.keymap.set({ 'n', 'i' }, '<C-s>', function() vim.cmd('stopinsert'); M.send() end, iopts)
  vim.keymap.set('n', 'q',  function() M.close() end, iopts)
  vim.keymap.set('n', 'gm', function() M.pick_model() end, iopts)
  vim.keymap.set('n', 'gr', function() M.reset() end, iopts)
  vim.keymap.set('n', 'gs', function() M.stop() end, iopts)

  -- Prompt history (Up/Down in input buffer)
  vim.keymap.set('n', '<Up>', function() M.prompt_history_prev() end, iopts)
  vim.keymap.set('n', '<Down>', function() M.prompt_history_next() end, iopts)
  vim.keymap.set('i', '<Up>', function() M.prompt_history_prev() end, iopts)
  vim.keymap.set('i', '<Down>', function() M.prompt_history_next() end, iopts)

  -- ── Chat buffer ───────────────────────────────────────────────────
  local copts = { buffer = state.chat_buf, noremap = true, silent = true }
  vim.keymap.set('n', 'q',  function() M.close() end, copts)
  vim.keymap.set('n', 'gm', function() M.pick_model() end, copts)
  vim.keymap.set('n', 'gr', function() M.reset() end, copts)
  vim.keymap.set('n', 'gs', function() M.stop() end, copts)
  vim.keymap.set('n', 'i', function()
    if win_ok(state.input_win) then
      vim.api.nvim_set_current_win(state.input_win)
      vim.cmd('startinsert')
    end
  end, copts)
  vim.keymap.set('n', 'ga', function() M.apply_last_code_block() end,
    vim.tbl_extend('force', copts, { desc = 'Apply last code block to source buffer' }))
  vim.keymap.set('n', 'ga', function() M.apply_last_code_block() end,
    vim.tbl_extend('force', iopts, { desc = 'Apply last code block to source buffer' }))

  -- Session keymaps
  vim.keymap.set('n', 'gn', function() M.new_session() end, copts)
  vim.keymap.set('n', 'gn', function() M.new_session() end, iopts)
  vim.keymap.set('n', 'gl', function() M.switch_session() end, copts)
  vim.keymap.set('n', 'gl', function() M.switch_session() end, iopts)

  -- Agent keymaps
  vim.keymap.set('n', 'go', function() M.pick_agent() end,
    vim.tbl_extend('force', copts, { desc = 'Pick agent' }))
  vim.keymap.set('n', 'go', function() M.pick_agent() end,
    vim.tbl_extend('force', iopts, { desc = 'Pick agent' }))
end

-- ═══════════════════════════════════════════════════════════════════════
-- Public API
-- ═══════════════════════════════════════════════════════════════════════

--- Get the content and metadata of the source buffer.
get_source_context = function()
  local bufnr = state.source_buf
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then return nil end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' then return nil end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ft = vim.bo[bufnr].filetype or ''
  return {
    path = name,
    filetype = ft,
    content = table.concat(lines, '\n'),
    line_count = #lines,
  }
end

--- Apply a code block to the source buffer (replace entire content).
function M.apply_last_code_block()
  if not buf_ok(state.chat_buf) then
    vim.notify('Copilot Chat: No chat buffer', vim.log.levels.WARN)
    return
  end
  if not state.source_buf or not vim.api.nvim_buf_is_valid(state.source_buf) then
    vim.notify('Copilot Chat: No source buffer to apply to', vim.log.levels.WARN)
    return
  end

  local chat_lines = vim.api.nvim_buf_get_lines(state.chat_buf, 0, -1, false)

  -- Find the last fenced code block in the chat
  local block_start, block_end
  for i = #chat_lines, 1, -1 do
    local line = chat_lines[i]
    if line:match('^```$') or line:match('^```%s*$') then
      if block_end then
        block_start = i + 1
        break
      else
        block_end = i - 1
      end
    elseif line:match('^```%w') then
      if block_end then
        block_start = i + 1
        break
      end
    end
  end

  if not block_start or not block_end or block_start > block_end then
    vim.notify('Copilot Chat: No code block found in chat', vim.log.levels.WARN)
    return
  end

  local code_lines = {}
  for i = block_start, block_end do
    table.insert(code_lines, chat_lines[i])
  end

  -- Apply to source buffer
  vim.api.nvim_buf_set_lines(state.source_buf, 0, -1, false, code_lines)
  vim.notify('Copilot Chat: Applied ' .. #code_lines .. ' lines to buffer', vim.log.levels.INFO)
end

function M.open()
  if win_ok(state.chat_win) then
    if win_ok(state.input_win) then vim.api.nvim_set_current_win(state.input_win) end
    return
  end

  -- Remember which buffer/window the user was in
  state.source_buf = vim.api.nvim_get_current_buf()
  state.source_win = vim.api.nvim_get_current_win()

  local chat_buf  = ensure_chat_buf()
  local input_buf = ensure_input_buf()

  -- Right-side vertical split → chat
  vim.cmd('botright vsplit')
  state.chat_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(state.chat_win, chat_buf)
  vim.api.nvim_win_set_width(state.chat_win, M.config.chat_width)
  vim.wo[state.chat_win].wrap           = true
  vim.wo[state.chat_win].linebreak      = true
  vim.wo[state.chat_win].number         = false
  vim.wo[state.chat_win].relativenumber = false
  vim.wo[state.chat_win].signcolumn     = 'no'
  vim.wo[state.chat_win].cursorline     = false
  vim.wo[state.chat_win].conceallevel   = 2

  -- Horizontal split below chat → input
  vim.cmd('belowright split')
  state.input_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(state.input_win, input_buf)
  vim.api.nvim_win_set_height(state.input_win, M.config.input_height)
  vim.wo[state.input_win].wrap           = true
  vim.wo[state.input_win].linebreak      = true
  vim.wo[state.input_win].number         = false
  vim.wo[state.input_win].relativenumber = false
  vim.wo[state.input_win].signcolumn     = 'no'

  setup_buf_keymaps()

  -- Load session and render, or show welcome header
  if vim.api.nvim_buf_line_count(chat_buf) <= 1
    and (vim.api.nvim_buf_get_lines(chat_buf, 0, 1, false)[1] or '') == '' then
    if load_session(state.current_session) and #state.messages > 0 then
      render_messages()
    else
      chat_set({
        header_line(),
        '',
        '_Type in the input buffer below, then press_ `<CR>` _(normal) or_ `<C-s>` _to send._',
        '_`gm` model  `gr` reset  `gs` stop  `gn` new  `gl` sessions  `go` agent  `q` close_',
        '_`/file <path>` include file  `/dir <path>` list dir  `/agent <name>` switch agent_',
        '',
        '---',
        '',
      })
    end
  end

  -- Clean up both windows when either is closed externally
  local augroup = vim.api.nvim_create_augroup('CopilotChatWinClose', { clear = true })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = augroup,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if closed == state.chat_win or closed == state.input_win then
        vim.schedule(function() M.close() end)
      end
    end,
  })

  vim.api.nvim_set_current_win(state.input_win)
  vim.cmd('startinsert')
end

function M.close()
  if state.current_job then
    vim.fn.jobstop(state.current_job)
    state.current_job = nil
    state.streaming = false
  end
  stop_spinner()
  save_session()
  -- Close input first (it's nested inside the chat column)
  if win_ok(state.input_win) then pcall(vim.api.nvim_win_close, state.input_win, true) end
  if win_ok(state.chat_win)  then pcall(vim.api.nvim_win_close, state.chat_win, true)  end
  state.chat_win  = nil
  state.input_win = nil
  pcall(vim.api.nvim_del_augroup_by_name, 'CopilotChatWinClose')
end

function M.toggle()
  if win_ok(state.chat_win) then M.close() else M.open() end
end

--- Send the content of the input buffer (or the supplied text) as a user message.
function M.send(text)
  if state.streaming then
    vim.notify('Copilot Chat: Still streaming — press gs to stop.', vim.log.levels.WARN)
    return
  end

  -- Read from input buffer when no text is supplied
  if not text then
    if not buf_ok(state.input_buf) then return end
    local lines = vim.api.nvim_buf_get_lines(state.input_buf, 0, -1, false)
    text = table.concat(lines, '\n')
    vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, { '' })
  end

  text = vim.trim(text)
  if text == '' then return end

  -- Save to prompt history (avoid duplicates of last entry)
  if #state.prompt_history == 0 or state.prompt_history[#state.prompt_history] ~= text then
    table.insert(state.prompt_history, text)
  end
  state.prompt_history_idx = 0

  -- Process /file and /dir slash commands
  text = process_slash_commands(text)

  -- First message gets a system prompt + buffer context + agent instructions
  if #state.messages == 0 then
    local sys = build_system_prompt()
    table.insert(state.messages, { role = 'system', content = sys })
  end
  table.insert(state.messages, { role = 'user', content = text })

  -- Render in chat
  chat_append('## You\n\n' .. text .. '\n\n')
  chat_append('## Copilot (' .. M.config.model .. ')\n\n')

  state.streaming = true
  local use_tools = state.current_agent ~= nil
  local tool_round = 0
  local max_tool_rounds = 25  -- safety limit

  -- Snapshot thoughts dir timestamps before we start (for detecting new files)
  local thoughts_before = {}
  local thoughts_tdir = nil
  if M.config.thoughts_dir and state.current_agent then
    thoughts_tdir = vim.fn.fnamemodify(vim.fn.expand(M.config.thoughts_dir), ':p'):gsub('[/\\]+$', '')
    if vim.fn.isdirectory(thoughts_tdir) == 1 then
      local files = vim.fn.glob(thoughts_tdir .. '/**/*.md', false, true)
      for _, f in ipairs(files) do
        local norm = vim.fn.fnamemodify(f, ':p')
        thoughts_before[norm] = vim.fn.getftime(f)
      end
    end
  end

  --- Finish the conversation turn (called when we get final content, not tool calls).
  local function finish_turn(full_response)
    table.insert(state.messages, { role = 'assistant', content = full_response })
    chat_append('\n\n---\n\n')
    state.streaming = false
    save_session()

    -- Auto-open new thoughts files for plan/research agents
    if thoughts_tdir and state.current_agent then
      local agent_name = state.current_agent.name
      if agent_name == 'create_plan' or agent_name == 'research_codebase' then
        if vim.fn.isdirectory(thoughts_tdir) == 1 then
          local files = vim.fn.glob(thoughts_tdir .. '/**/*.md', false, true)
          local newest, newest_time = nil, 0
          for _, f in ipairs(files) do
            local norm = vim.fn.fnamemodify(f, ':p')
            local mtime = vim.fn.getftime(f)
            local was_before = thoughts_before[norm]
            -- New file or modified since we started
            if (not was_before or mtime > was_before) and mtime > newest_time then
              newest = f
              newest_time = mtime
            end
          end
          -- If nothing found via timestamp, check tool messages for write_file calls
          if not newest then
            for _, msg in ipairs(state.messages) do
              if msg.role == 'assistant' and msg.tool_calls then
                for _, tc in ipairs(msg.tool_calls) do
                  if tc['function'] and tc['function'].name == 'write_file' then
                    local ok_p, args = pcall(vim.json.decode, tc['function'].arguments)
                    if ok_p and args and args.path then
                      local written = vim.fn.fnamemodify(vim.fn.expand(args.path), ':p')
                      if written:match('%.md$') and vim.fn.filereadable(written) == 1 then
                        local mtime = vim.fn.getftime(written)
                        if mtime > newest_time then
                          newest = written
                          newest_time = mtime
                        end
                      end
                    end
                  end
                end
              end
            end
          end
          if newest then
            if win_ok(state.source_win) then
              vim.api.nvim_set_current_win(state.source_win)
            end
            vim.cmd('edit ' .. vim.fn.fnameescape(newest))
            vim.notify('Copilot Chat: opened ' .. vim.fn.fnamemodify(newest, ':t'))
          end
        end
      end
    end
  end

  --- Run one round of the API call. If tools are returned, execute and loop.
  local function run_round(token)
    local response_parts = {}
    start_spinner()

    send_to_api(
      token,
      function(content)                           -- on_chunk
        if not state.first_chunk_received then
          state.first_chunk_received = true
          stop_spinner()
        end
        response_parts[#response_parts + 1] = content
        chat_append(content)
      end,
      function(tool_calls)                        -- on_done(tool_calls_or_nil)
        stop_spinner()

        if tool_calls and #tool_calls > 0 and use_tools then
          tool_round = tool_round + 1
          if tool_round > max_tool_rounds then
            chat_append('\n\n_⚠ Tool call limit reached._\n\n---\n\n')
            local full = table.concat(response_parts, '')
            finish_turn(full)
            return
          end

          -- Collect any partial content the model sent alongside tool calls
          local partial = table.concat(response_parts, '')

          -- Add the assistant message with tool_calls
          -- The API requires content to be null when only tool_calls are present
          local assistant_msg = {
            role = 'assistant',
            tool_calls = tool_calls,
          }
          if partial ~= '' then
            assistant_msg.content = partial
          end
          table.insert(state.messages, assistant_msg)

          -- Show tool calls in the chat buffer
          chat_append('\n')
          for _, tc in ipairs(tool_calls) do
            local fn_name = tc['function'].name
            local fn_args = tc['function'].arguments
            local ok_args, parsed = pcall(vim.json.decode, fn_args)

            -- Show a compact summary of the tool call
            local summary = fn_name
            if ok_args and parsed then
              if fn_name == 'read_file' then
                summary = '📄 Reading: ' .. (parsed.path or '?')
              elseif fn_name == 'list_directory' then
                summary = '📁 Listing: ' .. (parsed.path or '.')
              elseif fn_name == 'find_files' then
                summary = '🔍 Finding: ' .. (parsed.pattern or '?')
              elseif fn_name == 'grep_search' then
                summary = '🔎 Searching: "' .. (parsed.pattern or '?') .. '"'
              elseif fn_name == 'write_file' then
                summary = '✏️  Writing: ' .. (parsed.path or '?')
              end
            end
            chat_append('`' .. summary .. '`\n')
          end
          chat_append('\n')

          -- Execute each tool call and add results
          for _, tc in ipairs(tool_calls) do
            if tc.id and tc.id ~= '' and tc['function'] and tc['function'].name ~= '' then
              local fn_name = tc['function'].name
              local fn_args = tc['function'].arguments
              local result = execute_tool(fn_name, fn_args)
              table.insert(state.messages, {
                role = 'tool',
                tool_call_id = tc.id,
                content = result,
              })
            end
          end

          -- Continue the loop with another API call
          response_parts = {}
          run_round(token)
        else
          -- No tool calls — final content response
          local full = table.concat(response_parts, '')
          finish_turn(full)
        end
      end,
      function(err)                               -- on_error
        abort_streaming(err)
      end,
      use_tools and { tools = tool_defs } or nil
    )
  end

  with_token(
    function(token) run_round(token) end,
    function(err) abort_streaming(err) end
  )
end

--- Open chat and ask a question, optionally with code context.
function M.ask(prompt, context)
  M.open()
  if context and context ~= '' then
    local ft = vim.bo.filetype or ''
    prompt = (prompt or '') .. '\n\n```' .. ft .. '\n' .. context .. '\n```'
  end
  if prompt and vim.trim(prompt) ~= '' then
    M.send(prompt)
  end
end

--- Stop the current streaming response.
function M.stop()
  if state.current_job then
    stop_spinner()
    vim.fn.jobstop(state.current_job)
    state.current_job = nil
    state.streaming = false
    chat_append('\n\n_[Stopped]_\n\n---\n\n')
    vim.notify('Copilot Chat: response stopped')
  end
end

--- Navigate to the previous prompt in history.
function M.prompt_history_prev()
  if #state.prompt_history == 0 then return end
  if not buf_ok(state.input_buf) then return end

  if state.prompt_history_idx == 0 then
    -- Save current input as scratch before entering history
    local lines = vim.api.nvim_buf_get_lines(state.input_buf, 0, -1, false)
    state._history_scratch = table.concat(lines, '\n')
    state.prompt_history_idx = #state.prompt_history
  else
    state.prompt_history_idx = math.max(1, state.prompt_history_idx - 1)
  end

  local entry = state.prompt_history[state.prompt_history_idx]
  local entry_lines = vim.split(entry, '\n', { plain = true })
  vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, entry_lines)
end

--- Navigate to the next prompt in history (or back to scratch).
function M.prompt_history_next()
  if state.prompt_history_idx == 0 then return end
  if not buf_ok(state.input_buf) then return end

  state.prompt_history_idx = state.prompt_history_idx + 1
  if state.prompt_history_idx > #state.prompt_history then
    -- Past end of history — restore scratch
    state.prompt_history_idx = 0
    local scratch = state._history_scratch or ''
    local lines = vim.split(scratch, '\n', { plain = true })
    vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, lines)
  else
    local entry = state.prompt_history[state.prompt_history_idx]
    local entry_lines = vim.split(entry, '\n', { plain = true })
    vim.api.nvim_buf_set_lines(state.input_buf, 0, -1, false, entry_lines)
  end
end

--- Pick a model via vim.ui.select.
function M.pick_model()
  vim.ui.select(M.config.available_models, {
    prompt = 'Select model:',
    format_item = function(m)
      return m == M.config.model and (m .. '  (current)') or m
    end,
  }, function(choice)
    if not choice then return end
    M.config.model = choice
    vim.notify('Copilot Chat: model -> ' .. choice)
    -- Update the header
    if buf_ok(state.chat_buf) then
      local first = vim.api.nvim_buf_get_lines(state.chat_buf, 0, 1, false)[1] or ''
      if first:match('^# Copilot Chat') then
        vim.bo[state.chat_buf].modifiable = true
        vim.api.nvim_buf_set_lines(state.chat_buf, 0, 1, false,
          { header_line(choice) })
      end
    end
  end)
end

--- Clear the conversation history and chat buffer (preserves agent selection).
function M.reset()
  state.messages = {}
  delete_session_file(state.current_session)
  if state.current_job then
    vim.fn.jobstop(state.current_job)
    state.current_job = nil
    state.streaming = false
  end
  stop_spinner()
  if buf_ok(state.chat_buf) then
    chat_set({
      header_line(),
      '',
      '_Conversation reset._',
      '',
      '---',
      '',
    })
  end
  vim.notify('Copilot Chat: conversation reset')
end

-- ═══════════════════════════════════════════════════════════════════════
-- Session management (public API)
-- ═══════════════════════════════════════════════════════════════════════

--- Save the current session, optionally with a new name.
function M.save_session(name)
  if name and vim.trim(name) ~= '' then
    state.current_session = vim.trim(name)
  end
  save_session()
  vim.notify('Copilot Chat: session saved as "' .. state.current_session .. '"')
  -- Update header
  if buf_ok(state.chat_buf) then
    local first = vim.api.nvim_buf_get_lines(state.chat_buf, 0, 1, false)[1] or ''
    if first:match('^# Copilot Chat') then
      vim.bo[state.chat_buf].modifiable = true
      vim.api.nvim_buf_set_lines(state.chat_buf, 0, 1, false,
        { header_line() })
    end
  end
end

--- Create a new session. Saves the current one first.
function M.new_session(name)
  save_session()
  if not name or vim.trim(name) == '' then
    name = os.date('%Y%m%d_%H%M%S')
  end
  state.messages = {}
  state.current_session = name
  if buf_ok(state.chat_buf) then
    chat_set({
      header_line(nil, name),
      '',
      '_New session. Type in the input buffer below._',
      '_`gm` model  `gr` reset  `gs` stop  `gn` new  `gl` sessions  `go` agent  `q` close_',
      '_`/file <path>` include file  `/dir <path>` list dir  `/agent <name>` switch agent_',
      '',
      '---',
      '',
    })
  end
  vim.notify('Copilot Chat: new session "' .. name .. '"')
end

--- Switch to a different session using vim.ui.select.
function M.switch_session()
  local sessions = list_sessions()
  if #sessions == 0 then
    vim.notify('Copilot Chat: no saved sessions', vim.log.levels.WARN)
    return
  end
  save_session()
  vim.ui.select(sessions, {
    prompt = 'Select session:',
    format_item = function(s)
      local time_str = os.date('%Y-%m-%d %H:%M', s.timestamp)
      local current = (s.name == state.current_session) and '  (current)' or ''
      return s.name .. '  [' .. s.model .. ', ' .. s.message_count .. ' msgs, ' .. time_str .. ']' .. current
    end,
  }, function(choice)
    if not choice then return end
    if load_session(choice.name) then
      render_messages()
      vim.notify('Copilot Chat: loaded session "' .. choice.name .. '"')
    else
      vim.notify('Copilot Chat: failed to load session', vim.log.levels.ERROR)
    end
  end)
end

--- Delete a session using vim.ui.select.
function M.delete_session()
  local sessions = list_sessions()
  if #sessions == 0 then
    vim.notify('Copilot Chat: no saved sessions', vim.log.levels.WARN)
    return
  end
  vim.ui.select(sessions, {
    prompt = 'Delete session:',
    format_item = function(s)
      local time_str = os.date('%Y-%m-%d %H:%M', s.timestamp)
      return s.name .. '  [' .. s.model .. ', ' .. s.message_count .. ' msgs, ' .. time_str .. ']'
    end,
  }, function(choice)
    if not choice then return end
    if delete_session_file(choice.name) then
      vim.notify('Copilot Chat: deleted session "' .. choice.name .. '"')
      if choice.name == state.current_session then
        state.messages = {}
        state.current_session = 'default'
        if buf_ok(state.chat_buf) then
          render_messages()
        end
      end
    end
  end)
end

--- Pick an agent via vim.ui.select, or deactivate.
function M.pick_agent()
  local agents = list_agents()
  if #agents == 0 then
    vim.notify('Copilot Chat: no agents found. Set agent_dirs in config or add .github/agents/ to your project.', vim.log.levels.WARN)
    return
  end
  -- Prepend a "None" option to deactivate
  local items = { { name = 'ask', path = nil, description = 'Default chat — no agent instructions' } }
  for _, a in ipairs(agents) do items[#items + 1] = a end

  vim.ui.select(items, {
    prompt = 'Select mode:',
    format_item = function(a)
      local current = (state.current_agent and state.current_agent.name == a.name) and '  (active)' or ''
      if a.description ~= '' then
        return a.name .. ' — ' .. a.description .. current
      end
      return a.name .. current
    end,
  }, function(choice)
    if not choice then return end
    if choice.path == nil then
      state.current_agent = nil
      state.messages = {}
      vim.notify('Copilot Chat: agent deactivated')
    else
      state.current_agent = choice
      state.messages = {}
      vim.notify('Copilot Chat: agent -> ' .. choice.name)
    end
    -- Update header to show agent
    if buf_ok(state.chat_buf) then
      render_messages()
    end
  end)
end

-- ═══════════════════════════════════════════════════════════════════════
-- Setup (called from the lazy.nvim spec)
-- ═══════════════════════════════════════════════════════════════════════

function M.setup(opts)
  M.config = vim.tbl_deep_extend('force', M.config, opts or {})

  -- Commands ------------------------------------------------------------------
  vim.api.nvim_create_user_command('CopilotChat', function()
    M.toggle()
  end, { desc = 'Toggle Copilot Chat' })

  vim.api.nvim_create_user_command('CopilotChatAsk', function(a)
    local ctx = ''
    if a.range > 0 then
      local lines = vim.api.nvim_buf_get_lines(0, a.line1 - 1, a.line2, false)
      ctx = table.concat(lines, '\n')
    end
    M.ask(a.args, ctx)
  end, { nargs = '*', range = true, desc = 'Ask Copilot Chat (supports visual selection)' })

  vim.api.nvim_create_user_command('CopilotChatModel', function()
    M.pick_model()
  end, { desc = 'Pick Copilot Chat model' })

  vim.api.nvim_create_user_command('CopilotChatReset', function()
    M.reset()
  end, { desc = 'Reset Copilot Chat conversation' })

  vim.api.nvim_create_user_command('CopilotChatStop', function()
    M.stop()
  end, { desc = 'Stop Copilot Chat response' })

  vim.api.nvim_create_user_command('CopilotChatClose', function()
    M.close()
  end, { desc = 'Close Copilot Chat window' })

  vim.api.nvim_create_user_command('CopilotChatSessions', function()
    M.switch_session()
  end, { desc = 'Switch Copilot Chat session' })

  vim.api.nvim_create_user_command('CopilotChatNewSession', function(a)
    M.new_session(a.args ~= '' and a.args or nil)
  end, { nargs = '?', desc = 'Create new Copilot Chat session' })

  vim.api.nvim_create_user_command('CopilotChatDeleteSession', function()
    M.delete_session()
  end, { desc = 'Delete a Copilot Chat session' })

  vim.api.nvim_create_user_command('CopilotChatSaveSession', function(a)
    M.save_session(a.args ~= '' and a.args or nil)
  end, { nargs = '?', desc = 'Save/rename current Copilot Chat session' })

  vim.api.nvim_create_user_command('CopilotChatAgent', function()
    M.pick_agent()
  end, { desc = 'Pick a custom agent for Copilot Chat' })
end

--- Returns true when Copilot Chat is actively streaming a response.
--- Useful for lualine or other statusline integrations.
function M.is_streaming()
  return state.streaming
end

--- Returns a status string suitable for statusline display.
function M.status()
  if not state.streaming then return '' end
  return spinner_frames[state.spinner_frame] .. ' Copilot'
end

return M
