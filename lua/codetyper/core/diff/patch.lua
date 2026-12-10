---@mod codetyper.agent.patch Patch system with staleness detection
---@brief [[
--- Manages code patches with buffer snapshots for staleness detection.
--- Patches are queued for safe injection when completion popup is not visible.
--- Uses SEARCH/REPLACE blocks for reliable code editing.
---@brief ]]

local M = {}

local inject_mod = require("codetyper.inject.inject")
local params = require("codetyper.params.agents.patch")
local logger = require("codetyper.support.logger")
local flog = require("codetyper.support.flog")

--- Lazy load search_replace module
local function get_search_replace_module()
  return require("codetyper.core.diff.search_replace")
end

--- Lazy load conflict module
local function get_conflict_module()
  return require("codetyper.window.conflict")
end

--- Configuration for patch behavior
local config = params.config

---@class BufferSnapshot
---@field bufnr number Buffer number
---@field changedtick number vim.b.changedtick at snapshot time
---@field content_hash string Hash of buffer content in range
---@field range {start_line: number, end_line: number}|nil Range snapshotted

---@class PatchCandidate
---@field id string Unique patch ID
---@field event_id string Related PromptEvent ID
---@field source_bufnr number Source buffer where prompt tags are (coder file)
---@field target_bufnr number Target buffer for injection (real file)
---@field target_path string Target file path
---@field original_snapshot BufferSnapshot Snapshot at event creation
---@field generated_code string Code to inject
---@field injection_range {start_line: number, end_line: number}|nil
---@field injection_strategy string "append"|"replace"|"insert"|"search_replace"
---@field confidence number Confidence score (0.0-1.0)
---@field status string "pending"|"applied"|"stale"|"rejected"
---@field created_at number Timestamp
---@field applied_at number|nil When applied
---@field use_search_replace boolean Whether to use SEARCH/REPLACE block parsing
---@field search_replace_blocks table[]|nil Parsed SEARCH/REPLACE blocks

--- Patch storage
---@type PatchCandidate[]
local patches = {}

--- Patch ID counter
local patch_counter = 0

--- Generate unique patch ID
---@return string
function M.generate_id()
  patch_counter = patch_counter + 1
  return string.format("patch_%d_%d", os.time(), patch_counter)
end

--- Hash buffer content in range
---@param bufnr number
---@param start_line number|nil 1-indexed, nil for whole buffer
---@param end_line number|nil 1-indexed, nil for whole buffer
---@return string
local function hash_buffer_range(bufnr, start_line, end_line)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return ""
  end

  local lines
  if start_line and end_line then
    lines = vim.api.nvim_buf_get_lines(bufnr, start_line - 1, end_line, false)
  else
    lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  end

  local content = table.concat(lines, "\n")
  local hash = 0
  for i = 1, #content do
    hash = (hash * 31 + string.byte(content, i)) % 2147483647
  end
  return string.format("%x", hash)
end

--- Take a snapshot of buffer state
---@param bufnr number Buffer number
---@param range {start_line: number, end_line: number}|nil Optional range
---@return BufferSnapshot
function M.snapshot_buffer(bufnr, range)
  local changedtick = 0
  if vim.api.nvim_buf_is_valid(bufnr) then
    changedtick = vim.api.nvim_buf_get_var(bufnr, "changedtick") or vim.b[bufnr].changedtick or 0
  end

  local content_hash
  if range then
    content_hash = hash_buffer_range(bufnr, range.start_line, range.end_line)
  else
    content_hash = hash_buffer_range(bufnr, nil, nil)
  end

  return {
    bufnr = bufnr,
    changedtick = changedtick,
    content_hash = content_hash,
    range = range,
  }
end

--- Check if buffer changed since snapshot
---@param snapshot BufferSnapshot
---@return boolean is_stale
---@return string|nil reason
function M.is_snapshot_stale(snapshot)
  if not vim.api.nvim_buf_is_valid(snapshot.bufnr) then
    return true, "buffer_invalid"
  end

  -- Check changedtick first (fast path)
  local current_tick = vim.api.nvim_buf_get_var(snapshot.bufnr, "changedtick") or vim.b[snapshot.bufnr].changedtick or 0

  if current_tick ~= snapshot.changedtick then
    -- Changedtick differs, but might be just cursor movement
    -- Verify with content hash
    local current_hash
    if snapshot.range then
      current_hash = hash_buffer_range(snapshot.bufnr, snapshot.range.start_line, snapshot.range.end_line)
    else
      current_hash = hash_buffer_range(snapshot.bufnr, nil, nil)
    end

    if current_hash ~= snapshot.content_hash then
      return true, "content_changed"
    end
  end

  return false, nil
end

--- Check if a patch is stale
---@param patch PatchCandidate
---@return boolean
---@return string|nil reason
function M.is_stale(patch)
  return M.is_snapshot_stale(patch.original_snapshot)
end

--- Queue a patch for deferred application
---@param patch PatchCandidate
---@return PatchCandidate
function M.queue_patch(patch)
  patch.id = patch.id or M.generate_id()
  patch.status = patch.status or "pending"
  patch.created_at = patch.created_at or os.time()

  table.insert(patches, patch)

  -- Log patch creation
  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "patch",
      message = string.format("Patch queued: %s (confidence: %.2f)", patch.id, patch.confidence or 0),
      data = {
        patch_id = patch.id,
        event_id = patch.event_id,
        target_path = patch.target_path,
        code_preview = patch.generated_code:sub(1, 50),
      },
    })
  end)

  return patch
end

--- Create patch from event and response
---@param event table PromptEvent
---@param generated_code string
---@param confidence number
---@param strategy string|nil Injection strategy (overrides intent-based)
---@return PatchCandidate
function M.create_from_event(event, generated_code, confidence, strategy)
  flog.info("patch.create", string.format(
    "event_id=%s target=%s intent=%s override=%s range=%s injection_range=%s code_type=%s code_len=%d",
    event.id or "nil",
    event.target_path or "nil",
    event.intent and event.intent.action or "nil",
    event.intent_override and event.intent_override.action or "nil",
    event.range and (event.range.start_line .. "-" .. event.range.end_line) or "nil",
    event.injection_range and (event.injection_range.start_line .. "-" .. event.injection_range.end_line) or "nil",
    type(generated_code),
    generated_code and #generated_code or 0
  ))
  flog.debug("patch.create", "code_preview: " .. (generated_code and generated_code:sub(1, 200):gsub("\n", "\\n") or "nil"))

  -- Source buffer is where the prompt tags are (could be coder file)
  local source_bufnr = event.bufnr

  -- Get target buffer (where code should be injected - the real file)
  local target_bufnr = vim.fn.bufnr(event.target_path)
  if target_bufnr == -1 then
    -- Try to find by filename
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local name = vim.api.nvim_buf_get_name(buf)
      if name == event.target_path then
        target_bufnr = buf
        break
      end
    end
  end

  -- Detect if this is an inline prompt (source == target, not a .codetyper/ file)
  local is_inline = (source_bufnr == target_bufnr)
    or (event.target_path and not event.target_path:match("%.codetyper%."))

  -- Take snapshot of the scope range in target buffer (for staleness detection)
  local snapshot_range = event.scope_range or event.range
  local snapshot = M.snapshot_buffer(target_bufnr ~= -1 and target_bufnr or event.bufnr, snapshot_range)

  -- Check if the response contains SEARCH/REPLACE blocks
  local search_replace = get_search_replace_module()
  local sr_blocks = search_replace.parse_blocks(generated_code)
  local use_search_replace = #sr_blocks > 0

  -- Determine injection strategy and range based on intent
  local injection_strategy = strategy
  local injection_range = nil

  -- Handle intent_override from transform-selection (e.g., cursor insert mode)
  if event.intent_override and event.intent_override.action then
    injection_strategy = event.intent_override.action
    -- Use injection_range from transform-selection, not event.range
    injection_range = event.injection_range
      or (
        event.range
        and {
          start_line = event.range.start_line,
          end_line = event.range.end_line,
        }
      )
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "info",
        message = string.format(
          "Using override strategy: %s (%s)",
          injection_strategy,
          injection_range and (injection_range.start_line .. "-" .. injection_range.end_line) or "nil"
        ),
      })
    end)
  -- If we have SEARCH/REPLACE blocks, use that strategy
  elseif use_search_replace then
    injection_strategy = "search_replace"
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "info",
        message = string.format("Using SEARCH/REPLACE mode with %d block(s)", #sr_blocks),
      })
    end)
  elseif is_inline and event.range then
    -- Inline prompts: always replace the selection (we asked LLM for "code that replaces lines X-Y")
    injection_strategy = "replace"
    local start_line = math.max(1, event.range.start_line or 1)
    local end_line = math.max(1, event.range.end_line or 1)
    if end_line < start_line then
      end_line = start_line
    end
    -- Prefer scope_range if event.range is invalid (0-0) and we have scope
    if (event.range.start_line == 0 or event.range.end_line == 0) and event.scope_range then
      start_line = math.max(1, event.scope_range.start_line or 1)
      end_line = math.max(1, event.scope_range.end_line or 1)
      if end_line < start_line then
        end_line = start_line
      end
    end
    injection_range = { start_line = start_line, end_line = end_line }
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "info",
        message = string.format("Inline: replace lines %d-%d", start_line, end_line),
      })
    end)
  elseif not injection_strategy and event.intent then
    local intent_mod = require("codetyper.core.intent")
    if intent_mod.is_replacement(event.intent) then
      injection_strategy = "replace"

      -- INLINE PROMPTS: Always use tag range
      -- The LLM is told specifically to replace the tagged region
      if is_inline and event.range then
        injection_range = {
          start_line = event.range.start_line,
          end_line = event.range.end_line,
        }
        pcall(function()
          local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
          logs_add({
            type = "info",
            message = string.format(
              "Inline prompt: will replace tag region (lines %d-%d)",
              event.range.start_line,
              event.range.end_line
            ),
          })
        end)
      -- CODER FILES: Use scope range for replacement
      elseif event.scope_range then
        injection_range = event.scope_range
      else
        -- Fallback: no scope found (treesitter didn't find function)
        -- Use tag range - the generated code will replace the tag region
        injection_range = {
          start_line = event.range.start_line,
          end_line = event.range.end_line,
        }
        pcall(function()
          local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
          logs_add({
            type = "warning",
            message = "No scope found, using tag range as fallback",
          })
        end)
      end
    elseif event.intent.action == "insert" then
      injection_strategy = "insert"
      -- Insert at prompt location (use full tag range)
      injection_range = { start_line = event.range.start_line, end_line = event.range.end_line }
    elseif event.intent.action == "append" then
      injection_strategy = "append"
      -- Will append to end of file
    else
      injection_strategy = "append"
    end
  end

  injection_strategy = injection_strategy or "append"

  local range_str = injection_range and string.format("%d-%d", injection_range.start_line, injection_range.end_line)
    or "nil"
  logger.info(
    "patch",
    string.format(
      "create: is_inline=%s strategy=%s range=%s use_sr=%s intent_action=%s",
      tostring(is_inline),
      injection_strategy,
      range_str,
      tostring(use_search_replace),
      event.intent and event.intent.action or "nil"
    )
  )

  return {
    id = M.generate_id(),
    event_id = event.id,
    source_bufnr = source_bufnr, -- Where prompt tags are (coder file)
    target_bufnr = target_bufnr, -- Where code goes (real file)
    target_path = event.target_path,
    original_snapshot = snapshot,
    generated_code = generated_code,
    injection_range = injection_range,
    injection_strategy = injection_strategy,
    confidence = confidence,
    status = "pending",
    created_at = os.time(),
    intent = event.intent,
    scope = event.scope,
    -- Store the prompt tag range so we can delete it after applying
    prompt_tag_range = event.range,
    -- Mark if this is an inline prompt (tags in source file, not coder file)
    is_inline_prompt = is_inline,
    -- SEARCH/REPLACE support
    use_search_replace = use_search_replace,
    search_replace_blocks = use_search_replace and sr_blocks or nil,
    -- Extmarks for injection range (99-style: apply at current position after user edits)
    injection_marks = event.injection_marks,
    -- Preserve intent_override so apply() can distinguish transform prompts from tag prompts
    intent_override = event.intent_override,
  }
end

--- Get all pending patches
---@return PatchCandidate[]
function M.get_pending()
  local pending = {}
  for _, patch in ipairs(patches) do
    if patch.status == "pending" then
      table.insert(pending, patch)
    end
  end
  return pending
end

--- Get patch by ID
---@param id string
---@return PatchCandidate|nil
function M.get(id)
  for _, patch in ipairs(patches) do
    if patch.id == id then
      return patch
    end
  end
  return nil
end

--- Get patches for event
---@param event_id string
---@return PatchCandidate[]
function M.get_for_event(event_id)
  local result = {}
  for _, patch in ipairs(patches) do
    if patch.event_id == event_id then
      table.insert(result, patch)
    end
  end
  return result
end

--- Mark patch as applied
---@param id string
---@return boolean
function M.mark_applied(id)
  local patch = M.get(id)
  if patch then
    patch.status = "applied"
    patch.applied_at = os.time()
    return true
  end
  return false
end

--- Mark patch as stale
---@param id string
---@param reason string|nil
---@return boolean
function M.mark_stale(id, reason)
  local patch = M.get(id)
  if patch then
    patch.status = "stale"
    patch.stale_reason = reason
    return true
  end
  return false
end

--- Mark patch as rejected
---@param id string
---@param reason string|nil
---@return boolean
function M.mark_rejected(id, reason)
  local patch = M.get(id)
  if patch then
    patch.status = "rejected"
    patch.reject_reason = reason
    return true
  end
  return false
end

--- Check if it's safe to modify the buffer (not in insert or visual mode)
---@return boolean
local function is_safe_to_modify()
  local mode = vim.fn.mode()
  -- Don't modify if in insert mode, visual mode, or completion is visible
  if mode == "i" or mode == "ic" or mode == "ix" then
    return false
  end
  -- Visual modes: v (char), V (line), \22 (block)
  if mode == "v" or mode == "V" or mode == "\22" then
    return false
  end
  if vim.fn.pumvisible() == 1 then
    return false
  end
  return true
end

--- Whether the range about to be replaced still holds the text the request was made for.
--- Deleting that text collapses the marks onto a neighbouring line while they stay valid.
---@param patch PatchCandidate
---@param bufnr number
---@return boolean
local function holds_marked_text(patch, bufnr)
  local injection = patch.injection_marks
  if not injection or not injection.original_lines then
    return true
  end

  local range = patch.injection_range
  local marks = require("codetyper.core.marks")
  if marks.is_valid(injection.start_mark) and marks.is_valid(injection.end_mark) then
    local start_row, _, end_row = marks.range_to_vim(injection.start_mark, injection.end_mark)
    range = { start_line = start_row + 1, end_line = end_row + 1 }
  end
  if not range then
    return false
  end

  local current = vim.api.nvim_buf_get_lines(bufnr, range.start_line - 1, range.end_line, false)
  return vim.deep_equal(current, injection.original_lines)
end

--- Apply a patch to the target buffer
---@param patch PatchCandidate
---@return boolean success
---@return string|nil error
function M.apply(patch)
  flog.info(
    "patch.apply",
    string.format(
      "id=%s strategy=%s range=%s target=%s code_type=%s code_len=%s",
      patch.id,
      tostring(patch.injection_strategy),
      patch.injection_range and (patch.injection_range.start_line .. "-" .. patch.injection_range.end_line) or "nil",
      tostring(patch.target_path),
      type(patch.generated_code),
      patch.generated_code and #patch.generated_code or 0
    )
  )
  logger.info(
    "patch",
    string.format(
      "apply() entered: id=%s strategy=%s has_range=%s",
      patch.id,
      tostring(patch.injection_strategy),
      patch.injection_range and "yes" or "no"
    )
  )

  -- Check if safe to modify (not in insert or visual mode)
  if not is_safe_to_modify() then
    logger.info("patch", "apply aborted: not safe (insert/visual mode or pum visible)")
    return false, "user_typing"
  end

  -- Check staleness (skip when we have valid extmarks - 99-style: position tracked across edits)
  local has_valid_marks = false
  if patch.injection_marks and patch.injection_marks.start_mark and patch.injection_marks.end_mark then
    local marks_mod = require("codetyper.core.marks")
    if marks_mod.is_valid(patch.injection_marks.start_mark) and marks_mod.is_valid(patch.injection_marks.end_mark) then
      has_valid_marks = true
    end
  end
  -- When extmarks are valid, skip staleness — extmarks track the correct position across edits.
  -- When extmarks are missing, log a warning but still attempt injection at the original range
  -- rather than silently dropping the patch.
  if not has_valid_marks then
    local is_stale, stale_reason = M.is_stale(patch)
    if is_stale then
      logger.warn("patch", string.format("Patch %s: snapshot stale (%s), attempting injection anyway", patch.id, stale_reason or "unknown"))
    end
  end

  -- Ensure target buffer is valid
  local target_bufnr = patch.target_bufnr
  if target_bufnr == -1 or not vim.api.nvim_buf_is_valid(target_bufnr) then
    -- Try to load buffer from path
    target_bufnr = vim.fn.bufadd(patch.target_path)
    if target_bufnr == 0 then
      M.mark_rejected(patch.id, "buffer_not_found")
      return false, "target buffer not found"
    end
    vim.fn.bufload(target_bufnr)
    patch.target_bufnr = target_bufnr
  end

  -- Prepare code to inject (may be overwritten when SEARCH/REPLACE fails and we use REPLACE parts only)
  local code_to_inject = patch.generated_code
  if not code_to_inject or type(code_to_inject) ~= "string" then
    flog.error("patch.apply", "generated_code is " .. type(code_to_inject) .. ", rejecting patch")
    M.mark_rejected(patch.id, "invalid_code_type")
    return false, "invalid_code_type"
  end
  local code_lines = vim.split(code_to_inject, "\n", { plain = true })
  -- Ensure every element is a string (protect against E5101)
  for i, line in ipairs(code_lines) do
    if type(line) ~= "string" then
      code_lines[i] = tostring(line)
    end
  end

  -- Replace in-buffer thinking placeholder with actual code (if we inserted one when worker started).
  -- Skip when patch uses SEARCH/REPLACE: that path needs the original buffer content and parses blocks itself.
  local thinking_placeholder = require("codetyper.core.thinking_placeholder")
  local ph = thinking_placeholder.get(patch.event_id)
  if
    ph
    and ph.bufnr
    and vim.api.nvim_buf_is_valid(ph.bufnr)
    and not (patch.use_search_replace and patch.search_replace_blocks and #patch.search_replace_blocks > 0)
  then
    local marks_mod = require("codetyper.core.marks")
    if marks_mod.is_valid(ph.start_mark) and marks_mod.is_valid(ph.end_mark) then
      local sr, sc, er, ec = marks_mod.range_to_vim(ph.start_mark, ph.end_mark)
      if sr ~= nil then
        vim.api.nvim_buf_set_text(ph.bufnr, sr, sc, er, ec, code_lines)
        thinking_placeholder.clear(patch.event_id)
        M.mark_applied(patch.id)
        return true
      end
    end
    thinking_placeholder.clear(patch.event_id)
  end

  -- Use the stored inline prompt flag (computed during patch creation)
  -- For inline prompts, we replace the tag region directly instead of separate remove + inject
  local source_bufnr = patch.source_bufnr
  local is_inline_prompt = patch.is_inline_prompt or (source_bufnr == target_bufnr)
  local tags_removed = 0

  -- Get filetype for smart injection
  local filetype = vim.fn.fnamemodify(patch.target_path or "", ":e")

  if patch.use_search_replace and patch.search_replace_blocks and #patch.search_replace_blocks > 0 then
    -- Apply SEARCH/REPLACE blocks
    local search_replace = get_search_replace_module()
    local success, err = search_replace.apply_to_buffer(target_bufnr, patch.search_replace_blocks)

    if success then
      M.mark_applied(patch.id)

      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "success",
          message = string.format(
            "Patch %s applied via SEARCH/REPLACE (%d block(s))",
            patch.id,
            #patch.search_replace_blocks
          ),
          data = {
            target_path = patch.target_path,
            blocks_applied = #patch.search_replace_blocks,
          },
        })
      end)

      -- Learn from successful code generation
      pcall(function()
        local brain = require("codetyper.core.memory")
        if brain.is_initialized() then
          local intent_type = patch.intent and patch.intent.type or "unknown"
          brain.learn({
            type = "code_completion",
            file = patch.target_path,
            timestamp = os.time(),
            data = {
              intent = intent_type,
              method = "search_replace",
              language = filetype,
              confidence = patch.confidence or 0.5,
            },
          })
        end
      end)

      return true, nil
    else
      -- SEARCH/REPLACE failed: replace ONLY within the known injection_range using the
      -- REPLACE-only content. NEVER fall through to line-based/EOF injection — that
      -- generic dispatch does not recognize the "search_replace" strategy and appends
      -- at end-of-file with no range, which is the confirmed data-loss bug.
      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "warning",
          message = string.format(
            "SEARCH/REPLACE failed: %s. Replacing within injection range only.",
            err or "unknown"
          ),
        })
      end)

      local replace_only = {}
      for _, block in ipairs(patch.search_replace_blocks) do
        if block.replace and block.replace ~= "" then
          for _, line in ipairs(vim.split(block.replace, "\n", { plain = true })) do
            table.insert(replace_only, line)
          end
        end
      end

      if #replace_only == 0 then
        flog.error("patch.apply", "SEARCH/REPLACE failed and all REPLACE blocks are empty; nothing to inject")
        logger.error("patch", string.format("Patch %s: SR fallback aborted, nothing to inject", patch.id))
        M.mark_rejected(patch.id, "nothing_to_inject")
        return false, "nothing to inject"
      end

      if not patch.injection_range then
        flog.error("patch.apply", "SEARCH/REPLACE failed and no injection_range available; refusing EOF append")
        logger.error("patch", string.format("Patch %s: SR fallback aborted, no injection_range", patch.id))
        M.mark_rejected(patch.id, "no_injection_range")
        return false, "SEARCH/REPLACE failed and no injection range available"
      end

      local line_count = vim.api.nvim_buf_line_count(target_bufnr)
      local range_start = math.max(1, patch.injection_range.start_line)
      local range_end = math.min(line_count, patch.injection_range.end_line)
      vim.api.nvim_buf_set_lines(target_bufnr, range_start - 1, range_end, false, replace_only)
      M.mark_applied(patch.id)

      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "success",
          message = string.format(
            "Patch %s applied via range-bound fallback (SEARCH/REPLACE failed, replaced lines %d-%d)",
            patch.id,
            range_start,
            range_end
          ),
        })
      end)

      return true, nil
    end
  end

  if patch.injection_strategy == "replace" and not holds_marked_text(patch, target_bufnr) then
    M.mark_rejected(patch.id, "tag_changed")
    require("codetyper.support.utils").notify(
      "Prompt tag changed or removed while waiting; code was not inserted",
      vim.log.levels.WARN
    )
    return false, "tag_changed"
  end

  -- Use smart injection module for intelligent import handling
  local inject_result = nil

  local has_range = patch.injection_range ~= nil
  local apply_msg = string.format(
    "apply: id=%s strategy=%s has_range=%s is_inline=%s target_bufnr=%s",
    patch.id,
    patch.injection_strategy or "nil",
    tostring(has_range),
    tostring(is_inline_prompt),
    tostring(target_bufnr)
  )
  logger.info("patch", apply_msg)

  -- Apply based on strategy using smart injection
  local ok, err = pcall(function()
    -- Prepare injection options
    local inject_opts = {
      strategy = patch.injection_strategy,
      filetype = filetype,
      sort_imports = true,
    }

    if patch.injection_strategy == "replace" and patch.injection_range then
      -- Replace the scope range with the new code
      local start_line = patch.injection_range.start_line
      local end_line = patch.injection_range.end_line

      -- 99-style: use extmarks so we apply at current position (survives user typing)
      local marks = require("codetyper.core.marks")
      if patch.injection_marks and patch.injection_marks.start_mark and patch.injection_marks.end_mark then
        local sm, em = patch.injection_marks.start_mark, patch.injection_marks.end_mark
        if marks.is_valid(sm) and marks.is_valid(em) then
          local sr, sc, er, ec = marks.range_to_vim(sm, em)
          if sr ~= nil then
            start_line = sr + 1
            end_line = er + 1
            pcall(function()
              local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
              logs_add({
                type = "info",
                message = string.format("Applying at extmark range (lines %d-%d)", start_line, end_line),
              })
            end)
            marks.delete(sm)
            marks.delete(em)
          end
        end
      end

      -- For inline prompts, use scope range directly (tags are inside scope)
      -- No adjustment needed since we didn't remove tags yet
      if not is_inline_prompt and patch.scope and patch.scope.type then
        -- For coder files, tags were already removed, so we may need to find the scope again
        local found_range = nil
        pcall(function()
          local parsers = require("nvim-treesitter.parsers")
          local parser = parsers.get_parser(target_bufnr)
          if parser then
            local tree = parser:parse()[1]
            if tree then
              local root = tree:root()
              -- Find the function/method node that contains our original position
              local function find_scope_node(node)
                local node_type = node:type()
                local is_scope = node_type:match("function")
                  or node_type:match("method")
                  or node_type:match("class")
                  or node_type:match("declaration")

                if is_scope then
                  local s_row, _, e_row, _ = node:range()
                  -- Check if this scope roughly matches our expected range
                  if math.abs(s_row - (start_line - 1)) <= 5 then
                    found_range = { start_line = s_row + 1, end_line = e_row + 1 }
                    return true
                  end
                end

                for child in node:iter_children() do
                  if find_scope_node(child) then
                    return true
                  end
                end
                return false
              end
              find_scope_node(root)
            end
          end
        end)

        if found_range then
          start_line = found_range.start_line
          end_line = found_range.end_line
        end
      end

      -- Clamp to valid range
      local line_count = vim.api.nvim_buf_line_count(target_bufnr)
      start_line = math.max(1, start_line)
      end_line = math.min(line_count, end_line)

      inject_opts.range = { start_line = start_line, end_line = end_line }
    elseif patch.injection_strategy == "insert" and patch.injection_range then
      -- For inline tag prompts (/@...@/), replace the tag range with the code.
      -- For transform prompts (no tags), keep insert strategy at cursor position.
      if is_inline_prompt and patch.prompt_tag_range and not patch.intent_override then
        inject_opts.range = {
          start_line = patch.prompt_tag_range.start_line,
          end_line = patch.prompt_tag_range.end_line,
        }
        inject_opts.strategy = "replace"
      else
        inject_opts.range = { start_line = patch.injection_range.start_line }
      end
    end

    -- Log inline prompt handling
    if is_inline_prompt then
      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "info",
          message = string.format(
            "Inline prompt: replacing lines %d-%d",
            inject_opts.range and inject_opts.range.start_line or 0,
            inject_opts.range and inject_opts.range.end_line or 0
          ),
        })
      end)
    end

    -- Diagnostic: log inject_opts before calling inject (why injection might not run)
    local range_str = inject_opts.range
        and string.format("%s-%s", tostring(inject_opts.range.start_line), tostring(inject_opts.range.end_line or ""))
      or "nil"
    logger.info(
      "patch",
      string.format(
        "inject_opts: strategy=%s range=%s code_len=%d",
        inject_opts.strategy or "nil",
        range_str,
        code_to_inject and #code_to_inject or 0
      )
    )

    if not inject_opts.range then
      logger.warn(
        "patch",
        string.format(
          "inject has no range (strategy=%s) - inject may append or skip",
          tostring(patch.injection_strategy)
        )
      )
    end

    -- Use smart injection - handles imports automatically
    inject_result = inject_mod.inject(target_bufnr, code_to_inject, inject_opts)

    -- Log injection details
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      if inject_result.imports_added > 0 then
        logs_add({
          type = "info",
          message = string.format(
            "%s %d import(s), injected %d body line(s)",
            inject_result.imports_merged and "Merged" or "Added",
            inject_result.imports_added,
            inject_result.body_lines
          ),
        })
      else
        logs_add({
          type = "info",
          message = string.format("Injected %d line(s) of code", inject_result.body_lines),
        })
      end
    end)
  end)

  if not ok then
    flog.error("patch.apply", string.format("inject pcall FAILED: %s", tostring(err)))
    logger.error("patch", string.format("inject failed: %s", tostring(err)))
    M.mark_rejected(patch.id, err)
    return false, err
  end

  local body_lines = inject_result and inject_result.body_lines or "nil"
  logger.info("patch", string.format("inject done: body_lines=%s", tostring(body_lines)))

  M.mark_applied(patch.id)

  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "success",
      message = string.format("Patch %s applied successfully", patch.id),
      data = {
        target_path = patch.target_path,
        lines_added = #code_lines,
      },
    })
  end)

  -- Learn from successful code generation
  pcall(function()
    local brain = require("codetyper.core.memory")
    if not brain.is_initialized() then
      return
    end

    local intent_type = patch.intent and patch.intent.type or "unknown"
    local scope_type = patch.scope and patch.scope.type or "file"
    local scope_name = patch.scope and patch.scope.name or ""
    local filename = vim.fn.fnamemodify(patch.target_path or "", ":t")
    local lang = vim.fn.fnamemodify(patch.target_path or "", ":e")

    -- Extract meaningful patterns from the generated code
    local code = patch.generated_code or ""
    local code_lines = vim.split(code, "\n", { plain = true })
    local line_count = #code_lines

    -- Detect conventions used in the generated code
    local conventions = {}
    if code:match("pcall%(") then
      table.insert(conventions, "uses pcall for error safety")
    end
    if code:match("vim%.schedule%(") then
      table.insert(conventions, "defers to vim.schedule for async safety")
    end
    if code:match("local function") then
      table.insert(conventions, "prefers local functions")
    end
    if code:match("%-%-%-@") then
      table.insert(conventions, "includes LuaDoc annotations")
    end
    if code:match("if not .+ then%s+return") then
      table.insert(conventions, "uses early return guards")
    end
    if code:match("require%(") then
      table.insert(conventions, "uses lazy require")
    end

    -- Build a useful summary (not just "Code pattern: fix")
    local summary = string.format(
      "%s %s%s in %s (%d lines, %s)",
      intent_type,
      scope_type ~= "file" and (scope_type .. " ") or "",
      scope_name ~= "" and scope_name or filename,
      filename, line_count, lang
    )

    -- Build a useful detail (what was asked + what conventions were applied)
    local prompt_preview = (patch.prompt_content or ""):sub(1, 150):gsub("\n", " ")
    local conv_text = #conventions > 0
      and ("\nConventions: " .. table.concat(conventions, ", "))
      or ""
    local detail = string.format(
      "Prompt: %s\nStrategy: %s, %d lines injected%s",
      prompt_preview,
      patch.injection_strategy or "unknown",
      line_count,
      conv_text
    )

    brain.learn({
      type = "code_completion",
      file = patch.target_path,
      timestamp = os.time(),
      data = {
        intent = intent_type,
        summary = summary,
        detail = detail,
        code = code:sub(1, 300),
        language = lang,
        function_name = scope_name,
        conventions = conventions,
        confidence = patch.confidence or 0.5,
        line_count = line_count,
      },
    })
  end)

  return true, nil
end

--- Flush all pending patches that are safe to apply
---@return number applied_count
---@return number stale_count
---@return number deferred_count
function M.flush_pending()
  local applied = 0
  local stale = 0
  local deferred = 0

  for _, p in ipairs(patches) do
    if p.status == "pending" then
      local success, err = M.apply(p)
      if success then
        applied = applied + 1
      elseif err == "user_typing" then
        -- Keep pending, will retry later
        deferred = deferred + 1
      else
        stale = stale + 1
      end
    end
  end

  return applied, stale, deferred
end

--- Cancel all pending patches for a buffer
---@param bufnr number
---@return number cancelled_count
function M.cancel_for_buffer(bufnr)
  local cancelled = 0
  for _, patch in ipairs(patches) do
    if patch.status == "pending" and (patch.target_bufnr == bufnr or patch.original_snapshot.bufnr == bufnr) then
      patch.status = "cancelled"
      cancelled = cancelled + 1
    end
  end
  return cancelled
end

--- Cleanup old patches
---@param max_age number Max age in seconds (default: 300)
function M.cleanup(max_age)
  max_age = max_age or 300
  local now = os.time()
  local i = 1
  while i <= #patches do
    local patch = patches[i]
    if patch.status ~= "pending" and (now - patch.created_at) > max_age then
      table.remove(patches, i)
    else
      i = i + 1
    end
  end
end

--- Get statistics
---@return table
function M.stats()
  local stats = {
    total = #patches,
    pending = 0,
    applied = 0,
    stale = 0,
    rejected = 0,
    cancelled = 0,
  }
  for _, patch in ipairs(patches) do
    local s = patch.status
    if stats[s] then
      stats[s] = stats[s] + 1
    end
  end
  return stats
end

--- Clear all patches
function M.clear()
  patches = {}
end

--- Configure patch behavior
---@param opts table Configuration options
---   - use_conflict_mode: boolean Use conflict markers instead of direct apply
---   - auto_jump_to_conflict: boolean Auto-jump to first conflict after applying
function M.configure(opts)
  if opts.use_conflict_mode ~= nil then
    config.use_conflict_mode = opts.use_conflict_mode
  end
  if opts.auto_jump_to_conflict ~= nil then
    config.auto_jump_to_conflict = opts.auto_jump_to_conflict
  end
end

--- Get current configuration
---@return table
function M.get_config()
  return vim.deepcopy(config)
end

--- Check if conflict mode is enabled
---@return boolean
function M.is_conflict_mode()
  return config.use_conflict_mode
end

--- Apply a patch using conflict markers for interactive review
--- Instead of directly replacing code, inserts git-style conflict markers
---@param patch PatchCandidate
---@return boolean success
---@return string|nil error
function M.apply_with_conflict(patch)
  -- Check if safe to modify (not in insert mode)
  if not is_safe_to_modify() then
    return false, "user_typing"
  end

  -- Check staleness first
  local is_stale, stale_reason = M.is_stale(patch)
  if is_stale then
    M.mark_stale(patch.id, stale_reason)
    return false, "patch_stale: " .. (stale_reason or "unknown")
  end

  -- Ensure target buffer is valid
  local target_bufnr = patch.target_bufnr
  if target_bufnr == -1 or not vim.api.nvim_buf_is_valid(target_bufnr) then
    target_bufnr = vim.fn.bufadd(patch.target_path)
    if target_bufnr == 0 then
      M.mark_rejected(patch.id, "buffer_not_found")
      return false, "target buffer not found"
    end
    vim.fn.bufload(target_bufnr)
    patch.target_bufnr = target_bufnr
  end

  local conflict = get_conflict_module()
  local source_bufnr = patch.source_bufnr
  local is_inline_prompt = patch.is_inline_prompt or (source_bufnr == target_bufnr)

  -- For SEARCH/REPLACE blocks, convert each block to a conflict
  if patch.use_search_replace and patch.search_replace_blocks and #patch.search_replace_blocks > 0 then
    local search_replace = get_search_replace_module()
    local content = table.concat(vim.api.nvim_buf_get_lines(target_bufnr, 0, -1, false), "\n")
    local applied_count = 0

    -- Sort blocks by position (bottom to top) to maintain line numbers
    local sorted_blocks = {}
    for _, block in ipairs(patch.search_replace_blocks) do
      local match = search_replace.find_match(content, block.search)
      if match then
        block._match = match
        table.insert(sorted_blocks, block)
      end
    end
    table.sort(sorted_blocks, function(a, b)
      return (a._match and a._match.start_line or 0) > (b._match and b._match.start_line or 0)
    end)

    -- Apply each block as a conflict
    for _, block in ipairs(sorted_blocks) do
      local match = block._match
      if match then
        local new_lines = vim.split(block.replace, "\n", { plain = true })
        conflict.insert_conflict(target_bufnr, match.start_line, match.end_line, new_lines, "AI SUGGESTION")
        applied_count = applied_count + 1
        -- Re-read content for next match (line numbers changed)
        content = table.concat(vim.api.nvim_buf_get_lines(target_bufnr, 0, -1, false), "\n")
      end
    end

    if applied_count > 0 then
      -- Process conflicts (highlight, keymaps) and show menu
      conflict.process_and_show_menu(target_bufnr)

      M.mark_applied(patch.id)

      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "success",
          message = string.format("Created %d conflict(s) for review - use co/ct/cb/cn to resolve", applied_count),
        })
      end)

      return true, nil
    end
  end

  -- Fallback: Use injection range if available
  if patch.injection_range then
    local start_line = patch.injection_range.start_line
    local end_line = patch.injection_range.end_line
    local new_lines = vim.split(patch.generated_code, "\n", { plain = true })

    -- Insert conflict markers
    conflict.insert_conflict(target_bufnr, start_line, end_line, new_lines, "AI SUGGESTION")

    -- Process conflicts (highlight, keymaps) and show menu
    conflict.process_and_show_menu(target_bufnr)

    M.mark_applied(patch.id)

    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "success",
        message = "Created conflict for review - use co/ct/cb/cn to resolve",
      })
    end)

    return true, nil
  end

  -- No suitable range found, fall back to direct apply
  return M.apply(patch)
end

--- Smart apply - uses conflict mode if enabled, otherwise direct apply
---@param patch PatchCandidate
---@return boolean success
---@return string|nil error
function M.smart_apply(patch)
  if config.use_conflict_mode then
    return M.apply_with_conflict(patch)
  else
    return M.apply(patch)
  end
end

--- Flush all pending patches using smart apply
---@return number applied_count
---@return number stale_count
---@return number deferred_count
function M.flush_pending_smart()
  -- Collect pending patches and sort bottom-to-top (highest line first)
  -- so earlier injections don't shift later patches' line numbers
  local pending = {}
  for _, p in ipairs(patches) do
    if p.status == "pending" then
      table.insert(pending, p)
    end
  end
  if #pending == 0 then
    return 0, 0, 0
  end

  table.sort(pending, function(a, b)
    local a_line = a.injection_range and a.injection_range.start_line or 0
    local b_line = b.injection_range and b.injection_range.start_line or 0
    return a_line > b_line
  end)

  local applied = 0
  local stale = 0
  local deferred = 0

  for _, p in ipairs(pending) do
    logger.info("patch", string.format("flush trying: id=%s", p.id))
    local success, err = M.smart_apply(p)
    if success then
      applied = applied + 1
      logger.info("patch", string.format("flush result: id=%s success", p.id))
    elseif err == "user_typing" then
      deferred = deferred + 1
      logger.info("patch", string.format("flush result: id=%s deferred (user_typing)", p.id))
    else
      stale = stale + 1
      logger.info("patch", string.format("flush result: id=%s stale (%s)", p.id, tostring(err)))
    end
  end

  if applied > 0 then
    vim.notify(string.format("Code injected (%d patch%s applied)", applied, applied > 1 and "es" or ""), vim.log.levels.INFO)
  end
  if stale > 0 then
    vim.notify(string.format("%d patch%s failed to apply", stale, stale > 1 and "es" or ""), vim.log.levels.WARN)
  end

  return applied, stale, deferred
end

return M
