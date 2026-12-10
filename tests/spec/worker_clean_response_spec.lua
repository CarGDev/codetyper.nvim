local worker = require("codetyper.core.scheduler.worker")

local function cleaned(response)
  local result
  worker.complete({
    id = "worker_test",
    status = "running",
    start_time = os.clock(),
    worker_type = "claude",
    event = { target_path = "/tmp/target.lua", prompt_content = "write it" },
    callback = function(value)
      result = value
    end,
  }, response)
  return result.response
end

describe("worker response cleanup", function()
  it("preserves the indentation of the generated code", function()
    assert.are.equal("    local a = 1\n    return a", cleaned("    local a = 1\n    return a\n"))
  end)

  it("preserves indentation inside a fenced block", function()
    assert.are.equal("    return a", cleaned("```lua\n    return a\n```"))
  end)

  it("keeps unfenced code that contains a fenced example", function()
    local code = 'def f():\n    """\n    ```python\n    f()\n    ```\n    """\n    return 1'

    assert.are.equal(code, cleaned(code))
  end)

  it("does not truncate code at bare keyword lines", function()
    local code = "if ready then\n  start()\nelse\n  stop()\nend"

    assert.are.equal(code, cleaned(code))
  end)

  it("does not truncate at break, continue or a bare return", function()
    local code = "for _, v in ipairs(list) do\n  break\nend\nreturn"

    assert.are.equal(code, cleaned(code))
  end)

  it("still strips surrounding prose", function()
    assert.are.equal("local a = 1", cleaned("Sure, here is the code you asked for\n\nlocal a = 1"))
  end)

  it("keeps elseif chains and strikethrough markup", function()
    local code = "if a then\n  x()\nelseif ready then\n  s = '<s>old</s>'\nend"

    assert.are.equal(code, cleaned(code))
  end)

  it("keeps agent file operations for the parser", function()
    local response = "FILE:CREATE a.lua\n```lua\nreturn 1\n```"

    assert.are.equal(response, cleaned(response))
  end)

  it("cuts an explanation that follows the first unfenced block", function()
    assert.are.equal("local a = 1", cleaned("local a = 1\n\nThen you can call it like this\n\nprint(a)"))
  end)
end)
