---@mod codetyper.agent.scheduler Event scheduler with completion-awareness
---@brief [[
--- Central orchestrator for the event-driven system.
--- Handles dispatch, escalation, and completion-safe injection.
---@brief ]]

local M = {}

local queue = require("codetyper.core.events.queue")
local patch = require("codetyper.core.diff.patch")
local extract_code = require("codetyper.core.llm.shared.extract_code")
local worker = require("codetyper.core.scheduler.worker")
local confidence_mod = require("codetyper.core.llm.confidence")
local context_modal_setup = require("codetyper.adapters.nvim.ui.context_modal.setup")
local context_modal_open = require("codetyper.adapters.nvim.ui.context_modal.open")
local logger = require("codetyper.support.logger")
local flog = require("codetyper.support.flog") -- TODO: remove after debugging

-- Setup context modal cleanup on exit
context_modal_setup()

--- Scheduler state
local state = require("codetyper.state.state")

--- Autocommand group for injection timing
local augroup = nil

--- Check if completion popup is visible
---@return boolean
function M.is_completion_visible()
  -- Check native popup menu
  if vim.fn.pumvisible() == 1 then
    return true
  end

  -- Check nvim-cmp
  local ok, cmp = pcall(require, "cmp")
  if ok and cmp.visible and cmp.visible() then
    return true
  end

  -- Check coq_nvim
  local coq_ok, coq = pcall(require, "coq")
  if coq_ok and coq and type(coq.visible) == "function" and coq.visible() then
    return true
  end

  return false
end

--- Check if we're in insert mode
---@return boolean
function M.is_insert_mode()
  local mode = vim.fn.mode()
  return mode == "i" or mode == "ic" or mode == "ix"
end

--- Check if we're in visual mode
---@return boolean
function M.is_visual_mode()
  local mode = vim.fn.mode()
  return mode == "v" or mode == "V" or mode == "\22"
end

--- Check if it's safe to inject code
---@return boolean
---@return string|nil reason if not safe
function M.is_safe_to_inject()
  if M.is_completion_visible() then
    return false, "completion_visible"
  end

  if M.is_insert_mode() then
    return false, "insert_mode"
  end

  if M.is_visual_mode() then
    return false, "visual_mode"
  end

  return true, nil
end

--- Get the provider for escalation. Escalation always happens away from
--- Ollama (e.g. after an Ollama failure/low confidence), so the target is
--- always Copilot — never re-select Ollama here even if it's still
--- configured, otherwise we'd loop back to the provider that just failed.
---@return string
local function get_remote_provider()
  return "copilot"
end

--- Get the primary provider to use (Copilot-first, auth-gated; Ollama only
--- when Copilot auth is invalid/unavailable). Delegates to the single
--- provider_resolver so this stays consistent with the selector and llm/init.
---@return string
local function get_primary_provider()
  local resolver = require("codetyper.core.llm.provider_resolver")
  return resolver.resolve_sync()
end

--- Resolve a queued event's provider while preserving an explicit choice.
---@param event PromptEvent
---@return string
function M.resolve_event_provider(event)
  if event and (event.provider or event.explicit_provider) then
    return event.provider or event.explicit_provider
  end

  local provider = (event and event.worker_type) or get_primary_provider()
  if event and not event.worker_type then
    local resolver = require("codetyper.core.llm.provider_resolver")
    if resolver.get_explicit_provider and resolver.get_explicit_provider() == provider then
      event.provider = provider
    end
  end
  return provider
end

---@param event PromptEvent
---@return boolean
local function has_explicit_provider(event)
  return event and (event.provider ~= nil or event.explicit_provider ~= nil) or false
end

--- Retry event with additional context
---@param original_event table Original prompt event
---@param additional_context string Additional context from user
local function retry_with_context(original_event, additional_context, attached_files)
  -- Create new prompt content combining original + additional
  local combined_prompt =
    string.format("%s\n\nAdditional context:\n%s", original_event.prompt_content, additional_context)

  -- Create a new event with the combined prompt
  local new_event = vim.deepcopy(original_event)
  new_event.id = nil -- Will be assigned a new ID
  new_event.prompt_content = combined_prompt
  new_event.attempt_count = 0
  new_event.status = nil
  -- Preserve any attached files provided by the context modal
  if attached_files and #attached_files > 0 then
    new_event.attached_files = attached_files
  end

  -- Log the retry
  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "info",
      message = string.format("Retrying with additional context (original: %s)", original_event.id),
    })
  end)

  -- Queue the new event
  queue.enqueue(new_event)
end

--- Try to parse requested file paths from an LLM response asking for more context
---@param response string
---@return string[] list of resolved full paths
local function parse_requested_files(response)
  if not response or response == "" then
    return {}
  end

  local cwd = vim.fn.getcwd()
  local results = {}
  local seen = {}

  -- Heuristics: capture backticked paths, lines starting with - or *, or raw paths with slashes and extension
  for path in response:gmatch("`([%w%._%-%/]+%.[%w_]+)`") do
    if not seen[path] then
      table.insert(results, path)
      seen[path] = true
    end
  end

  for path in response:gmatch("([%w%._%-%/]+%.[%w_]+)") do
    if not seen[path] then
      -- Filter out common English words that match the pattern
      if not path:match("^[Ii]$") and not path:match("^[Tt]his$") then
        table.insert(results, path)
        seen[path] = true
      end
    end
  end

  -- Also capture list items like '- src/foo.lua'
  for line in response:gmatch("[^\\n]+") do
    local m = line:match("^%s*[-*]%s*([%w%._%-%/]+%.[%w_]+)%s*$")
    if m and not seen[m] then
      table.insert(results, m)
      seen[m] = true
    end
  end

  -- Resolve each candidate to a full path by checking cwd and globbing
  local resolved = {}
  for _, p in ipairs(results) do
    local candidate = p
    local full = nil

    -- If absolute or already rooted
    if candidate:sub(1, 1) == "/" and vim.fn.filereadable(candidate) == 1 then
      full = candidate
    else
      -- Try relative to cwd
      local try1 = cwd .. "/" .. candidate
      if vim.fn.filereadable(try1) == 1 then
        full = try1
      else
        -- Try globbing for filename anywhere in project
        local basename = candidate
        -- If candidate contains slashes, try the tail
        local tail = candidate:match("[^/]+$") or candidate
        local matches = vim.fn.globpath(cwd, "**/" .. tail, false, true)
        if matches and #matches > 0 then
          full = matches[1]
        end
      end
    end

    if full and vim.fn.filereadable(full) == 1 then
      table.insert(resolved, full)
    end
  end

  return resolved
end

--- Process worker result and decide next action
---@param event table PromptEvent
---@param result table WorkerResult
local function handle_worker_result(event, result)
  flog.info("scheduler", string.format( -- TODO: remove after debugging
    ">>> handle_worker_result: event=%s success=%s needs_context=%s error=%s response_len=%d",
    event.id or "nil", tostring(result.success), tostring(result.needs_context or false),
    tostring(result.error or "nil"), result.response and #result.response or 0
  ))
  -- Clear 99-style inline "Thinking..." virtual text when worker finishes (any outcome)
  require("codetyper.core.thinking_placeholder").clear_inline(event.id)

  -- Check if LLM needs more context
  if result.needs_context then
    require("codetyper.core.thinking_placeholder").remove_on_failure(event.id)
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "info",
        message = string.format("Event %s: LLM needs more context, opening modal", event.id),
      })
    end)

    -- Try to auto-attach any files the LLM specifically requested in its response
    local requested = parse_requested_files(result.response or "")

    -- Detect suggested shell commands the LLM may want executed (e.g., "run ls -la", "please run git status")
    local function detect_suggested_commands(response)
      if not response then
        return {}
      end
      local cmds = {}
      -- capture backticked commands: `ls -la`
      for c in response:gmatch("`([^`]+)`") do
        if #c > 1 and not c:match("%-%-help") then
          table.insert(cmds, { label = c, cmd = c })
        end
      end
      -- capture phrases like: run ls -la or run `ls -la`
      for m in response:gmatch("[Rr]un%s+([%w%p%s%-_/]+)") do
        local cand = m:gsub("^%s+", ""):gsub("%s+$", "")
        if cand and #cand > 1 then
          -- ignore long sentences; keep first line or command-like substring
          local line = cand:match("[^\n]+") or cand
          line = line:gsub("and then.*", "")
          line = line:gsub("please.*", "")
          if not line:match("%a+%s+files") then
            table.insert(cmds, { label = line, cmd = line })
          end
        end
      end
      -- dedupe
      local seen = {}
      local out = {}
      for _, v in ipairs(cmds) do
        if v.cmd and not seen[v.cmd] then
          seen[v.cmd] = true
          table.insert(out, v)
        end
      end
      return out
    end

    local suggested_cmds = detect_suggested_commands(result.response or "")
    if suggested_cmds and #suggested_cmds > 0 then
      -- Open modal and show suggested commands for user approval
      context_modal_open(result.original_event or event, result.response or "", retry_with_context, suggested_cmds)
      queue.update_status(event.id, "needs_context", { response = result.response })
      return
    end
    if requested and #requested > 0 then
      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({ type = "info", message = string.format("Auto-attaching %d requested file(s)", #requested) })
      end)

      -- Build attached_files entries
      local attached = event.attached_files or {}
      for _, full in ipairs(requested) do
        local ok, content = pcall(function()
          return table.concat(vim.fn.readfile(full), "\n")
        end)
        if ok and content then
          table.insert(attached, {
            path = vim.fn.fnamemodify(full, ":~:."),
            full_path = full,
            content = content,
          })
        end
      end

      -- Retry automatically with same prompt but attached files
      local new_event = vim.deepcopy(result.original_event or event)
      new_event.id = nil
      new_event.attached_files = attached
      new_event.attempt_count = 0
      new_event.status = nil
      queue.enqueue(new_event)

      queue.update_status(event.id, "needs_context", { response = result.response })
      return
    end

    -- If no files parsed, open modal for manual context entry
    context_modal_open(result.original_event or event, result.response or "", retry_with_context)

    -- Mark original event as needing context (not failed)
    queue.update_status(event.id, "needs_context", { response = result.response })
    return
  end

  if not result.success then
    -- Remove in-buffer placeholder on failure (will be re-inserted if we escalate/retry)
    require("codetyper.core.thinking_placeholder").remove_on_failure(event.id)
    -- Failed - try escalation if this was ollama
    if result.worker_type == "ollama" and not has_explicit_provider(event) and event.attempt_count < 2 then
      pcall(function()
        local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
        logs_add({
          type = "info",
          message = string.format("Escalating event %s to remote provider (ollama failed)", event.id),
        })
      end)

      event.attempt_count = event.attempt_count + 1
      event.status = "pending"
      event.worker_type = get_remote_provider()
      return
    end

    -- Mark as failed
    queue.update_status(event.id, "failed", { error = result.error })
    return
  end

  -- Success - check confidence
  local needs_escalation = confidence_mod.needs_escalation(result.confidence, state.config.escalation_threshold)

  if needs_escalation and result.worker_type == "ollama" and not has_explicit_provider(event) and event.attempt_count < 2 then
    -- Low confidence from ollama - escalate to remote
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "info",
        message = string.format(
          "Escalating event %s to remote provider (confidence: %.2f < %.2f)",
          event.id,
          result.confidence,
          state.config.escalation_threshold
        ),
      })
    end)

    event.attempt_count = event.attempt_count + 1
    event.status = "pending"
    event.worker_type = get_remote_provider()
    return
  end

  -- If the LLM response is an explanation (thinking-only, no code),
  -- show it in the explain window instead of injecting as code
  if result.is_explanation then
    flog.info("scheduler", string.format("explanation response for event=%s, showing in explain window", event.id or "nil"))
    require("codetyper.core.thinking_placeholder").remove_on_failure(event.id)
    require("codetyper.core.thinking_placeholder").clear_inline(event.id)
    queue.complete(event.id)

    vim.schedule(function()
      local explain = require("codetyper.window.explain")
      local title = "Response"
      if event.prompt_content then
        title = event.prompt_content:sub(1, 60):gsub("\n", " ")
      end
      explain.show(title, result.response, "markdown", {
        target_path = event.target_path,
        prompt_content = event.prompt_content,
      })
    end)
    return
  end

  -- Native tool calls from structured API (streaming + native tool calling)
  -- Takes priority over text-based TOOL: parsing
  if result.tool_calls and #result.tool_calls > 0 then
    flog.info("scheduler", string.format(
      ">>> native tool_calls: event=%s count=%d text_len=%d",
      event.id or "nil", #result.tool_calls, #(result.response or "")
    ))
    require("codetyper.core.thinking_placeholder").clear_inline(event.id)

    -- Also parse FILE: ops from text (model may output both)
    local file_ops_handled = false
    pcall(function()
      local parse_agent = require("codetyper.core.agent.parse_response")
      local utils = require("codetyper.support.utils")
      local root = utils.get_project_root()
      local ops = parse_agent(result.response, root, event.target_path)
      if ops and #ops > 0 then
        -- The native loop owns FILE execution. Mark the response as handled
        -- here so the final text is not patched a second time, but do not
        -- execute these operations before loop.start_native parses them.
        file_ops_handled = true
      end
    end)

    -- Start native agent loop for tool execution
    local agent_loop = require("codetyper.core.agent.loop")
    agent_loop.start_native(event, result, function(final_ops, final_response)
      flog.info("scheduler", string.format("native agent loop complete: %d final ops", final_ops and #final_ops or 0))

      if final_response and #final_response > 10 and not file_ops_handled then
        -- Strip @thinking blocks before patching — the model may include
        -- reasoning in the final response that shouldn't be injected as code.
        local cleaned = final_response
        -- Strip @thinking...end thinking (closed)
        cleaned = cleaned:gsub("@thinking.-end thinking%s*\n?", "")
        -- Strip @thinking... (unclosed — entire prefix is thinking)
        if cleaned:match("^%s*@thinking") then
          cleaned = cleaned:gsub("^%s*@thinking.-\n", "")
        end
        cleaned = extract_code(cleaned)
        if #cleaned < 5 then cleaned = final_response end
        local p = patch.create_from_event(event, cleaned, result.confidence)
        patch.queue_patch(p)
        vim.defer_fn(function()
          M.schedule_patch_flush()
        end, state.config.apply_delay_ms or 500)
      end
    end)

    queue.complete(event.id)
    return
  end

  -- Good enough or final attempt - check for agent operations first
  flog.info("scheduler", string.format( -- TODO: remove after debugging
    ">>> creating patch: event=%s confidence=%.2f response_len=%d",
    event.id or "nil", result.confidence or 0, result.response and #result.response or 0
  ))
  flog.debug("scheduler", "response_preview: " .. (result.response and result.response:sub(1, 300):gsub("\n", "\\n") or "nil")) -- TODO: remove after debugging

  -- Check if response contains agent-style operations (FILE: or TOOL: markers)
  -- Only use agent executor for transform prompts (intent_override present).
  -- Tag-originated prompts (no intent_override) go through normal patch pipeline
  -- so the tag region gets replaced correctly.
  local agent_handled = false
  local is_transform_prompt = event.intent_override ~= nil
  pcall(function()
    local parse_agent = require("codetyper.core.agent.parse_response")
    local utils = require("codetyper.support.utils")
    local root = utils.get_project_root()

    local ops, is_agent, tool_calls = parse_agent(result.response, root, event.target_path)
    if is_agent and (is_transform_prompt or #tool_calls > 0) then
      flog.info("scheduler", string.format("agent response: %d file ops, %d tool calls, transform=%s", #ops, #tool_calls, tostring(is_transform_prompt))) -- TODO: remove after debugging
      require("codetyper.core.thinking_placeholder").clear_inline(event.id)

      if #tool_calls > 0 then
        -- Has tool calls — start the agent loop
        local agent_loop = require("codetyper.core.agent.loop")
        agent_loop.start(event, result.response, "", function(final_ops, final_response)
          flog.info("scheduler", string.format("agent loop complete: %d final ops", #final_ops)) -- TODO: remove after debugging

          if #final_ops == 0 and final_response and #final_response > 0 then
            local clean_final = final_response:gsub("TOOL:%w+[^\n]*\n?", "")
            clean_final = clean_final:gsub("FILE:%w+[^\n]*\n", "")
            clean_final = clean_final:gsub("<<<<<<< SEARCH.->>>>>>> REPLACE\n?", "")
            if #clean_final > 10 then
              flog.info("scheduler", "routing final response to patch flow") -- TODO: remove after debugging
              local p = patch.create_from_event(event, clean_final, result.confidence)
              patch.queue_patch(p)
              vim.defer_fn(function()
                M.schedule_patch_flush()
              end, state.config.apply_delay_ms or 500)
            end
          end
        end)
      elseif is_transform_prompt then
        -- Only FILE: ops from transform prompt — execute via agent
        local executor = require("codetyper.core.agent.executor")
        executor.execute(ops)
      end

      queue.complete(event.id)
      agent_handled = true

    elseif is_agent and not is_transform_prompt then
      -- Tag prompt got FILE: markers — strip them and extract just the code
      -- so the normal patch pipeline replaces the tag region correctly
      flog.info("scheduler", "tag prompt got FILE: response, stripping markers for patch flow") -- TODO: remove after debugging
      local clean = result.response
      clean = clean:gsub("@thinking.-end thinking\n?", "")

      -- Extract code from FILE:MODIFY REPLACE block
      local replace_code = clean:match("=======\n(.-)\n>>>>>>> REPLACE")
      -- Or from FILE:CREATE content
      if not replace_code then
        replace_code = clean:match("FILE:CREATE[^\n]*\n```[^\n]*\n(.-)\n```")
      end
      if not replace_code then
        replace_code = clean:match("FILE:CREATE[^\n]*\n(.-)\nFILE:")
      end
      if replace_code and #replace_code > 0 then
        result.response = replace_code
        flog.info("scheduler", "extracted code from agent markers: " .. #replace_code .. " chars") -- TODO: remove after debugging
      end
      -- Fall through to normal patch flow below
    end
  end)

  if agent_handled then
    return
  end

  pcall(function()
    local tp = require("codetyper.core.thinking_placeholder")
    tp.update_inline_status(event.id, "Generating patch...")
    local thinking_update_stage = require("codetyper.adapters.nvim.ui.thinking.update_stage")
    thinking_update_stage("Generating patch...")
  end)

  local p = patch.create_from_event(event, result.response, result.confidence)
  flog.info("scheduler", string.format( -- TODO: remove after debugging
    "patch created: id=%s strategy=%s range=%s",
    p.id or "nil", p.injection_strategy or "nil",
    p.injection_range and (p.injection_range.start_line .. "-" .. p.injection_range.end_line) or "nil"
  ))
  patch.queue_patch(p)

  queue.complete(event.id)

  -- Schedule patch application after delay (gives user time to review/cancel)
  local delay = state.config.apply_delay_ms or 5000
  pcall(function()
    local tp = require("codetyper.core.thinking_placeholder")
    tp.update_inline_status(event.id, "Applying code...")
    local thinking_update_stage = require("codetyper.adapters.nvim.ui.thinking.update_stage")
    thinking_update_stage("Applying code...")
  end)

  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "info",
      message = string.format("Code ready. Applying in %.1f seconds...", delay / 1000),
    })
  end)

  vim.defer_fn(function()
    M.schedule_patch_flush()
  end, delay)
end

--- Dispatch next event from queue
local function dispatch_next()
  if state.paused then
    return
  end

  -- Check concurrent limit
  if worker.active_count() >= state.config.max_concurrent then
    return
  end

  -- Get next pending event
  local event = queue.dequeue()
  if not event then
    return
  end

  flog.info("scheduler", string.format( -- TODO: remove after debugging
    ">>> dispatch_next: event=%s intent=%s target=%s",
    event.id or "nil", event.intent and event.intent.type or "nil", event.target_path or "nil"
  ))

  -- Check for precedence conflicts (multiple tags in same scope)
  local should_skip, skip_reason = queue.check_precedence(event)
  if should_skip then
    pcall(function()
      local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
      logs_add({
        type = "warning",
        message = string.format("Event %s skipped: %s", event.id, skip_reason or "conflict"),
      })
    end)
    queue.cancel(event.id)
    -- Try next event
    return dispatch_next()
  end

  -- Determine which provider to use
  local provider = M.resolve_event_provider(event)

  -- Log dispatch with intent/scope info
  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    local intent_info = event.intent and event.intent.type or "unknown"
    local scope_info = event.scope
        and event.scope.type ~= "file"
        and string.format("%s:%s", event.scope.type, event.scope.name or "anon")
      or "file"
    logs_add({
      type = "info",
      message = string.format(
        "Dispatching %s [intent: %s, scope: %s, provider: %s]",
        event.id,
        intent_info,
        scope_info,
        provider
      ),
    })
  end)

  -- Show thinking indicator: top-right window (always) + in-buffer or 99-style inline
  local thinking_ensure_shown = require("codetyper.adapters.nvim.ui.thinking.ensure_shown")
  thinking_ensure_shown()

  local is_inline = event.target_path
    and not event.target_path:match("%.codetyper%.")
    and (event.bufnr == vim.fn.bufnr(event.target_path))
  local thinking_placeholder = require("codetyper.core.thinking_placeholder")
  if is_inline then
    -- 99-style: virtual text "⠋ Thinking..." at selection (no buffer change, SEARCH/REPLACE safe)
    thinking_placeholder.start_inline(event)
  else
    thinking_placeholder.insert(event)
  end

  -- Create worker
  local event_id = event.id
  worker.create(event, provider, function(result)
    vim.schedule(function()
      -- Guard: if event was already completed/cancelled between callback and schedule, skip
      local queued_event = queue.get(event_id)
      local current_status = queued_event and queued_event.status
      if current_status == "completed" or current_status == "failed" or current_status == "cancelled" then
        flog.info("scheduler", string.format("skipping stale callback for event=%s (status=%s)", event_id or "nil", current_status or "nil"))
        return
      end
      handle_worker_result(event, result)
    end)
  end)
end

--- Track flush retry state (single timer, bounded retries)
local flush_timer = nil
local flush_retries = 0
local MAX_FLUSH_RETRIES = 60 -- At ~500ms delay = 30s max wait

--- Schedule patch flush after delay (completion safety)
--- Uses a single timer with bounded retries instead of recursive calls.
function M.schedule_patch_flush()
  -- Cancel any existing flush timer to avoid stacking
  if flush_timer then
    pcall(function() flush_timer:stop() end)
    flush_timer = nil
  end

  local delay = (state.config and state.config.completion_delay_ms) or 500

  flush_timer = vim.defer_fn(function()
    flush_timer = nil

    -- Check if there are any pending patches
    local pending = patch.get_pending()
    if #pending == 0 then
      flush_retries = 0
      return
    end

    local safe, reason = M.is_safe_to_inject()
    if safe then
      flush_retries = 0
      local applied, stale = patch.flush_pending_smart()
      if applied > 0 or stale > 0 then
        logger.info("scheduler", string.format("Patches flushed: %d applied, %d stale", applied, stale))
      end
    else
      flush_retries = flush_retries + 1
      if flush_retries > MAX_FLUSH_RETRIES then
        flush_retries = 0
        logger.warn("scheduler", "Patch flush gave up after max retries")
        return
      end
      -- Notify user once when we start waiting
      if flush_retries == 1 then
        local utils = require("codetyper.support.utils")
        if reason == "visual_mode" then
          utils.notify("Queue waiting: exit Visual mode to inject code", vim.log.levels.INFO)
        elseif reason == "insert_mode" then
          utils.notify("Queue waiting: exit Insert mode to inject code", vim.log.levels.INFO)
        end
      end
      -- Retry (non-recursive: just schedule a new single timer)
      M.schedule_patch_flush()
    end
  end, delay)
end

--- Tick counter for deterministic cleanup scheduling
local tick_count = 0
local CLEANUP_EVERY_N_TICKS = 100 -- At 100ms poll_interval = every 10s

--- Main scheduler loop
local function scheduler_loop()
  if not state.running then
    return
  end

  dispatch_next()

  -- Cleanup old items every CLEANUP_EVERY_N_TICKS ticks
  tick_count = tick_count + 1
  if tick_count >= CLEANUP_EVERY_N_TICKS then
    tick_count = 0
    queue.cleanup(300)
    patch.cleanup(300)
  end

  -- Schedule next tick
  state.timer = vim.defer_fn(scheduler_loop, state.poll_interval)
end

--- Setup autocommands for injection timing
local function setup_autocmds()
  if augroup then
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
  end

  augroup = vim.api.nvim_create_augroup("CodetypeScheduler", { clear = true })

  -- Flush patches when leaving insert mode
  vim.api.nvim_create_autocmd("InsertLeave", {
    group = augroup,
    callback = function()
      vim.defer_fn(function()
        if not M.is_completion_visible() then
          patch.flush_pending_smart()
        end
      end, state.config.completion_delay_ms)
    end,
    desc = "Flush pending patches on InsertLeave",
  })

  -- Flush patches when leaving visual mode
  vim.api.nvim_create_autocmd("ModeChanged", {
    group = augroup,
    pattern = "[vV\x16]*:*", -- visual mode to any other mode
    callback = function()
      vim.defer_fn(function()
        if not M.is_insert_mode() and not M.is_completion_visible() then
          patch.flush_pending_smart()
        end
      end, state.config.completion_delay_ms)
    end,
    desc = "Flush pending patches on VisualLeave",
  })

  -- Flush patches on cursor hold
  vim.api.nvim_create_autocmd("CursorHold", {
    group = augroup,
    callback = function()
      if not M.is_insert_mode() and not M.is_completion_visible() then
        patch.flush_pending_smart()
      end
    end,
    desc = "Flush pending patches on CursorHold",
  })

  -- Cancel patches when buffer changes significantly
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = augroup,
    callback = function(ev)
      -- Mark relevant patches as potentially stale
      -- They'll be checked on next flush attempt
    end,
    desc = "Check patch staleness on save",
  })

  -- Cleanup when buffer is deleted
  vim.api.nvim_create_autocmd("BufDelete", {
    group = augroup,
    callback = function(ev)
      queue.cancel_for_buffer(ev.buf)
      patch.cancel_for_buffer(ev.buf)
      worker.cancel_for_event(ev.buf)
    end,
    desc = "Cleanup on buffer delete",
  })

  -- Stop scheduler when exiting Neovim
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
      M.stop()
    end,
    desc = "Stop scheduler before exiting Neovim",
  })
end

--- Start the scheduler
---@param config table|nil Configuration overrides
function M.start(config)
  if state.running then
    return
  end

  -- Merge config
  if config then
    for k, v in pairs(config) do
      state.config[k] = v
    end
  end

  -- Load config from codetyper if available
  pcall(function()
    local codetyper = require("codetyper")
    local ct_config = codetyper.get_config()
    if ct_config and ct_config.scheduler then
      for k, v in pairs(ct_config.scheduler) do
        state.config[k] = v
      end
    end
  end)

  if not state.config.enabled then
    return
  end

  state.running = true
  state.paused = false

  -- Setup autocmds
  setup_autocmds()

  -- Add queue listener
  queue.add_listener(function(event_type, event, queue_size)
    if event_type == "enqueue" and not state.paused then
      -- New event - try to dispatch immediately
      vim.schedule(dispatch_next)
    end
  end)

  -- Start main loop
  scheduler_loop()

  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "info",
      message = "Scheduler started",
      data = {
        ollama_scout = state.config.ollama_scout,
        escalation_threshold = state.config.escalation_threshold,
        max_concurrent = state.config.max_concurrent,
      },
    })
  end)
end

--- Stop the scheduler
function M.stop()
  state.running = false

  if state.timer then
    pcall(function()
      if type(state.timer) == "userdata" and state.timer.stop then
        state.timer:stop()
      end
    end)
    state.timer = nil
  end

  if augroup then
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
    augroup = nil
  end

  pcall(function()
    local logs_add = require("codetyper.adapters.nvim.ui.logs.add")
    logs_add({
      type = "info",
      message = "Scheduler stopped",
    })
  end)
end

--- Pause the scheduler (don't process new events)
function M.pause()
  state.paused = true
end

--- Resume the scheduler
function M.resume()
  state.paused = false
  vim.schedule(dispatch_next)
end

--- Check if scheduler is running
---@return boolean
function M.is_running()
  return state.running
end

--- Check if scheduler is paused
---@return boolean
function M.is_paused()
  return state.paused
end

--- Get scheduler status
---@return table
function M.status()
  return {
    running = state.running,
    paused = state.paused,
    queue_stats = queue.stats(),
    patch_stats = patch.stats(),
    active_workers = worker.active_count(),
    config = vim.deepcopy(state.config),
  }
end

--- Manually trigger dispatch
function M.dispatch()
  if state.running and not state.paused then
    dispatch_next()
  end
end

--- Force flush all pending patches (ignores completion check)
function M.force_flush()
  return patch.flush_pending_smart()
end

--- Update configuration
---@param config table
function M.configure(config)
  for k, v in pairs(config) do
    state.config[k] = v
  end
end

--- Queue a prompt for processing
--- This is a convenience function that creates a proper PromptEvent and enqueues it
---@param opts table Prompt options
---   - bufnr: number Source buffer number
---   - filepath: string Source file path
---   - target_path: string Target file for injection (can be same as filepath)
---   - prompt_content: string The cleaned prompt text
---   - range: {start_line: number, end_line: number} Line range of prompt tag
---   - source: string|nil Source identifier (e.g., "transform_command", "autocmd")
---   - priority: number|nil Priority (1=high, 2=normal, 3=low) default 2
---@return table The enqueued event
function M.queue_prompt(opts)
  -- Build the PromptEvent structure
  local event = {
    bufnr = opts.bufnr,
    filepath = opts.filepath,
    target_path = opts.target_path or opts.filepath,
    prompt_content = opts.prompt_content,
    range = opts.range,
    priority = opts.priority or 2,
    source = opts.source or "manual",
    -- Capture buffer state for staleness detection
    changedtick = vim.api.nvim_buf_get_changedtick(opts.bufnr),
  }

  -- Enqueue through the queue module
  return queue.enqueue(event)
end

return M
