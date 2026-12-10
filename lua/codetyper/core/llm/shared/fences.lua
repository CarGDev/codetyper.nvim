--- Locate markdown code fences in model output without altering their contents.
local M = {}

local SHELL_LANGUAGES = {
  bash = true,
  console = true,
  sh = true,
  shell = true,
  ["shell-session"] = true,
  zsh = true,
}

local MARKDOWN_LANGUAGES = {
  markdown = true,
  md = true,
}

local MAX_LEAD_IN_LINES = 5
local MIN_SENTENCE_SPACES = 2

---@param line string
---@return table|nil fence { indent, ticks, language, info }
local function parse_fence(line)
  local indent, ticks, info = line:match("^(%s*)(```+)([^`]*)$")
  if not ticks then
    return nil
  end
  info = vim.trim(info)
  return { indent = #indent, ticks = #ticks, info = info, language = (info:match("^[%w_%+%-#]*")):lower() }
end

--- A closing fence is bare, at least as long, and not indented further than its opening.
local function closes(fence, opening)
  return fence.info == "" and fence.ticks >= opening.ticks and fence.indent <= opening.indent
end

--- Read the block opened at `open_index`.
---@param lines string[]
---@param open_index number
---@param is_markdown boolean|nil Whether the contents may hold fenced blocks of their own
---@return string content
---@return number|nil close_index nil when the block was never closed
function M.read_block(lines, open_index, is_markdown)
  local opening = parse_fence(lines[open_index])
  local nests = is_markdown or MARKDOWN_LANGUAGES[opening.language]
  local depth = 0
  for index = open_index + 1, #lines do
    local fence = parse_fence(lines[index])
    if fence and closes(fence, opening) then
      if depth == 0 then
        return table.concat(lines, "\n", open_index + 1, index - 1), index
      end
      depth = depth - 1
    elseif fence and nests and fence.info ~= "" then
      depth = depth + 1
    end
  end
  return table.concat(lines, "\n", open_index + 1), nil
end

--- A sentence that introduces an answer, as opposed to a line of code.
local function is_lead_in(line)
  local _, spaces = line:gsub("%s+", "")
  return line:match("^%u") ~= nil
    and line:match("[={};]") == nil
    and (line:match("[%.:!]%s*$") ~= nil or spaces >= MIN_SENTENCE_SPACES)
end

--- Index of the fence that wraps the answer: only blank lines or a short prose
--- lead-in may precede it. A fence further down belongs to the code itself.
local function wrapper_index(lines)
  local lead_in_lines = 0
  for index, line in ipairs(lines) do
    if parse_fence(line) then
      return index
    end
    if line:match("%S") then
      lead_in_lines = lead_in_lines + 1
      if lead_in_lines > MAX_LEAD_IN_LINES or not is_lead_in(line) then
        return nil
      end
    end
  end
  return nil
end

--- Contents of the one block that answers the request: the first that is not a
--- shell command, or the first block when all of them are. Blocks are never merged.
---@param response string
---@return string|nil code nil when the response is not fenced
function M.outer_block(response)
  local lines = vim.split(response, "\n", { plain = true })
  local index = wrapper_index(lines)
  local first_block = nil
  while index and index <= #lines do
    local fence = parse_fence(lines[index])
    if fence then
      local content, close_index = M.read_block(lines, index)
      if content ~= "" then
        if not SHELL_LANGUAGES[fence.language] then
          return content
        end
        first_block = first_block or content
      end
      index = close_index or #lines
    end
    index = index + 1
  end
  return first_block
end

--- Body of a block that starts the text, ignoring whatever follows its closing fence.
---@param text string
---@param is_markdown boolean|nil
---@return string|nil content nil when the text does not start with a fence
function M.leading_block(text, is_markdown)
  local lines = vim.split(text, "\n", { plain = true })
  for index, line in ipairs(lines) do
    if line:match("%S") then
      if not parse_fence(line) then
        return nil
      end
      return (M.read_block(lines, index, is_markdown))
    end
  end
  return nil
end

return M
