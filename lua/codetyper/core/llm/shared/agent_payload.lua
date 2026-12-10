--- Recognise responses that are parsed later by their markers and so must stay verbatim.
local search_replace = require("codetyper.core.diff.search_replace")

local FILE_ACTIONS = {
  CREATE = true,
  DELETE = true,
}

---@param response string
---@return boolean True for a complete SEARCH/REPLACE block or a usable FILE: operation
local function is_agent_payload(response)
  if search_replace.has_blocks(response) then
    return true
  end
  -- FILE:MODIFY is only usable with a block, which was ruled out above
  for action in ("\n" .. response):gmatch("\nFILE:(%u+)[ \t]+%S") do
    if FILE_ACTIONS[action] then
      return true
    end
  end
  return false
end

return is_agent_payload
