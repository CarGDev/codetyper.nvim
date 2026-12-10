--- Tests for the stdin and environment options of the local argv runner.

local local_cli = require("codetyper.core.agent.tools.local_cli")

local WAIT_MS = 3000
local INHERITED_NAME = "CODETYPER_TEST_INHERITED"

local function run_to_completion(argv, opts)
  local result
  local_cli.run(argv, opts, function(value)
    result = value
  end)
  local finished = vim.wait(WAIT_MS, function()
    return result ~= nil
  end)
  assert.is_true(finished)
  return result
end

local function env_lines(result)
  local lines = {}
  for line in result.stdout:gmatch("[^\n]+") do
    lines[line] = true
  end
  return lines
end

describe("local CLI runner stdin", function()
  it("writes stdin to the process and closes the pipe", function()
    local result = run_to_completion({ "/bin/cat" }, { stdin = "first line\nsecond line", timeout_ms = WAIT_MS })

    assert.are.equal(0, result.exit_code)
    assert.is_false(result.timed_out)
    assert.are.equal("first line\nsecond line", result.stdout)
  end)

  it("closes the pipe for an empty stdin", function()
    local result = run_to_completion({ "/bin/cat" }, { stdin = "", timeout_ms = WAIT_MS })

    assert.are.equal(0, result.exit_code)
    assert.is_false(result.timed_out)
    assert.are.equal("", result.stdout)
  end)
end)

describe("local CLI runner environment", function()
  before_each(function()
    vim.env[INHERITED_NAME] = "parent"
  end)

  after_each(function()
    vim.env[INHERITED_NAME] = nil
  end)

  it("inherits the environment when no option is given", function()
    local result = run_to_completion({ "/usr/bin/env" }, { max_stdout = 100000 })

    assert.is_true(env_lines(result)[INHERITED_NAME .. "=parent"])
  end)

  it("merges env into the inherited environment", function()
    local result = run_to_completion({ "/usr/bin/env" }, {
      env = { CODETYPER_TEST_ADDED = "child" },
      max_stdout = 100000,
    })
    local lines = env_lines(result)

    assert.is_true(lines[INHERITED_NAME .. "=parent"])
    assert.is_true(lines["CODETYPER_TEST_ADDED=child"])
  end)

  it("replaces the environment when clear_env is set", function()
    local result = run_to_completion({ "/usr/bin/env" }, {
      env = { CODETYPER_TEST_ADDED = "child" },
      clear_env = true,
      max_stdout = 100000,
    })
    local lines = env_lines(result)

    assert.is_nil(lines[INHERITED_NAME .. "=parent"])
    assert.is_true(lines["CODETYPER_TEST_ADDED=child"])
  end)

  it("accepts clear_env with an empty env", function()
    local result = run_to_completion({ "/usr/bin/env" }, { env = {}, clear_env = true, max_stdout = 100000 })

    assert.are.equal(0, result.exit_code)
    assert.is_nil(env_lines(result)[INHERITED_NAME .. "=parent"])
  end)
end)

describe("local CLI runner option validation", function()
  local invalid_options = {
    ["non-string stdin"] = { stdin = 42 },
    ["NUL in stdin"] = { stdin = "a\0b" },
    ["non-table env"] = { env = "NAME=value" },
    ["list-shaped env"] = { env = { "NAME=value" } },
    ["empty env name"] = { env = { [""] = "value" } },
    ["separator in env name"] = { env = { ["NAME=x"] = "value" } },
    ["NUL in env name"] = { env = { ["NA\0ME"] = "value" } },
    ["non-string env value"] = { env = { NAME = 1 } },
    ["NUL in env value"] = { env = { NAME = "a\0b" } },
    ["non-boolean clear_env"] = { clear_env = "yes" },
  }

  for name, options in pairs(invalid_options) do
    it("rejects " .. name .. " without running anything", function()
      local runner_calls = 0
      local result
      local_cli.run(
        { "/bin/cat" },
        vim.tbl_extend("force", options, {
          runner = function()
            runner_calls = runner_calls + 1
          end,
        }),
        function(value)
          result = value
        end
      )

      assert.are.equal(0, runner_calls)
      assert.are.equal(-1, result.exit_code)
      assert.are.equal("invalid process options", result.stderr)
    end)
  end

  it("passes valid options through to an injected runner", function()
    local received
    run_to_completion({ "tool" }, {
      stdin = "prompt",
      env = { NAME = "value" },
      clear_env = true,
      runner = function(_, opts, done)
        received = opts
        done({ exit_code = 0 })
      end,
    })

    assert.are.equal("prompt", received.stdin)
    assert.are.same({ NAME = "value" }, received.env)
    assert.is_true(received.clear_env)
  end)
end)
