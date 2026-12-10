local catalog_module = require("codetyper.core.llm.model_catalog")

local function descriptor(id, provider)
  return { id = id, name = id, provider = provider, capabilities = { streaming = false }, secret = "do-not-cache" }
end

local function final(catalog)
  catalog.refresh()
  return catalog.snapshot()
end

local function status(payload, err, metadata)
  local source = function(done)
    done(payload, err, metadata)
  end
  return final(catalog_module.new({ providers = { ollama = source } })).status
end

describe("async model catalog", function()
  it("normalizes Ollama, strips secrets, and honors metadata TTL cache", function()
    local now, calls = 100, 0
    local source = function(done)
      calls = calls + 1
      done({ models = { { name = "llama3:8b", details = { family = "llama" } }, { name = "" } } })
    end
    local catalog = catalog_module.new({
      providers = { ollama = source },
      ttl = 10,
      now = function()
        return now
      end,
    })
    local first = final(catalog)
    assert.are.equal("ready", first.status)
    assert.are.equal("llama3:8b", first.models[1].id)
    assert.are.equal("ollama", first.models[1].provider)
    assert.same({ family = "llama" }, first.models[1].capabilities)
    assert.is_nil(first.models[1].secret)
    final(catalog)
    assert.are.equal(1, calls)
    now = 111
    final(catalog)
    assert.are.equal(2, calls)
  end)

  it("emits loading, partial, empty, fallback, error, and cancelled states", function()
    local pending_done, last = nil, nil
    local catalog = catalog_module.new({
      providers = {
        ollama = function(done)
          pending_done = done
        end,
        copilot = function(done)
          done({ descriptor("gpt-4o", "copilot") }, "unavailable")
        end,
      },
    })
    catalog.refresh(function(state)
      last = state
    end)
    assert.are.equal("loading", last.status)
    pending_done({ descriptor("llama3", "ollama") })
    assert.are.equal("partial", last.status)

    assert.are.equal("empty", status({}))
    assert.are.equal("fallback", status({ descriptor("llama3", "ollama") }, nil, { fallback = true }))
    assert.are.equal("error", status(nil, "offline"))

    local late
    local cancellable = catalog_module.new({
      providers = {
        ollama = function(done)
          late = done
        end,
      },
    })
    local handle = cancellable.refresh(function(state)
      last = state
    end)
    handle.cancel()
    late({ descriptor("late", "ollama") })
    assert.are.equal("cancelled", last.status)
  end)

  it("preserves revision order and stale fallback metadata", function()
    local completions = {}
    local catalog = catalog_module.new({
      providers = {
        ollama = function(done)
          completions[#completions + 1] = done
        end,
      },
    })
    catalog.refresh(function() end)
    catalog.refresh(function() end)
    completions[2]({ descriptor("new", "ollama") })
    completions[1]({ descriptor("old", "ollama") })
    local snapshot = catalog.snapshot()
    assert.are.equal(2, snapshot.revision)
    assert.are.equal("new", snapshot.models[1].id)

    local now = 1
    local stale = catalog_module.new({
      ttl = 1,
      now = function()
        return now
      end,
      providers = {
        ollama = function(done)
          if now == 1 then
            done({ descriptor("cached", "ollama") })
          else
            done(nil, "offline")
          end
        end,
      },
    })
    final(stale)
    now = 3
    assert.are.equal("stale", final(stale).status)
    assert.is_true(stale.snapshot().fallback)
  end)

  it("keeps verified OpenAI subscription metadata distinct from ordinary models", function()
    local openai = require("codetyper.core.llm.providers.openai.models")
    local catalog = catalog_module.new({
      providers = {
        openai = function(done)
          return openai.fetch(done, {
            records = {
              { id = "gpt-5.5", name = "GPT-5.5" },
              { id = "gpt-4o", name = "GPT-4o", subscription = false },
            },
          })
        end,
      },
    })

    catalog.refresh()
    local snapshot = catalog.snapshot()
    assert.are.equal("ready", snapshot.status)
    assert.are.equal(1, #snapshot.models)
    assert.are.equal("openai", snapshot.models[1].provider)
    assert.is_true(snapshot.models[1].subscription)
    assert.are.equal(0, snapshot.models[1].cost)
    assert.are.equal(openai.ALLOWLIST_VERSION, snapshot.models[1].catalog_version)
    assert.are.equal("ready", snapshot.providers.openai.status)
  end)

  it("surfaces an unstable OpenAI catalog without replacing it with fallback data", function()
    local catalog = catalog_module.new({
      providers = {
        openai = function(done)
          done(nil, "OpenAI subscription catalog is unstable", { state = "unstable" })
        end,
      },
    })

    catalog.refresh()
    local snapshot = catalog.snapshot()
    assert.are.equal("unstable", snapshot.status)
    assert.are.equal("unstable", snapshot.providers.openai.status)
    assert.are.equal(0, #snapshot.models)
    assert.is_false(snapshot.fallback)
  end)
end)

describe("claude availability by auth mode", function()
  local RELOADED = {
    "codetyper",
    "codetyper.core.llm.shared.http",
    "codetyper.core.llm.providers.claude.models",
    "codetyper.config.credentials",
  }
  local saved_modules, original_executable, original_select, original_key
  local claude_config, has_binary, http_calls

  before_each(function()
    saved_modules = {}
    for _, name in ipairs(RELOADED) do
      saved_modules[name] = { value = package.loaded[name] }
      package.loaded[name] = nil
    end
    original_executable, original_select = vim.fn.executable, vim.ui.select
    original_key = vim.env.ANTHROPIC_API_KEY
    vim.env.ANTHROPIC_API_KEY = nil
    claude_config, has_binary, http_calls = { auth_mode = "cli" }, true, 0

    package.loaded["codetyper"] = {
      get_config = function()
        return { llm = { provider = "claude", claude = claude_config } }
      end,
    }
    package.loaded["codetyper.core.llm.shared.http"] = {
      get = function()
        http_calls = http_calls + 1
      end,
    }
    vim.fn.executable = function(name)
      return (name == "claude" and has_binary) and 1 or 0
    end
  end)

  after_each(function()
    vim.fn.executable, vim.ui.select = original_executable, original_select
    vim.env.ANTHROPIC_API_KEY = original_key
    for _, name in ipairs(RELOADED) do
      package.loaded[name] = saved_modules[name].value
    end
  end)

  local function claude_models()
    return require("codetyper.core.llm.providers.claude.models")
  end

  local function fetch()
    local result, failure
    claude_models().fetch(function(models, err)
      result, failure = models, err
    end)
    return result, failure
  end

  local function ids(models)
    return vim.tbl_map(function(item)
      return item.id
    end, models)
  end

  local function credentials_without_storage()
    local credentials = require("codetyper.config.credentials")
    credentials.load = function()
      return { version = 1, providers = {} }
    end
    return credentials
  end

  local function claude_status()
    for _, provider in ipairs(credentials_without_storage().list_providers()) do
      if provider.name == "claude" then
        return provider
      end
    end
  end

  local function switchable_providers()
    local offered
    vim.ui.select = function(items)
      offered = items
    end
    credentials_without_storage().interactive_switch_provider()
    return offered or {}
  end

  it("lists aliases and the configured model in cli mode without a key or HTTP", function()
    claude_config.model = "claude-opus-4-5"
    local models, err = fetch()

    assert.is_nil(err)
    assert.is_true(claude_models().is_available())
    assert.same({ "opus", "sonnet", "claude-opus-4-5" }, ids(models))
    assert.are.equal("claude", models[1].provider)
    assert.is_false(models[1].capabilities.tools)
    assert.are.equal(0, http_calls)
  end)

  it("does not repeat an alias or list an unusable configured model", function()
    claude_config.model = "sonnet"
    assert.same({ "opus", "sonnet" }, ids(fetch()))
    claude_config.model = 42
    assert.same({ "opus", "sonnet" }, ids(fetch()))
  end)

  it("never calls the API in cli mode even when a key is set", function()
    vim.env.ANTHROPIC_API_KEY = "environment-anthropic-secret"
    assert.is_not_nil(fetch())
    assert.are.equal(0, http_calls)
  end)

  it("is unavailable in cli mode without the claude binary", function()
    has_binary = false
    vim.env.ANTHROPIC_API_KEY = "environment-anthropic-secret"
    local models, err = fetch()

    assert.is_nil(models)
    assert.matches("claude CLI", err)
    assert.is_false(claude_models().is_available())
    assert.is_false(claude_status().configured)
    assert.is_false(vim.tbl_contains(switchable_providers(), "claude"))
    assert.are.equal(0, http_calls)
  end)

  it("fails closed on an unknown auth mode", function()
    claude_config.auth_mode = "__proto__"
    vim.env.ANTHROPIC_API_KEY = "environment-anthropic-secret"
    local models, err = fetch()

    assert.is_nil(models)
    assert.matches("auth_mode", err)
    assert.is_false(claude_models().is_available())
    assert.is_false(claude_status().configured)
    assert.are.equal(0, http_calls)
  end)

  it("still requires the environment key in api_key mode", function()
    claude_config.auth_mode = nil
    local models, err = fetch()

    assert.is_nil(models)
    assert.matches("ANTHROPIC_API_KEY", err)
    assert.is_false(claude_models().is_available())
    assert.is_false(claude_status().configured)
  end)

  it("reports claude as configured and switchable in cli mode without a key", function()
    local status = claude_status()

    assert.is_true(status.configured)
    assert.is_false(status.has_api_key)
    assert.are.equal("config", status.source)
    assert.is_true(vim.tbl_contains(switchable_providers(), "claude"))
  end)
end)
