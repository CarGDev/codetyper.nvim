describe("thinking window teardown", function()
  it("stops its deferred timer without raising a conversion error", function()
    local state = require("codetyper.state.state")
    local fired = false
    local timer = vim.defer_fn(function()
      fired = true
    end, 20)
    state.timer = timer
    vim.v.errmsg = ""

    require("codetyper.adapters.nvim.ui.thinking.close_window")()
    vim.wait(100)

    assert.is_false(fired)
    assert.are.equal("", vim.v.errmsg)
  end)
end)
