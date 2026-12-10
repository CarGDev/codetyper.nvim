local function wait_for(predicate)
  assert.is_true(vim.wait(5000, predicate, 20))
end

describe("inline /@ @/ prompt injection", function()
  local original_llm
  local original_get_config
  local reply
  local metadata
  local sent_context
  local path
  local pending
  local hold_reply

  before_each(function()
    metadata = nil
    pending = nil
    hold_reply = false
    original_llm = package.loaded["codetyper.core.llm"]
    local codetyper = require("codetyper")
    original_get_config = codetyper.get_config
    codetyper.get_config = function()
      local config = require("codetyper.constants.defaults").get_defaults()
      config.llm.smart_selection = true
      return config
    end
    package.loaded["codetyper.core.llm"] = {
      smart_generate = function(_, context, callback)
        sent_context = context
        if hold_reply then
          pending = callback
          return
        end
        callback(reply, nil, metadata)
      end,
    }
    path = vim.fn.tempname() .. ".lua"
  end)

  after_each(function()
    package.loaded["codetyper.core.llm"] = original_llm
    require("codetyper").get_config = original_get_config
    require("codetyper.core.scheduler.scheduler").stop()
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(path)
  end)

  local function run_inline_prompt(lines, expected_marker)
    vim.fn.writefile(lines, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local prompt = require("codetyper.parser.get_last_prompt")(bufnr)
    require("codetyper.adapters.nvim.autocmds.process_single_prompt")(bufnr, prompt, path, true)
    local function buffer_lines()
      return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    end
    wait_for(function()
      return table.concat(buffer_lines(), "\n"):find(expected_marker, 1, true) ~= nil
    end)
    return buffer_lines()
  end

  it("replaces only the tag region, not the enclosing function", function()
    reply = "  local total = a + b"

    local result = run_inline_prompt({
      "local function add(a, b)",
      "  local seen = true",
      "  /@ add the numbers into total @/",
      "  return total, seen",
      "end",
    }, "local total")

    assert.are.same({
      "local function add(a, b)",
      "  local seen = true",
      "  local total = a + b",
      "  return total, seen",
      "end",
    }, result)
  end)

  it("keeps a fenced example inside an unfenced answer", function()
    reply = 'def f():\n    """\n    ```python\n    f()\n    ```\n    """\n    return 1'

    local result = run_inline_prompt({ "/@ add f @/" }, "return 1")

    assert.are.same(vim.split(reply, "\n"), result)
  end)

  it("does not overwrite another line when the tag was deleted while waiting", function()
    local patch = require("codetyper.core.diff.patch")
    patch.clear()
    hold_reply = true
    reply = "local one = 1"
    vim.fn.writefile({ "local a = 1", "/@ declare one @/", "local b = 2" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local prompt = require("codetyper.parser.get_last_prompt")(bufnr)
    require("codetyper.adapters.nvim.autocmds.process_single_prompt")(bufnr, prompt, path, true)
    wait_for(function()
      return pending ~= nil
    end)

    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, {})
    pending(reply, nil, nil)

    wait_for(function()
      return patch.stats().rejected == 1
    end)
    assert.are.same({ "local a = 1", "local b = 2" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
  end)

  it("unfences the final native tool answer and keeps its indentation", function()
    local loop = require("codetyper.core.agent.loop")
    local original_start_native = loop.start_native
    loop.start_native = function(_, _, on_complete)
      on_complete({}, "```lua\n  local total = a + b\n```")
    end
    reply = ""
    metadata = { provider = "claude", structured = true, tool_calls = { { id = "1", name = "x" } } }

    local result = run_inline_prompt({
      "local function add(a, b)",
      "  /@ add the numbers into total @/",
      "end",
    }, "local total")
    loop.start_native = original_start_native

    assert.are.same({ "local function add(a, b)", "  local total = a + b", "end" }, result)
  end)

  it("processes tags on demand with the default configuration", function()
    reply = "local one = 1"
    vim.fn.writefile({ "/@ declare one @/" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))

    require("codetyper.adapters.nvim.autocmds.check_all_prompts")()

    wait_for(function()
      return vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] == "local one = 1"
    end)
  end)

  it("does not send the provider name as the model", function()
    reply = "local one = 1"

    run_inline_prompt({ "/@ declare one @/" }, "local one")

    assert.is_nil(sent_context.model)
  end)
end)
