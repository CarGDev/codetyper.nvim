local executor = require("codetyper.core.agent.executor")
local parse_response = require("codetyper.core.agent.parse_response")

local function read_raw(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

local function write_raw(path, content)
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end

describe("agent file operations", function()
  local path

  before_each(function()
    path = vim.fn.tempname() .. ".lua"
  end)

  after_each(function()
    vim.fn.delete(path)
  end)

  it("writes a replacement containing percent signs literally", function()
    write_raw(path, "local msg = OLD\nreturn msg\n")

    local ok, err = executor.modify_file(path, "local msg = OLD", 'local msg = ("%d%%"):format(1) -- %1')

    assert.is_true(ok, err)
    assert.are.equal('local msg = ("%d%%"):format(1) -- %1\nreturn msg\n', read_raw(path))
  end)

  it("keeps the trailing newline of the file", function()
    write_raw(path, "a\nb\n")

    assert.is_true(executor.modify_file(path, "a", "c"))

    assert.are.equal("c\nb\n", read_raw(path))
  end)

  it("does not add a trailing newline to a file without one", function()
    write_raw(path, "a\nb")

    assert.is_true(executor.modify_file(path, "b", "c"))

    assert.are.equal("a\nc", read_raw(path))
  end)

  it("does not write fences or trailing prose into a created file", function()
    local ops = parse_response("FILE:CREATE /tmp/new.lua\n```lua\nreturn 1\n```\n\nI created the file for you.", "/tmp")

    assert.are.equal("return 1", ops[1].content)
  end)

  it("ends a created file at its first closing fence", function()
    local response = "FILE:CREATE /tmp/new.lua\n```lua\nreturn 1\n```\nThen run:\n```bash\nrm -rf build\n```"

    assert.are.equal("return 1", parse_response(response, "/tmp")[1].content)
  end)

  it("keeps fences nested in a created markdown file", function()
    local body = "# Title\n```bash\nmake\n```\nEnd"

    local ops = parse_response("FILE:CREATE /tmp/README.md\n```markdown\n" .. body .. "\n```\nDone.", "/tmp")

    assert.are.equal(body, ops[1].content)
  end)

  it("applies every distinct edit made to the same file", function()
    write_raw(path, "a\nb\n")

    local applied = executor.execute({
      { action = "modify", path = path, search = "a", replace = "x" },
      { action = "modify", path = path, search = "b", replace = "y" },
    })

    assert.are.equal(2, applied)
    assert.are.equal("x\ny\n", read_raw(path))
  end)

  it("keeps CRLF line endings", function()
    write_raw(path, "a\r\nb\r\n")

    assert.is_true(executor.modify_file(path, "a\nb", "c\nd"))

    assert.are.equal("c\r\nd\r\n", read_raw(path))
  end)
end)
