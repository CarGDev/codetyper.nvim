--- Tool-less generation through the local Claude Code CLI and its own login.
local local_cli = require("codetyper.core.agent.tools.local_cli")
local extract_code = require("codetyper.core.llm.shared.extract_code")

local M = {}

M.SYSTEM_PROMPT = "You are a text-only code generation backend. "
  .. "Follow the text in <instructions> and answer the text in <request>."

local TIMEOUT_MS = local_cli.MAX_TIMEOUT_MS
local MAX_STDOUT_BYTES = 100000
local MAX_MODEL_LENGTH = 100
local MODEL_PATTERN = "^%w[%w%._%-%[%]]*$"
local PRIVATE_DIR_MODE = 448 -- 0700
local LOGIN_HINT = " (run `claude auth login`)"

--- In print mode these override the subscription login or reroute billing.
local STRIPPED_ENV = {
  ANTHROPIC_API_KEY = true,
  ANTHROPIC_AUTH_TOKEN = true,
  ANTHROPIC_BASE_URL = true,
  CLAUDE_CODE_USE_BEDROCK = true,
  CLAUDE_CODE_USE_VERTEX = true,
  CLAUDE_CODE_USE_FOUNDRY = true,
  CLAUDE_CODE_USE_ANTHROPIC_AWS = true,
  CLAUDE_CODE_USE_MANTLE = true,
}

--- The flags keep the call free of tools, MCP servers, settings and side
--- effects. Never retry with fewer of them.
local function build_argv(model)
  return {
    "claude",
    "--print",
    "--output-format=json",
    "--model=" .. model,
    "--system-prompt=" .. M.SYSTEM_PROMPT,
    "--tools=",
    "--disallowedTools=mcp__*",
    "--strict-mcp-config",
    "--setting-sources=",
    "--safe-mode",
    "--disable-slash-commands",
    "--no-session-persistence",
    "--permission-mode=dontAsk",
    "--permission-prompts=none",
  }
end

--- Prompts travel on stdin so file content never shows up in the process list.
local function build_stdin(request)
  return string.format(
    "<instructions>\n%s\n</instructions>\n\n<request>\n%s\n</request>\n",
    request.system_prompt or "",
    request.prompt
  )
end

local function child_env()
  local env = {}
  for name, value in pairs(vim.fn.environ()) do
    if not STRIPPED_ENV[name:upper()] and name ~= "" and not name:find("=", 1, true) then
      env[name] = value
    end
  end
  return env
end

local function is_valid_request(request)
  if type(request) ~= "table" or type(request.prompt) ~= "string" then
    return false
  end
  if request.system_prompt ~= nil and type(request.system_prompt) ~= "string" then
    return false
  end
  local model = request.model
  return type(model) == "string" and #model <= MAX_MODEL_LENGTH and model:match(MODEL_PATTERN) ~= nil
end

local function with_login_hint(message, envelope)
  local lower = message:lower()
  local status = envelope and envelope.api_error_status
  local is_auth_failure = status == 401
    or status == 403
    or lower:find("logged in", 1, true)
    or lower:find("log in", 1, true)
    or lower:find("/login", 1, true)
    or lower:find("authenticat", 1, true)
  return is_auth_failure and (message .. LOGIN_HINT) or message
end

local function failure_message(result, envelope)
  -- Unless flagged as an error, the result is generated text that must not reach logs.
  local detail = envelope and envelope.is_error == true and envelope.result or nil
  if type(detail) ~= "string" or detail == "" then
    detail = result.stderr
  end
  local fallback = string.format("exit code %d", result.exit_code)
  if envelope and type(envelope.subtype) == "string" and envelope.subtype ~= "success" then
    fallback = envelope.subtype
  end
  local message = local_cli.safe_error(detail, fallback)
  return "claude CLI failed: " .. with_login_hint(message, envelope)
end

local function to_usage(raw)
  raw = type(raw) == "table" and raw or {}
  local prompt_tokens = 0
  for _, key in ipairs({ "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens" }) do
    prompt_tokens = prompt_tokens + (tonumber(raw[key]) or 0)
  end
  return { prompt_tokens = prompt_tokens, completion_tokens = tonumber(raw.output_tokens) or 0 }
end

--- Turn a process result into code or an error. Partial output is never code.
---@param result table
---@return string|nil code, string|nil error, table|nil usage
local function interpret(result, prompt_type)
  if result.cancelled then
    return nil, "claude CLI request cancelled"
  end
  if result.timed_out then
    return nil, "claude CLI request timed out"
  end
  if result.stdout_truncated then
    return nil, "claude CLI output is too large"
  end

  local decoded, decode_error = local_cli.decode_json(result.stdout)
  local envelope = type(decoded) == "table" and decoded or nil
  if result.exit_code ~= 0 then
    return nil, failure_message(result, envelope)
  end
  if decode_error then
    return nil, "claude CLI returned " .. decode_error
  end
  if not envelope or envelope.type ~= "result" then
    return nil, "claude CLI returned an unexpected response"
  end
  -- is_error can accompany subtype "success", so both are checked.
  if envelope.is_error ~= false or envelope.subtype ~= "success" then
    return nil, failure_message(result, envelope)
  end
  if type(envelope.result) ~= "string" or envelope.result == "" then
    return nil, "claude CLI returned an unexpected response"
  end
  return extract_code(envelope.result, prompt_type), nil, to_usage(envelope.usage)
end

--- Generate through `claude --print` in a throwaway empty directory.
---@param request { model: string, system_prompt: string|nil, prompt: string, prompt_type: string|nil }
---@param callback fun(code: string|nil, error: string|nil, usage: table|nil)
---@param options table|nil { runner: function } forwarded to local_cli.run
---@return table|nil handle with cancel()
function M.generate(request, callback, options)
  if not is_valid_request(request) then
    callback(nil, "claude CLI request is invalid")
    return nil
  end

  local cwd = vim.fn.tempname()
  if not pcall(vim.fn.mkdir, cwd, "p", PRIVATE_DIR_MODE) then
    callback(nil, "claude CLI could not create a temporary directory")
    return nil
  end

  return local_cli.run(build_argv(request.model), {
    cwd = cwd,
    stdin = build_stdin(request),
    env = child_env(),
    clear_env = true,
    timeout_ms = TIMEOUT_MS,
    max_stdout = MAX_STDOUT_BYTES,
    runner = options and options.runner,
  }, function(result)
    vim.fn.delete(cwd, "rf")
    callback(interpret(result, request.prompt_type))
  end)
end

return M
