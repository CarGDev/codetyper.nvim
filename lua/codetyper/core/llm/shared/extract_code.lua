--- Extract code from an LLM response without altering the code itself.
local fences = require("codetyper.core.llm.shared.fences")
local is_agent_payload = require("codetyper.core.llm.shared.agent_payload")

--- Answers to these prompt types are read by a person, markdown included.
local PROSE_PROMPT_TYPES = {
  ask = true,
  explain = true,
}

local function strip_unfenced_prose(code)
  code = code:gsub("^Here.-:\n", "")
  code = code:gsub("^This.-:\n", "")
  code = code:gsub("^The following.-:\n", "")
  code = code:gsub("^Below.-:\n", "")

  code = code:gsub("\n\nThis code.-$", "")
  code = code:gsub("\n\nThe above.-$", "")
  code = code:gsub("\n\nNote:.-$", "")
  code = code:gsub("\n\nExplanation:.-$", "")
  return code
end

--- Drop surrounding blank lines while keeping the first line's indentation.
local function trim_blank_edges(code)
  code = code:gsub("^%s*\n", "")
  return (code:gsub("%s+$", ""))
end

---@param response string Raw LLM response
---@param prompt_type string|nil "ask" and "explain" answers are returned untouched
---@return string Extracted code
local function extract_code(response, prompt_type)
  if PROSE_PROMPT_TYPES[prompt_type] or is_agent_payload(response) then
    return response
  end

  local code = fences.outer_block(response) or response:match("^%s*```([^\n]-)```%s*$")
  return trim_blank_edges(code or strip_unfenced_prose(response))
end

return extract_code
