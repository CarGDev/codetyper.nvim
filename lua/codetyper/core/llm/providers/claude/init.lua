--- Anthropic provider — discovery and non-streaming generation, through the
--- API key or, when opted in, the local Claude Code CLI login.
local cli = require("codetyper.core.llm.providers.claude.cli")
local models = require("codetyper.core.llm.providers.claude.models")
local request = require("codetyper.core.llm.providers.claude.request")
local parse_response = require("codetyper.core.llm.providers.claude.response")
local flog = require("codetyper.support.flog")
local utils = require("codetyper.support.utils")

local M = {}

local AUTH_MODE_API_KEY = "api_key"
local AUTH_MODE_CLI = "cli"
local AUTH_MODES = { [AUTH_MODE_API_KEY] = true, [AUTH_MODE_CLI] = true }
local DEFAULT_CLI_MODEL = "sonnet"

local function get_claude_config()
  local ok, codetyper = pcall(require, "codetyper")
  local config = ok and codetyper.get_config and codetyper.get_config()
  return config and config.llm and config.llm.claude or {}
end

--- An unknown mode is an error: guessing one could bill the wrong account.
---@return "api_key"|"cli"|nil mode, string|nil error
local function get_auth_mode()
  local mode = get_claude_config().auth_mode
  if mode == nil then
    return AUTH_MODE_API_KEY
  end
  if not AUTH_MODES[mode] then
    return nil, 'Invalid llm.claude.auth_mode: expected "api_key" or "cli"'
  end
  return mode
end

local function get_model(context)
  context = context or {}
  return context.model or context.model_id or "claude-sonnet-4-5"
end

local function get_system_prompt(context)
  if context and context.system_prompt then
    return context.system_prompt
  end
  local build_system_prompt = require("codetyper.core.llm.shared.build_system_prompt")
  return build_system_prompt(context or {})
end

local function redact_diagnostic(value)
  local message = tostring(value or "")
  local key = models.get_api_key()
  if type(key) == "string" and key ~= "" then
    local escaped_key = key:gsub("([^%w])", "%%%1")
    message = message:gsub(escaped_key, "[REDACTED]")
  end
  return message
end

local function report_error(message)
  local safe_message = redact_diagnostic(message)
  flog.error("claude", safe_message)
  utils.notify(safe_message, vim.log.levels.ERROR)
  return safe_message
end

local function unsupported_cli_option(context)
  if context.stream == true then
    return "Claude streaming is not supported"
  end
  if context.tools ~= nil then
    return "Claude tools are not supported"
  end
  -- The CLI takes a single prompt; dropping history would change the answer.
  if type(context.messages) == "table" and #context.messages > 0 then
    return "Claude message history is not supported in cli mode"
  end
  return nil
end

local function generate_with_cli(prompt, context, callback)
  context = context or {}
  local option_error = unsupported_cli_option(context)
  if option_error then
    callback(nil, report_error(option_error))
    return nil
  end

  local request_data = {
    model = context.model or context.model_id or get_claude_config().model or DEFAULT_CLI_MODEL,
    system_prompt = get_system_prompt(context),
    prompt = prompt,
    prompt_type = context.prompt_type,
  }
  utils.notify("Sending request to Claude CLI...", vim.log.levels.INFO)
  return cli.generate(request_data, function(code, err, usage)
    if err then
      callback(nil, report_error(err))
      return
    end

    utils.notify("Code generated successfully", vim.log.levels.INFO)
    callback(code, nil, usage)
  end)
end

--- Generate content with the configured auth mode. The modes never fall back
--- to each other.
---@param prompt string
---@param context table|nil
---@param callback fun(response: string|nil, error: string|nil, usage: table|nil)
---@return table|nil handle with cancel(), in cli mode only
function M.generate(prompt, context, callback)
  callback = callback or function() end
  local mode, mode_error = get_auth_mode()
  if mode_error then
    callback(nil, report_error(mode_error))
    return
  end
  if mode == AUTH_MODE_CLI then
    return generate_with_cli(prompt, context, callback)
  end
  if not models.is_available() then
    local err = "Anthropic unavailable: ANTHROPIC_API_KEY is not set"
    local safe_err = report_error(err)
    callback(nil, safe_err)
    return
  end

  local body, body_error = request.build_body(get_model(context), get_system_prompt(context), prompt, context)
  if body_error then
    local safe_err = report_error(body_error)
    callback(nil, safe_err)
    return
  end

  utils.notify("Sending request to Anthropic...", vim.log.levels.INFO)
  request.send(body, function(parsed, err)
    if err then
      local safe_err = report_error(err)
      callback(nil, safe_err)
      return
    end

    local result = parse_response.parse(parsed, context and context.prompt_type)
    if result.error then
      local safe_err = report_error(result.error)
      callback(nil, safe_err)
      return
    end

    utils.notify("Code generated successfully", vim.log.levels.INFO)
    callback(result.code, nil, result.usage)
  end)
end

--- In cli mode only the binary is checked; login state surfaces at request time.
---@return boolean valid, string|nil error
function M.validate()
  local mode, mode_error = get_auth_mode()
  if mode_error then
    return false, mode_error
  end
  if mode == AUTH_MODE_CLI then
    if vim.fn.executable("claude") == 1 then
      return true
    end
    return false, "The claude CLI was not found on PATH"
  end
  return models.is_available(), models.is_available() and nil or "Anthropic not configured"
end

M.models = models
M.request = request
M.response = parse_response
M.get_model = get_model

return M
