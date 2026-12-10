--- Parse agent-style LLM responses into file operations
--- Handles both fenced and unfenced content blocks.

local flog = require("codetyper.support.flog") -- TODO: remove after debugging
local fences = require("codetyper.core.llm.shared.fences")

---@class FileOperation
---@field action "create"|"modify"|"delete"
---@field path string File path (absolute)
---@field content string|nil New file content (for create)
---@field search string|nil Code to find (for modify)
---@field replace string|nil Replacement code (for modify)

--- Resolve a path relative to the correct base directory.
--- Handles monorepos where .git is in a parent dir but the actual source
--- is in a subdirectory (e.g., personalFinacesApp/.git but source in frontend/src/).
---
--- Strategy: find which base contains the first path segment (e.g. "src/"),
--- trying: target file's root, cwd, project_root — in that priority order.
---@param path string Relative path from model output (e.g. "src/interfaces/api/foo.ts")
---@param project_root string Git root or detected project root
---@param target_path string|nil The file being edited (used to infer the correct base)
---@return string absolute_path
---@return boolean ambiguous True when no candidate base or existing file confirmed this path
local function resolve_path(path, project_root, target_path)
  path = path:gsub("^%s+", ""):gsub("%s+$", "")
  if path:match("^/") then
    return path, false
  end

  local first_segment = path:match("^([^/]+)")
  if not first_segment then
    return project_root .. "/" .. path, false
  end

  -- Build list of candidate base directories, ordered by priority
  local candidates = {}

  -- 1. Infer base from target file: if target is .../frontend/src/api/me.ts
  --    and path starts with "src/", then base is .../frontend/
  if target_path then
    local target_abs = target_path
    -- Walk up from target file to find where first_segment lives
    local dir = vim.fn.fnamemodify(target_abs, ":h")
    for _ = 1, 10 do
      if dir == "" or dir == "/" then break end
      if vim.fn.fnamemodify(dir, ":t") == first_segment then
        -- The target's ancestor IS the first segment — base is its parent
        table.insert(candidates, vim.fn.fnamemodify(dir, ":h"))
        break
      end
      if vim.fn.isdirectory(dir .. "/" .. first_segment) == 1 then
        table.insert(candidates, dir)
        break
      end
      dir = vim.fn.fnamemodify(dir, ":h")
    end
  end

  -- 2. cwd
  table.insert(candidates, vim.fn.getcwd())

  -- 3. project root
  table.insert(candidates, project_root)

  -- Try each candidate: pick the first where first_segment exists
  for _, base in ipairs(candidates) do
    if vim.fn.isdirectory(base .. "/" .. first_segment) == 1 then
      return base .. "/" .. path, false
    end
  end

  -- If file already exists under any candidate, use that
  for _, base in ipairs(candidates) do
    if vim.fn.filereadable(base .. "/" .. path) == 1 then
      return base .. "/" .. path, false
    end
  end

  -- No candidate confirmed this path — fall back to the first candidate but
  -- flag it as ambiguous/unresolved (per Ambiguous Path Resolution Fails
  -- Loudly) instead of silently presenting a confident guess.
  return candidates[1] .. "/" .. path, true
end

--- Split response into sections by FILE: markers
---@param text string
---@return table[] sections { marker, path, body }
local function split_sections(text)
  local sections = {}
  -- Match FILE:ACTION path\n then capture everything until the next FILE: or end
  local pattern = "(FILE:%w+)%s+([^\n]+)\n"
  local last_end = 1

  -- Find all FILE: markers and their positions
  local markers = {}
  local search_start = 1
  while true do
    local m_start, m_end, action, path = text:find(pattern, search_start)
    if not m_start then
      break
    end
    table.insert(markers, { start = m_start, body_start = m_end + 1, action = action, path = path })
    search_start = m_end + 1
  end

  -- Extract body for each marker (everything between this marker and the next)
  for i, m in ipairs(markers) do
    local body_end
    if markers[i + 1] then
      body_end = markers[i + 1].start - 1
    else
      body_end = #text
    end
    local body = text:sub(m.body_start, body_end):gsub("%s+$", "")
    table.insert(sections, {
      action = m.action,
      path = m.path,
      body = body,
    })
  end

  return sections
end

--- Strip code fences from content if present
---@param body string
---@param path string Target file, whose own fences must survive when it is markdown
---@return string cleaned content
local function strip_fences(body, path)
  -- A fenced body ends at its closing fence; anything after it is commentary
  local fenced = fences.leading_block(body, path:match("%.md$") ~= nil)
  if fenced then
    return fenced
  end
  -- Remove closing fence
  local content = body:gsub("\n```%s*$", "")
  content = content:gsub("^```%s*$", "")
  return content
end

--- Parse tool calls from agent response
---@param response string
---@return table[] tool_calls { type, name, args, server, tool, command }
local function parse_tool_calls(response)
  local calls = {}
  local cleaned = response:gsub("@thinking.-end thinking\n?", "")

  -- Canonical local tools share their names and argument objects with native
  -- structured calls. Unknown marker names are deliberately ignored here;
  -- they must never become executable shell or MCP requests.
  local marker_tools = {
    CODEGRAPH = "codegraph_context",
    TOKENSAVE = "tokensave_search",
    CONTEXT7_RESOLVE = "context7_resolve_library",
    CONTEXT7_QUERY = "context7_query_docs",
    ASK_USER = "ask_user",
    ADD_IMPORT = "add_import",
  }

  local function is_object(value)
    if type(value) ~= "table" then
      return false
    end
    for key in pairs(value) do
      if type(key) ~= "string" then
        return false
      end
    end
    return true
  end

  for line in cleaned:gmatch("[^\n]+") do
    local marker_start = line:find("TOOL:", 1, true)
    if marker_start then
      local marker_line = line:sub(marker_start):gsub("\r$", ""):gsub("%s+$", "")
      local marker, payload = marker_line:match("^TOOL:([A-Z_]+)%s+(.+)$")

      if marker == "TERMINAL" and payload then
        table.insert(calls, {
          type = "terminal",
          command = payload:gsub("^%s+", ""):gsub("%s+$", ""),
        })
        flog.info("agent.parse", "TOOL:TERMINAL: " .. payload:sub(1, 80)) -- TODO: remove after debugging
      elseif marker == "MCP" and payload then
        local server_tool, json_args = payload:match("^(%S+)%s+(.+)$")
        local server, tool
        if server_tool then
          server, tool = server_tool:match("^([^/]+)/(.+)$")
        else
          local server_token = payload:match("^%s*(%S+)%s*$")
          if server_token then
            server, tool = server_token:match("^([^/]+)/(.+)$")
          end
        end
        if server and tool then
          local args
          if json_args then
            local ok, decoded = pcall(vim.json.decode, json_args)
            if ok and is_object(decoded) then
              args = decoded
            end
          else
            args = {}
          end
          if args then
            table.insert(calls, {
              type = "mcp",
              server = server,
              tool = tool,
              args = args,
            })
            flog.info("agent.parse", "TOOL:MCP: " .. server .. "/" .. tool) -- TODO: remove after debugging
          end
        end
      else
        local name = marker_tools[marker]
        if name and payload then
          local ok, args = pcall(vim.json.decode, payload)
          if ok and is_object(args) then
            table.insert(calls, {
              type = "registry",
              name = name,
              args = args,
            })
            flog.info("agent.parse", "TOOL:" .. marker .. " -> " .. name) -- TODO: remove after debugging
          end
        end
      end
    end
  end

  return calls
end

--- Parse a structured agent response into file operations and tool calls
---@param response string Raw LLM response
---@param project_root string Project root path
---@param target_path string|nil The file being edited (helps resolve paths in monorepos)
---@return FileOperation[] operations
---@return boolean is_agent_response
---@return table[] tool_calls
---@return string[] warnings Non-fatal issues detected while parsing (truncation, ambiguous paths)
local function parse_response(response, project_root, target_path)
  local ops = {}
  local warnings = {}

  -- Strip thinking block
  local cleaned = response:gsub("@thinking.-end thinking\n?", "")

  -- Parse tool calls regardless of FILE: markers
  local tool_calls = parse_tool_calls(response)

  if not cleaned:match("FILE:") and #tool_calls == 0 then
    return ops, false, tool_calls, warnings
  end

  flog.info("agent.parse", "detected agent response format") -- TODO: remove after debugging

  local sections = split_sections(cleaned)

  for _, section in ipairs(sections) do
    local full_path, ambiguous = resolve_path(section.path, project_root, target_path)
    if ambiguous then
      local warning = "Ambiguous path resolution (no confident match): " .. section.path .. " -> " .. full_path
      table.insert(warnings, warning)
      flog.warn("agent.parse", warning) -- TODO: remove after debugging
    end

    if section.action == "FILE:CREATE" then
      local content = strip_fences(section.body, full_path)
      if content:match("^%s*$") then
        local warning = "Dropped FILE:CREATE with empty/truncated body: " .. full_path
        table.insert(warnings, warning)
        flog.warn("agent.parse", warning) -- TODO: remove after debugging
      else
        table.insert(ops, {
          action = "create",
          path = full_path,
          content = content,
        })
        flog.info("agent.parse", "CREATE: " .. full_path) -- TODO: remove after debugging
      end

    elseif section.action == "FILE:MODIFY" then
      -- Extract SEARCH/REPLACE blocks from the body
      local body = section.body
      local search_start = 1
      while true do
        local s_start = body:find("<<<<<<< SEARCH\n", search_start)
        if not s_start then
          break
        end
        local sep = body:find("\n=======\n", s_start)
        local r_end = body:find("\n>>>>>>> REPLACE", sep or s_start)

        if sep and r_end then
          local search = body:sub(s_start + #"<<<<<<< SEARCH\n", sep - 1)
          local replace_text = body:sub(sep + #"\n=======\n", r_end - 1)

          table.insert(ops, {
            action = "modify",
            path = full_path,
            search = search,
            replace = replace_text,
          })
          flog.info("agent.parse", "MODIFY: " .. full_path) -- TODO: remove after debugging
          search_start = r_end + 1
        else
          break
        end
      end

    elseif section.action == "FILE:DELETE" then
      table.insert(ops, {
        action = "delete",
        path = full_path,
      })
      flog.info("agent.parse", "DELETE: " .. full_path) -- TODO: remove after debugging
    end
  end

  flog.info("agent.parse", string.format("parsed %d operations", #ops)) -- TODO: remove after debugging

  local is_agent = #ops > 0 or #tool_calls > 0
  return ops, is_agent, tool_calls, warnings
end

return parse_response
