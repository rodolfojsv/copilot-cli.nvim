# copilot-chat.nvim

A Neovim plugin that provides an AI chat interface powered by GitHub Copilot. Chat with premium LLMs like Claude Opus 4.6, Claude Sonnet 4, GPT-4o, and o3-mini using your existing Copilot subscription — no separate API keys required.

![Neovim](https://img.shields.io/badge/Neovim-0.10%2B-green?logo=neovim)
![License](https://img.shields.io/badge/license-MIT-blue)

## Features

- **Multiple LLMs** — Switch between Claude Opus 4.6, Claude Sonnet 4, GPT-4o, o3-mini, and more
- **Agentic mode with tool calling** — Agents can read files, search codebases, list directories, and write files
- **Custom agents** — Discover agents from `.github/agents/` directories with `.agent.md` files
- **Chat sessions** — Persistent multi-turn conversations with save, load, switch, and delete
- **Context injection** — Automatically include the current buffer, or manually include files/directories via slash commands
- **Streaming responses** — Real-time response display with a visual spinner
- **Code block application** — Extract and apply code blocks from chat directly to the source buffer
- **Prompt history** — Navigate previous prompts with Up/Down arrows
- **Statusline integration** — Expose streaming state for lualine or custom statuslines

## Requirements

- **Neovim** 0.10+
- **GitHub Copilot subscription** with OAuth token setup (via [copilot.lua](https://github.com/zbirenbaum/copilot.lua) or the GitHub Copilot CLI)
- **curl** (used for HTTP requests)
- **ripgrep** (`rg`) — optional, used by the `grep_search` agent tool (falls back to `grep`/`findstr`)

## Installation

### [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  'your-username/copilot-chat.nvim',
  dependencies = {
    'zbirenbaum/copilot.lua', -- or 'github/copilot.vim'
  },
  config = function()
    require('copilot_chat').setup({
      -- see Configuration below
    })
  end,
}
```

### First-time setup

Authenticate with GitHub Copilot, then open the chat:

```vim
:Copilot auth
:CopilotChat
```

## Configuration

All options and their defaults:

```lua
require('copilot_chat').setup({
  model = 'claude-opus-4.6',            -- Default model
  available_models = {                   -- Models shown in the picker
    'claude-opus-4.6',
    'claude-sonnet-4',
    'gpt-4o',
    'o3-mini',
  },
  system_prompt = '...',                 -- System prompt sent with every request
  chat_width = 80,                       -- Width of the chat window (columns)
  input_height = 5,                      -- Height of the input window (lines)
  auto_include_buffer = true,            -- Auto-include current buffer content as context
  agent_dirs = {},                       -- Extra directories to search for .github/agents/
  allowed_agents = nil,                  -- nil = all agents; or { 'agent1', 'agent2' }
  thoughts_dir = nil,                    -- Path for agent-generated markdown files
})
```

## Commands

| Command | Description |
|---|---|
| `:CopilotChat` | Toggle chat window |
| `:CopilotChatAsk <prompt>` | Send a prompt (optionally with visual selection as context) |
| `:CopilotChatModel` | Pick a model |
| `:CopilotChatReset` | Clear conversation history |
| `:CopilotChatStop` | Stop current streaming response |
| `:CopilotChatClose` | Close chat window |
| `:CopilotChatSessions` | Load a saved session |
| `:CopilotChatNewSession [name]` | Create a new session |
| `:CopilotChatSaveSession [name]` | Save or rename the current session |
| `:CopilotChatDeleteSession` | Delete a session |
| `:CopilotChatAgent` | Select or deactivate an agent |

## Key Bindings

These mappings are active in the chat and input buffers:

| Binding | Mode | Action |
|---|---|---|
| `<CR>` / `<C-s>` | Normal / Insert | Send message |
| `q` | Normal | Close chat |
| `gm` | Normal | Pick model |
| `gr` | Normal | Reset conversation |
| `gs` | Normal | Stop streaming |
| `gn` | Normal | New session |
| `gl` | Normal | Switch session |
| `go` | Normal | Pick agent |
| `ga` | Normal | Apply last code block to source buffer |
| `i` | Normal | Focus input window (from chat buffer) |
| `<Up>` / `<Down>` | Normal / Insert | Navigate prompt history |

## Slash Commands

Type these in the input buffer before sending:

| Command | Description |
|---|---|
| `/file <path>` | Include an entire file as context |
| `/dir <path>` | List a directory's contents as context |
| `/agent <name>` | Switch to a named agent |
| `/agent none` | Deactivate the current agent |

## Agents

The plugin discovers agents by scanning for `.agent.md` files inside `.github/agents/` directories. It searches upward from `vim.fn.getcwd()` and through any paths in `config.agent_dirs`.

### Agent file format

```markdown
---
description: "Describe this agent's purpose"
---

# Agent Name

System prompt and instructions for the agent...
```

When an agent is active, it can use built-in tools:

- **read_file** — Read file contents
- **list_directory** — List directory entries
- **find_files** — Find files by pattern
- **grep_search** — Search file contents (uses ripgrep if available)
- **write_file** — Write content to a file

Agents can perform up to 25 consecutive tool-calling rounds per request.

## Sessions

Chat sessions are persisted as JSON files in `vim.fn.stdpath('data')/copilot-chat/`. The `default` session is loaded automatically when the chat opens and saved automatically when it closes or resets. Use `:CopilotChatSessions` to browse and switch between sessions.

## Statusline

Integrate with [lualine.nvim](https://github.com/nvim-lualine/lualine.nvim) or any statusline:

```lua
local chat = require('copilot_chat')

-- Returns true while a response is streaming
chat.is_streaming()

-- Returns a status string (with spinner while streaming)
chat.status()
```

**lualine example:**

```lua
lualine_x = {
  { function() return require('copilot_chat').status() end },
}
```

## Lua API

```lua
local chat = require('copilot_chat')

chat.setup(opts)                -- Initialize with config
chat.open()                     -- Open chat window
chat.close()                    -- Close chat window
chat.toggle()                   -- Toggle chat window
chat.send(text)                 -- Send a message (reads input buffer if nil)
chat.ask(prompt, context)       -- Ask with optional context string
chat.reset()                    -- Clear conversation
chat.stop()                     -- Stop streaming
chat.pick_model()               -- Open model picker
chat.pick_agent()               -- Open agent picker
chat.apply_last_code_block()    -- Apply last code block to source buffer
chat.new_session(name)          -- Create a new session
chat.save_session(name)         -- Save current session
chat.switch_session()           -- Open session picker
chat.delete_session()           -- Delete a session
chat.prompt_history_prev()      -- Previous prompt
chat.prompt_history_next()      -- Next prompt
chat.is_streaming()             -- Boolean: currently streaming?
chat.status()                   -- Statusline string
```

## License

MIT
