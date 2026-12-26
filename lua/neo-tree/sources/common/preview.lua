local utils = require("neo-tree.utils")
local highlights = require("neo-tree.ui.highlights")
local events = require("neo-tree.events")
local manager = require("neo-tree.sources.manager")
local log = require("neo-tree.log")
local renderer = require("neo-tree.ui.renderer")
local NuiPopup = require("nui.popup")
local content = require("neo-tree.sources.common.preview_content")
local api = vim.api

---@class neotree.Preview.Config
---@field use_float boolean?
---@field use_image_nvim boolean?
---@field use_snacks_image boolean?

---@class neotree.Preview.Event
---@field source string?
---@field event neotree.event.Handler

---@class neotree.Preview
---@field config neotree.Preview.Config?
---@field active boolean Whether the preview is active.
---@field winid integer The id of the window being used to preview.
---@field is_neo_tree_window boolean Whether the preview window belongs to neo-tree.
---@field bufnr number The buffer that is currently in the preview window.
---@field start_pos integer[]? An array-like table specifying the (0-indexed) starting position of the previewed text.
---@field end_pos integer[]? An array-like table specifying the (0-indexed) ending position of the preview text.
---@field truth table A table containing information to be restored when the preview ends.
---@field events neotree.Preview.Event[] A list of events the preview is subscribed to.
---@field owner integer
---@field owner_buf integer
---@field scratch? integer
---@field popup? NuiPopup
---@field group? integer
---@field request? table
---@field placement? snacks.image.Placement
---@field displayed? integer
local Preview = {}

---@type neotree.Preview?
local instance = nil

local neo_tree_preview_namespace = vim.api.nvim_create_namespace("neo_tree_preview")

---@param state neotree.State
local function create_floating_preview_window(state)
  local default_position = utils.resolve_config_option(state, "window.position", "left")
  state.current_position = state.current_position or default_position

  local title = state.config.title or "Neo-tree Preview"
  local winwidth = vim.api.nvim_win_get_width(state.winid)
  local winheight = vim.api.nvim_win_get_height(state.winid)
  local height = vim.o.lines - 4
  local width = 120
  local row, col = 0, 0

  if state.current_position == "left" then
    col = winwidth + 1
    width = math.min(vim.o.columns - col, 120)
  elseif state.current_position == "top" or state.current_position == "bottom" then
    height = height - winheight
    width = winwidth - 2
    if state.current_position == "top" then
      row = vim.api.nvim_win_get_height(state.winid) + 1
    end
  elseif state.current_position == "right" then
    width = math.min(vim.o.columns - winwidth - 4, 120)
    col = vim.o.columns - winwidth - width - 3
  elseif state.current_position == "float" then
    local pos = vim.api.nvim_win_get_position(state.winid)
    -- preview will be same height and top as tree
    row = pos[1]
    height = winheight

    -- tree and preview window will be side by side and centered in the editor
    width = math.min(vim.o.columns - winwidth - 4, 120)
    local total_width = winwidth + width + 4
    local margin = math.floor((vim.o.columns - total_width) / 2)
    col = margin + winwidth + 2

    -- move the tree window to make the combined layout centered
    local popup = renderer.get_nui_popup(state.winid)
    popup:update_layout({
      relative = "editor",
      position = {
        row = row,
        col = margin,
      },
    })
  else
    local cur_pos = state.current_position or "unknown"
    log.error('Preview cannot be used when position = "' .. cur_pos .. '"')
    return
  end

  if height < 5 or width < 5 then
    log.error(
      "Preview cannot be used without any space, please resize the neo-tree split to allow for at least 5 cells of free space."
    )
    return
  end
  local popups = require("neo-tree.ui.popups")
  local options = popups.popup_options(title, width, {
    ns_id = highlights.ns_id,
    size = { height = height, width = width },
    relative = "editor",
    position = {
      row = row,
      col = col,
    },
    win_options = {
      number = true,
      winhighlight = "Normal:"
        .. highlights.FLOAT_NORMAL
        .. ",FloatBorder:"
        .. highlights.FLOAT_BORDER,
    },
  })
  options.zindex = 40
  options.buf_options.filetype = "neo-tree-preview"
  options.buf_options.bufhidden = "hide"
  options.buf_options.undolevels = -1

  local win = NuiPopup(options)
  win:mount()
  return win
end

---Creates a new preview.
---@param state neotree.State The state of the source.
---@return neotree.Preview preview A new preview. A preview is a table consisting of the following keys:
--These keys should not be altered directly. Note that the keys `start_pos`, `end_pos` and `truth`
--may be inaccurate if `active` is false.
function Preview:new(state)
  local preview = {}
  preview.active = false
  preview.owner = state.winid
  preview.owner_buf = state.bufnr or api.nvim_win_get_buf(state.winid)
  preview.config = vim.deepcopy(state.config)
  setmetatable(preview, { __index = self })
  preview:findWindow(state)
  return preview
end

---Preview a buffer in the preview window and optionally reveal and highlight the previewed text.
---@param bufnr integer? The number of the buffer to be previewed.
---@param start_pos integer[]? The (0-indexed) starting position of the previewed text. May be absent.
---@param end_pos integer[]? The (0-indexed) ending position of the previewed text. May be absent
---@param path? string
function Preview:preview(bufnr, start_pos, end_pos, path)
  if self.is_neo_tree_window then
    log.warn("Could not find appropriate window for preview")
    return
  end
  self:activate()
  if not self.active then
    return
  end

  local pos = start_pos or end_pos
  local first = self:setBuffer(bufnr, path, pos and pos[1])
  if not first then
    return
  end
  local function relative(position)
    if position then
      return { position[1] - first, position[2] or 0 }
    end
  end
  self.start_pos = relative(start_pos)
  self.end_pos = relative(end_pos)
  self:reveal()
  self:highlight_preview_range()
end

function Preview:clearPlacement()
  if self.placement then
    self.placement:close()
    self.placement = nil
  end
end

-- The user may have replaced a preview with a different buffer or closed
-- the window altogether. Only restore a window we still control.
function Preview:ownsWindow()
  return renderer.is_window_valid(self.winid) and api.nvim_win_get_buf(self.winid) == self.displayed
end

function Preview:revert()
  self.active = false
  self.request = nil
  self:unsubscribe()
  self:clearPlacement()
  self:clearHighlight()
  if self.group then
    api.nvim_del_augroup_by_id(self.group)
    self.group = nil
  end
  if self.popup then
    if not self:ownsWindow() then
      self.popup.winid = nil
    end
    self.popup:unmount()
    self.popup = nil
  elseif self.truth then
    local original = self.truth.bufnr
    local valid = api.nvim_buf_is_valid(original)
    if renderer.is_window_valid(self.winid) then
      vim.w[self.winid].neo_tree_preview = 0
      if self:ownsWindow() and valid then
        api.nvim_win_set_buf(self.winid, original)
        vim.wo[self.winid].foldenable = self.truth.options.foldenable
        api.nvim_win_call(self.winid, function()
          vim.fn.winrestview(self.truth.view)
        end)
      end
    end
    if valid then
      vim.bo[original].bufhidden = self.truth.options.bufhidden
    end
    if self.scratch and api.nvim_buf_is_valid(self.scratch) then
      api.nvim_buf_delete(self.scratch, { force = true })
    end
  end
  self.winid = nil
end

---Subscribe to event and add it to the preview event list.
---@param source string? Name of the source to add the event to. Will use `events.subscribe` if nil.
---@param event neotree.event.Handler Event to subscribe to.
function Preview:subscribe(source, event)
  if source == nil then
    events.subscribe(event)
  else
    manager.subscribe(source, event)
  end
  self.events = self.events or {}
  table.insert(self.events, { source = source, event = event })
end

---Unsubscribe to all events in the preview event list.
function Preview:unsubscribe()
  if self.events == nil then
    return
  end
  for _, event in ipairs(self.events) do
    if event.source == nil then
      events.unsubscribe(event.event)
    else
      manager.unsubscribe(event.source, event.event)
    end
  end
  self.events = {}
end

---Finds the appropriate window and updates the preview accordingly.
---@param state neotree.State The state of the source.
function Preview:findWindow(state)
  if renderer.is_window_valid(self.winid) then
    return
  end
  if self.config.use_float then
    self.popup = create_floating_preview_window(state)
    if self.popup then
      self.winid = self.popup.winid
      self.scratch = self.popup.bufnr
    end
  else
    self.winid, self.is_neo_tree_window = utils.get_appropriate_window(state, true)
  end
end

-- WinClosed also runs for raw :close and tab teardown, when closing a
-- second window immediately may be forbidden. A later preview owns its own
-- callbacks, even if the tree and the selected file are unchanged.
function Preview:watch()
  local function dismiss()
    if instance == self then
      Preview.hide()
    end
  end
  self.group = api.nvim_create_augroup("NeoTreePreview" .. self.winid, { clear = true })
  api.nvim_create_autocmd("WinClosed", {
    group = self.group,
    pattern = { tostring(self.owner), tostring(self.winid) },
    callback = vim.schedule_wrap(dismiss),
  })
  api.nvim_create_autocmd("BufWinLeave", {
    group = self.group,
    buffer = self.owner_buf,
    callback = vim.schedule_wrap(dismiss),
  })
end

function Preview:activate()
  if self.active or not renderer.is_window_valid(self.winid) then
    return
  end
  self.bufnr = api.nvim_win_get_buf(self.winid)
  self.displayed = self.bufnr
  if self.config.use_float then
    vim.keymap.set("n", "<Esc>", Preview.hide, { buffer = self.bufnr })
  else
    self.truth = {
      bufnr = self.bufnr,
      view = api.nvim_win_call(self.winid, vim.fn.winsaveview),
      options = {
        bufhidden = vim.bo[self.bufnr].bufhidden,
        foldenable = vim.wo[self.winid].foldenable,
      },
    }
    vim.bo[self.bufnr].bufhidden = "hide"
    vim.wo[self.winid].foldenable = false
  end
  self.active = true
  vim.w[self.winid].neo_tree_preview = 1
  self:watch()
end

local image_nvim_url = "https://github.com/3rd/image.nvim"
---@param winid number
---@param bufnr number
---@return boolean hijacked Whether the buffer was successfully hijacked.
local function try_load_image_nvim_buf(winid, bufnr)
  -- notify only image.nvim to let it try and hijack
  local image_augroup = vim.api.nvim_create_augroup("image.nvim", { clear = false })
  if #vim.api.nvim_get_autocmds({ group = image_augroup }) == 0 then
    local image_available, image = pcall(require, "image")
    if not image_available then
      log.debug(
        "use_image_nvim was set but image.nvim was not found. Install from:",
        image_nvim_url
      )
      return false
    end
    log.warn("image.nvim was not setup. Calling require('image').setup().")
    image.setup()
  end

  vim.opt.eventignore:remove("BufWinEnter")
  local ok = pcall(vim.api.nvim_win_call, winid, function()
    vim.api.nvim_exec_autocmds("BufWinEnter", { group = image_augroup, buffer = bufnr })
  end)
  vim.opt.eventignore:append("BufWinEnter")
  if not ok then
    log.debug("image.nvim doesn't have any file patterns to hijack.")
    return false
  end
  if vim.bo[bufnr].filetype ~= "image_nvim" then
    return false
  end
  return true
end

-- Setup clears the event queues on reconfiguration. Reinstall the image
-- integrations and close handler together, after user handlers.
function Preview.setup()
  -- Removing a listener during its own callback skips later close handlers.
  -- Keep this one separate from the instance's cursor subscription.
  events.subscribe({
    event = events.NEO_TREE_WINDOW_BEFORE_CLOSE,
    handler = function(args)
      if instance and args.winid == instance.owner then
        Preview.hide()
      end
    end,
  })

  events.subscribe({
    event = events.NEO_TREE_PREVIEW_BEFORE_RENDER,
    ---@param args neotree.event.args.PREVIEW_BEFORE_RENDER
    handler = function(args)
      local preview = args.preview

      if not preview.config.use_snacks_image then
        return
      end
      -- check if snacks.image is available
      local snacks_image_ok, image = pcall(require, "snacks.image")
      if not snacks_image_ok then
        local snacks_nvim_url = "https://github.com/folke/snacks.nvim"
        log.debug(
          "use_snacks_image was set but snacks.nvim was not found. Install from:",
          snacks_nvim_url
        )
        return
      end
      local bufname = args.path
      -- try attaching it
      if image.supports(bufname) and preview.bufnr == preview.scratch then
        preview.placement = image.placement.new(preview.bufnr, bufname)
        vim.bo[preview.bufnr].modifiable = true
        return { handled = true } -- let snacks.image handle the rest
      end
    end,
  })
  events.subscribe({
    event = events.NEO_TREE_PREVIEW_BEFORE_RENDER,
    ---@param args neotree.event.args.PREVIEW_BEFORE_RENDER
    handler = function(args)
      local preview = args.preview
      if not preview.config.use_image_nvim or preview.bufnr ~= preview.scratch then
        return
      end
      -- Only materialize a named buffer for a matching image integration.
      -- Respect custom hijack patterns from an already configured image.nvim.
      local patterns = { "*.png", "*.jpg", "*.jpeg", "*.gif", "*.webp", "*.avif" }
      if vim.fn.exists("#image.nvim") == 1 then
        patterns = {}
        for _, autocmd in
          ipairs(api.nvim_get_autocmds({ group = "image.nvim", event = "BufWinEnter" }))
        do
          patterns[#patterns + 1] = autocmd.pattern
        end
      end
      for _, pattern in ipairs(patterns) do
        if vim.fn.match(args.path, vim.fn.glob2regpat(pattern)) >= 0 then
          local bufnr = args.bufnr
          if bufnr and try_load_image_nvim_buf(preview.winid, bufnr) then
            api.nvim_win_set_buf(preview.winid, bufnr)
            return { handled = try_load_image_nvim_buf(preview.winid, bufnr) }
          end
          return
        end
      end
    end,
  })
end

-- Existing extensions expect a real target number when reading args.bufnr.
-- A path-only subscriber should not create an unloaded buffer on every move.
local function render_event(preview, bufnr, path)
  ---@class neotree.event.args.PREVIEW_BEFORE_RENDER
  local args = { preview = preview, bufnr = bufnr, path = path }
  setmetatable(args, {
    __index = function(t, key)
      if key == "bufnr" and path ~= "" then
        local buf = vim.fn.bufadd(path)
        rawset(t, key, buf)
        return buf
      end
    end,
  })
  return events.fire_event(events.NEO_TREE_PREVIEW_BEFORE_RENDER, args)
end

local function highlight(buf, ft, size, lines)
  -- Keep the existing large-file and long-line parser guards.
  if not ft or ft == "" or not size or size > 1024 * 1024 or size > 1000 * #lines then
    return
  end
  local ok, lang = pcall(vim.treesitter.language.get_lang, ft)
  lang = ok and lang or ft
  if not pcall(vim.treesitter.start, buf, lang) then
    vim.bo[buf].syntax = ft
  end
end

function Preview:render(bufnr, path, row)
  local request = {}
  self.request = request
  self:clearHighlight()
  self:clearPlacement()
  -- In-window previews can show an already open file directly. Never let
  -- scratch writes or image placements touch the borrowed editor buffer.
  local direct = not self.config.use_float and bufnr and api.nvim_buf_is_loaded(bufnr)
  if not direct then
    if not self.scratch then
      self.scratch = api.nvim_create_buf(false, true)
      vim.bo[self.scratch].bufhidden = "hide"
      vim.bo[self.scratch].undolevels = -1
      vim.keymap.set("n", "<Esc>", Preview.hide, { buffer = self.scratch })
    end
    self.bufnr = self.scratch
    pcall(vim.treesitter.stop, self.bufnr)
    vim.bo[self.bufnr].syntax = ""
    vim.bo[self.bufnr].modifiable = true
    api.nvim_buf_set_lines(self.bufnr, 0, -1, false, {})
  else
    self.bufnr = bufnr
  end
  if self.displayed ~= self.bufnr then
    api.nvim_win_set_buf(self.winid, self.bufnr)
    self.displayed = self.bufnr
  end
  local result = render_event(self, bufnr, path)
  -- A handler may have synchronously switched targets or closed this tree.
  if self.request ~= request then
    return
  end
  if type(result) == "table" and result.handled then
    self.displayed = api.nvim_win_get_buf(self.winid)
    return
  end
  if not self:ownsWindow() then
    return
  end
  if direct then
    return 0
  end
  local lines, ft, first, size = content.read(bufnr, path, row)
  if self.request ~= request or not self:ownsWindow() then
    return
  end
  api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)
  api.nvim_win_set_cursor(self.winid, { 1, 0 })
  highlight(self.bufnr, ft, size, lines)
  if self.request == request then
    return first
  end
end

---Set the preview without executing BufEnter or BufWinEnter autocommands.
---@param bufnr? integer
---@param path? string
---@param row? integer
function Preview:setBuffer(bufnr, path, row)
  if bufnr and (bufnr <= 0 or not api.nvim_buf_is_valid(bufnr)) then
    bufnr = nil
  end
  path = bufnr and api.nvim_buf_get_name(bufnr) or path or ""
  local eventignore = vim.o.eventignore
  vim.opt.eventignore:append("BufEnter,BufWinEnter")
  local ok, first = pcall(self.render, self, bufnr, path, row)
  vim.o.eventignore = eventignore
  if not ok then
    error(first, 0)
  end
  return first
end

---Move the cursor to the previewed position and center the screen.
function Preview:reveal()
  local pos = self.start_pos or self.end_pos
  if not self.active or not self.winid or not pos then
    return
  end
  if pos[1] < 0 or pos[1] >= api.nvim_buf_line_count(self.bufnr) then
    return
  end
  vim.api.nvim_win_set_cursor(self.winid, { pos[1] + 1, pos[2] or 0 })
  vim.api.nvim_win_call(self.winid, function()
    vim.cmd("normal! zz")
  end)
end

---Highlight the previewed range
function Preview:highlight_preview_range()
  if not self.active or not self.bufnr then
    return
  end
  local start_pos, end_pos = self.start_pos, self.end_pos
  if not start_pos and not end_pos then
    return
  end

  if not start_pos then
    ---@cast end_pos table
    start_pos = end_pos
  elseif not end_pos then
    ---@cast start_pos table
    end_pos = start_pos
  end

  local start_line, end_line = start_pos[1], end_pos[1]
  if start_line < 0 or start_line >= api.nvim_buf_line_count(self.bufnr) then
    return
  end
  local start_col, end_col = start_pos[2], end_pos[2]
  vim.api.nvim_buf_set_extmark(self.bufnr, neo_tree_preview_namespace, start_line, start_col, {
    hl_group = highlights.PREVIEW,
    end_row = end_line,
    end_col = end_col,
    -- priority = priority,
    strict = false,
  })
end

---Clear the preview highlight in the buffer currently in the preview window.
function Preview:clearHighlight()
  if type(self.bufnr) == "number" and vim.api.nvim_buf_is_loaded(self.bufnr) then
    vim.api.nvim_buf_clear_namespace(self.bufnr, neo_tree_preview_namespace, 0, -1)
  end
end

local toggle_state = false

Preview.hide = function()
  toggle_state = false
  local old = instance
  instance = nil
  if old then
    old:revert()
  end
end

Preview.is_active = function()
  return instance and instance.active
end

---@param state neotree.State
Preview.show = function(state)
  local node = assert(state.tree:get_node())

  if instance and (instance.owner ~= state.winid or not instance:ownsWindow()) then
    Preview.hide()
  end
  instance = instance or Preview:new(state)
  local extra = node.extra or {}
  local path = node.path or (not extra.bufnr and node:get_id())
  local bufnr = extra.bufnr
  if not bufnr and path then
    local existing = vim.fn.bufnr(path)
    -- bufnr() also accepts patterns. Never preview another file's edits.
    if existing > 0 and api.nvim_buf_get_name(existing) == vim.fn.fnamemodify(path, ":p") then
      bufnr = existing
    end
  end
  instance:preview(bufnr, extra.position, extra.end_position, path)
end

---@param state neotree.State
Preview.toggle = function(state)
  if toggle_state and instance and instance.owner == state.winid then
    Preview.hide()
  else
    Preview.show(state)
    if instance and instance.active then
      toggle_state = true
    else
      Preview.hide()
      return
    end
    local winid = state.winid
    local current = instance
    local preview_event = {
      event = events.VIM_CURSOR_MOVED,
      handler = function()
        if current ~= instance then
          return
        end
        local did_enter_preview = vim.api.nvim_get_current_win() == current.winid
        if not toggle_state or (did_enter_preview and current.config.use_float) then
          return
        end
        if vim.api.nvim_get_current_win() == winid then
          log.debug("Cursor moved in tree window, updating preview")
          Preview.show(state)
        else
          log.debug("Neo-tree window lost focus, disposing preview")
          Preview.hide()
        end
      end,
      id = "preview-event",
    }
    instance:subscribe(nil, preview_event)
  end
end

Preview.focus = function()
  if Preview.is_active() then
    ---@cast instance table
    vim.fn.win_gotoid(instance.winid)
  end
end

local CTRL_E = utils.keycode("<c-e>")
local CTRL_Y = utils.keycode("<c-y>")
---@param state neotree.State
Preview.scroll = function(state)
  local direction = state.config.direction
  local input = direction < 0 and CTRL_E or CTRL_Y
  local count = math.abs(direction)

  if Preview:is_active() then
    ---@cast instance table
    vim.api.nvim_win_call(instance.winid, function()
      vim.cmd(("normal! %s%s"):format(count, input))
    end)
  else
    vim.api.nvim_win_call(state.winid, function()
      vim.api.nvim_feedkeys(state.fallback, "n", false)
    end)
  end
end

return Preview
