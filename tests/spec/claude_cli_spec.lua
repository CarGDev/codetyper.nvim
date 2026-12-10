-- Tests for the Claude Code CLI transport. The real `claude` binary is never started.

local cli = require("codetyper.core.llm.providers.claude.cli")

local REQUEST = { model = "sonnet", system_prompt = "SYSTEM-RULES", prompt = "USER-PROMPT" }

local function envelope(overrides)
  return vim.json.encode(vim.tbl_extend("force", {
    type = "result",
    subtype = "success",
    is_error = false,
    result = "```lua\nreturn 1\n```",
    usage = { input_tokens = 2, cache_creation_input_tokens = 600, cache_read_input_tokens = 80, output_tokens = 12 },
  }, overrides or {}))
end

local function generate(response, request)
  local seen = { calls = 0, callbacks = 0 }
  cli.generate(request or REQUEST, function(code, err, usage)
    seen.callbacks = seen.callbacks + 1
    seen.code, seen.err, seen.usage = code, err, usage
  end, {
    runner = function(argv, opts, done)
      seen.calls = seen.calls + 1
      seen.argv, seen.opts = argv, opts
      seen.cwd_entries = vim.fn.isdirectory(opts.cwd) == 1 and vim.fn.readdir(opts.cwd) or nil
      done(response or { exit_code = 0, stdout = envelope() })
    end,
  })
  return seen
end

describe("claude CLI transport invocation", function()
  it("uses the exact tool-less argv and keeps both prompts off it", function()
    local seen = generate()

    assert.are.same({
      "claude",
      "--print",
      "--output-format=json",
      "--model=sonnet",
      "--system-prompt=" .. cli.SYSTEM_PROMPT,
      "--tools=",
      "--disallowedTools=mcp__*",
      "--strict-mcp-config",
      "--setting-sources=",
      "--safe-mode",
      "--disable-slash-commands",
      "--no-session-persistence",
      "--permission-mode=dontAsk",
      "--permission-prompts=none",
    }, seen.argv)
    local expected = "<instructions>\nSYSTEM-RULES\n</instructions>\n\n<request>\nUSER-PROMPT\n</request>\n"
    assert.are.equal(expected, seen.opts.stdin)
    assert.are.equal(120000, seen.opts.timeout_ms)
    assert.are.equal(100000, seen.opts.max_stdout)
  end)

  it("runs in a fresh empty directory that is removed afterwards", function()
    local seen = generate()

    assert.are.same({}, seen.cwd_entries)
    assert.are.equal(0, vim.fn.isdirectory(seen.opts.cwd))
    assert.are_not.equal(seen.opts.cwd, generate().opts.cwd)
  end)

  it("removes API and cloud routing variables from the child environment", function()
    local stripped = {
      "ANTHROPIC_API_KEY",
      "ANTHROPIC_AUTH_TOKEN",
      "ANTHROPIC_BASE_URL",
      "CLAUDE_CODE_USE_BEDROCK",
      "CLAUDE_CODE_USE_VERTEX",
      "CLAUDE_CODE_USE_FOUNDRY",
      "CLAUDE_CODE_USE_ANTHROPIC_AWS",
      "CLAUDE_CODE_USE_MANTLE",
    }
    local previous = {}
    for _, name in ipairs(stripped) do
      previous[name] = vim.env[name]
      vim.env[name] = "dummy"
    end
    local previous_oauth = vim.env.CLAUDE_CODE_OAUTH_TOKEN
    vim.env.CLAUDE_CODE_OAUTH_TOKEN = "dummy-oauth"

    local seen = generate()

    for _, name in ipairs(stripped) do
      vim.env[name] = previous[name]
      assert.is_nil(seen.opts.env[name], name)
    end
    vim.env.CLAUDE_CODE_OAUTH_TOKEN = previous_oauth
    assert.is_true(seen.opts.clear_env)
    assert.are.equal("dummy-oauth", seen.opts.env.CLAUDE_CODE_OAUTH_TOKEN)
    assert.are.equal(vim.env.HOME, seen.opts.env.HOME)
    assert.are.equal(vim.env.PATH, seen.opts.env.PATH)
  end)

  local invalid_requests = {
    ["non-table request"] = "prompt",
    ["missing model"] = { prompt = "p" },
    ["flag-like model"] = { model = "--tools=default", prompt = "p" },
    ["model with spaces"] = { model = "sonnet --bare", prompt = "p" },
    ["oversized model"] = { model = string.rep("a", 101), prompt = "p" },
    ["non-string prompt"] = { model = "sonnet", prompt = 1 },
    ["non-string system prompt"] = { model = "sonnet", prompt = "p", system_prompt = {} },
  }

  for name, request in pairs(invalid_requests) do
    it("rejects " .. name .. " without running anything", function()
      local seen = generate(nil, request)

      assert.are.equal(0, seen.calls)
      assert.are.equal(1, seen.callbacks)
      assert.is_nil(seen.code)
      assert.are.equal("claude CLI request is invalid", seen.err)
    end)
  end
end)

describe("claude CLI transport results", function()
  it("returns extracted code and counts cached input tokens", function()
    local seen = generate()

    assert.is_nil(seen.err)
    assert.are.equal("return 1", seen.code)
    assert.are.same({ prompt_tokens = 682, completion_tokens = 12 }, seen.usage)
  end)

  local failures = {
    ["unknown flag"] = { { exit_code = 1, stderr = "error: unknown option '--safe-mode'" }, "unknown option" },
    ["non-zero exit with a result"] = { { exit_code = 1, stdout = envelope() }, "exit code 1" },
    ["is_error with success subtype"] = {
      { exit_code = 0, stdout = envelope({ is_error = true, result = "Overloaded" }) },
      "Overloaded",
    },
    ["error subtype"] = {
      { exit_code = 0, stdout = envelope({ subtype = "error_max_turns" }) },
      "error_max_turns",
    },
    ["missing login"] = {
      { exit_code = 1, stdout = envelope({ is_error = true, result = "Not logged in" }) },
      "claude auth login",
    },
    ["sensitive diagnostic"] = { { exit_code = 1, stderr = "Bearer abc123" }, "sensitive diagnostic" },
    ["malformed JSON"] = { { exit_code = 0, stdout = "not json" }, "malformed JSON" },
    ["non-object JSON"] = { { exit_code = 0, stdout = "42" }, "unexpected" },
    ["empty result"] = { { exit_code = 0, stdout = envelope({ result = "" }) }, "unexpected" },
    ["truncated output"] = { { exit_code = 0, stdout = envelope(), stdout_truncated = true }, "too large" },
    ["timeout"] = { { exit_code = -1, timed_out = true }, "timed out" },
  }

  for name, case in pairs(failures) do
    it("reports " .. name .. " as an error without code", function()
      local seen = generate(case[1])

      assert.are.equal(1, seen.callbacks)
      assert.is_nil(seen.code)
      assert.is_nil(seen.usage)
      assert.is_truthy(seen.err:find(case[2], 1, true), seen.err)
      assert.is_falsy(seen.err:find("abc123", 1, true))
      assert.are.equal(0, vim.fn.isdirectory(seen.opts.cwd))
    end)
  end

  it("cancels the process once and cleans up", function()
    local cancelled, errors, cwd = 0, {}, nil
    local handle = cli.generate(REQUEST, function(_, err)
      errors[#errors + 1] = err
    end, {
      runner = function(_, opts)
        cwd = opts.cwd
        return {
          cancel = function()
            cancelled = cancelled + 1
          end,
        }
      end,
    })

    handle.cancel()
    handle.cancel()

    assert.are.equal(1, cancelled)
    assert.are.same({ "claude CLI request cancelled" }, errors)
    assert.are.equal(0, vim.fn.isdirectory(cwd))
  end)

  it("reports a missing binary", function()
    local previous_path = vim.env.PATH
    local empty_dir = vim.fn.tempname()
    vim.fn.mkdir(empty_dir, "p")
    vim.env.PATH = empty_dir

    local message
    cli.generate(REQUEST, function(_, err)
      message = err
    end)

    vim.env.PATH = previous_path
    vim.fn.delete(empty_dir, "d")
    assert.is_truthy(message:find("unable to start", 1, true))
  end)
end)
