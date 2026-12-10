local extract_code = require("codetyper.core.llm.shared.extract_code")

describe("response extraction", function()
  it("keeps a chat answer verbatim, fences and notes included", function()
    local answer = "Use it like this:\n\n```lua\nlocal x = 1\n```\n\nNote: x is local."

    assert.are.equal(answer, extract_code(answer, "ask"))
    assert.are.equal(answer, extract_code(answer, "explain"))
  end)

  it("keeps agent file operations verbatim", function()
    local response = table.concat({
      "FILE:CREATE a.py",
      "```python",
      "def a():",
      '    """Do a.',
      "",
      "    Note: kept.",
      '    """',
      "    return 1",
      "```",
    }, "\n")

    assert.are.equal(response, extract_code(response))
  end)

  it("preserves indentation of unfenced code", function()
    assert.are.equal("    local a = 1\n    return a", extract_code("    local a = 1\n    return a\n"))
  end)

  it("preserves indentation of fenced code", function()
    assert.are.equal("    return a", extract_code("```lua\n    return a\n```"))
  end)

  it("does not cut code at a Note: paragraph inside it", function()
    local code = "local doc = [[\nTitle\n\nNote: part of the string.\n]]\nreturn doc"

    assert.are.equal(code, extract_code("```lua\n" .. code .. "\n```"))
  end)

  it("drops the prose around a fenced block", function()
    local response = "Here is the code:\n```lua\nreturn 1\n```\nThis code returns one."

    assert.are.equal("return 1", extract_code(response))
  end)

  it("accepts any info string on an opening fence", function()
    for _, opening in ipairs({ "``` lua", "```python:main.py", "```js title=x" }) do
      assert.are.equal("code()", extract_code(opening .. "\ncode()\n```\nDone."))
    end
  end)

  it("keeps unfenced code that contains a fenced example", function()
    local code = 'def f():\n    """\n    ```python\n    f()\n    ```\n    """\n    return 1'

    assert.are.equal(code, extract_code(code))
  end)

  it("does not merge a usage or shell block into the code", function()
    local usage = "```lua\nreturn 1\n```\nUsage:\n```lua\nprint(f())\n```"
    local install = "Install first:\n```bash\nnpm i x\n```\nThen add:\n```ts\nimport x\n```"

    assert.are.equal("return 1", extract_code(usage))
    assert.are.equal("import x", extract_code(install))
  end)

  it("keeps fences nested inside a block", function()
    local markdown = "# Title\n```bash\nmake\n```\nEnd"
    local docstring = 'x = """\n    ```\n    f()\n    ```\n"""'

    assert.are.equal(markdown, extract_code("```markdown\n" .. markdown .. "\n```"))
    assert.are.equal(docstring, extract_code("```python\n" .. docstring .. "\n```"))
  end)

  it("extracts a tag answer whose agent markers cannot be parsed", function()
    for _, marker in ipairs({ "FILE:XXX a", "FILE:MODIFY a.lua", "<<<<<<< SEARCH" }) do
      local response = "Here you go:\n```lua\nreturn 1\n```\n" .. marker .. " "

      assert.are.equal("return 1", extract_code(response))
    end
  end)

  it("keeps every complete SEARCH/REPLACE form verbatim", function()
    for _, response in ipairs({
      "```\n------- SEARCH\na\n=======\nb\n+++++++ REPLACE\n```",
      "```\n[SEARCH]\na\n[REPLACE]\nb\n[END]\n```",
      "```\n<<<<<<< SEARCH\na\n=======\nb\n>>>>>>> REPLACE\n```",
    }) do
      assert.are.equal(response, extract_code(response))
    end
  end)

  it("passes the prompt type through every provider parser", function()
    local answer = "Example:\n```lua\nreturn 1\n```"
    local openai = require("codetyper.core.llm.providers.openai.response")
    local claude = require("codetyper.core.llm.providers.claude.response")
    local ollama = require("codetyper.core.llm.providers.ollama.response")
    local copilot = require("codetyper.core.llm.providers.copilot.response")

    assert.are.equal(answer, openai.parse({ output_text = answer }, "ask").code)
    assert.are.equal(answer, claude.parse({ content = { { type = "text", text = answer } } }, "ask").code)
    assert.are.equal(answer, ollama({ response = answer }, "ask").code)
    assert.are.equal(answer, copilot({ choices = { { message = { content = answer } } } }, "ask").code)
  end)
end)
