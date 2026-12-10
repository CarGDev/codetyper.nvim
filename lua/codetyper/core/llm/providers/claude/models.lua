--- Anthropic model discovery adapter.
local http = require("codetyper.core.llm.shared.http")

local M = {}

local API_BASE = "https://api.anthropic.com"
local API_VERSION = "2023-06-01"
local AUTH_MODE_API_KEY = "api_key"
local AUTH_MODE_CLI = "cli"
local CLI_MODEL_ALIASES = { "opus", "sonnet" }
local INVALID_MODE_ERROR = 'Invalid llm.claude.auth_mode: expected "api_key" or "cli"'

local function api_key()
  local value = vim.env.ANTHROPIC_API_KEY
  if type(value) ~= "string" or not value:match("%S") then
    return nil
  end
  return value
end

local function claude_config()
  local ok, codetyper = pcall(require, "codetyper")
  local config = ok and codetyper.get_config and codetyper.get_config()
  return config and config.llm and config.llm.claude or {}
end

local function auth_mode()
  local mode = claude_config().auth_mode
  if mode == nil then
    return AUTH_MODE_API_KEY
  end
  return mode
end

local function copy_capabilities(value)
  local capabilities = type(value) == "table" and vim.deepcopy(value) or {}
  -- This adapter intentionally exposes only the non-streaming, no-tools slice.
  capabilities.streaming = false
  capabilities.tools = false
  return capabilities
end

local function normalize_item(item)
  if type(item) ~= "table" or type(item.id) ~= "string" or item.id == "" then
    return nil
  end

  return {
    id = item.id,
    name = item.display_name or item.name or item.id,
    provider = "claude",
    capabilities = copy_capabilities(item.capabilities),
  }
end

--- The CLI has no model discovery, so offer its aliases and the configured model.
local function cli_models()
  local ids = vim.deepcopy(CLI_MODEL_ALIASES)
  local configured = claude_config().model
  if type(configured) == "string" and configured ~= "" and not vim.tbl_contains(ids, configured) then
    ids[#ids + 1] = configured
  end

  local result = {}
  for _, id in ipairs(ids) do
    result[#result + 1] = normalize_item({ id = id })
  end
  return result
end

--- Whether the API key is the active credential. Unknown modes use neither
--- credential.
---@return boolean
function M.uses_api_key()
  return auth_mode() == AUTH_MODE_API_KEY
end

--- Return the environment-only Anthropic key.
---@return string|nil
function M.get_api_key()
  return api_key()
end

--- Return the exact headers required by the Anthropic models endpoint.
---@param key string
---@return string[]
function M.discovery_headers(key)
  return {
    "x-api-key: " .. key,
    "anthropic-version: " .. API_VERSION,
  }
end

--- Normalize Anthropic's /v1/models payload to catalog descriptors.
---@param payload table|nil
---@return table[]|nil models, string|nil error
function M.normalize(payload)
  if type(payload) ~= "table" or type(payload.data) ~= "table" then
    return nil, "Anthropic models response is malformed"
  end

  local result = {}
  for _, item in ipairs(payload.data) do
    local descriptor = normalize_item(item)
    if descriptor then
      result[#result + 1] = descriptor
    end
  end
  table.sort(result, function(left, right)
    return left.id < right.id
  end)
  return result
end

--- List Anthropic models. cli mode answers locally; api_key mode queries the API
--- with ANTHROPIC_API_KEY from the environment.
---@param callback fun(models: table[]|nil, error: string|nil, metadata: table|nil)
---@param options table|nil { base_url: string }
---@return table|nil handle
function M.fetch(callback, options)
  if type(callback) ~= "function" then
    options, callback = callback or {}, function() end
  end
  options = options or {}
  local mode = auth_mode()
  if mode == AUTH_MODE_CLI then
    if M.is_available() then
      callback(cli_models())
    else
      callback(nil, "Anthropic unavailable: the claude CLI was not found on PATH")
    end
    return nil
  end
  if mode ~= AUTH_MODE_API_KEY then
    callback(nil, INVALID_MODE_ERROR)
    return nil
  end

  local key = api_key()
  if not key then
    callback(nil, "Anthropic unavailable: ANTHROPIC_API_KEY is not set")
    return nil
  end

  local base_url = options.base_url or API_BASE
  base_url = base_url:gsub("/+$", "")
  return http.get(base_url .. "/v1/models", M.discovery_headers(key), function(payload, err, metadata)
    if err then
      callback(nil, err, metadata)
      return
    end
    local models, normalize_error = M.normalize(payload)
    if normalize_error then
      callback(nil, normalize_error, metadata)
      return
    end
    callback(models, nil, metadata)
  end)
end

--- Create a catalog-compatible source function.
---@param options table|nil
---@return fun(callback: function): table|nil
function M.source(options)
  return function(callback)
    return M.fetch(callback, options)
  end
end

--- Login state is not probed: an unauthenticated CLI fails at request time.
---@return boolean
function M.is_available()
  local mode = auth_mode()
  if mode == AUTH_MODE_CLI then
    return vim.fn.executable("claude") == 1
  end
  return mode == AUTH_MODE_API_KEY and api_key() ~= nil
end

M.api_version = API_VERSION
M.base_url = API_BASE

return M
