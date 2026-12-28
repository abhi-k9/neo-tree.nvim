---Sync each source through a JSON file shared by Neovim instances.
local Backend = require("neo-tree.clipboard.sync.base")
local log = require("neo-tree.log").new("clipboard")
local uv = vim.uv or vim.loop
local utils = require("neo-tree.utils")

---@class neotree.clipboard.FileBackend.Opts
---@field dir? string

local clipboard_states_dir = vim.fn.stdpath("state") .. "/neo-tree.nvim/clipboards"

---@class (exact) neotree.clipboard.FileBackend.FileFormat
---@field state_name string
---@field contents neotree.clipboard.Contents

---@class neotree.clipboard.FileBackend : neotree.clipboard.Backend
---@field dir string
---@field handles table<string, uv.uv_fs_event_t?>
---@field stats table<string, uv.fs_stat.result?>
local UniversalBackend = Backend:new()

---@param opts neotree.clipboard.FileBackend.Opts?
---@return neotree.clipboard.FileBackend
function UniversalBackend:new(opts)
  self.__index = self
  return setmetatable({
    dir = opts and opts.dir or clipboard_states_dir,
    handles = {},
    stats = {},
  }, self)
end

function UniversalBackend:get_filename(state)
  return utils.path_join(self.dir, state.name .. ".json")
end

function UniversalBackend:dispose()
  for filename, handle in pairs(self.handles) do
    self.handles[filename] = nil
    if not handle:is_closing() then
      handle:close()
    end
  end
end

local function same_file(a, b)
  return a
    and b
    and a.dev == b.dev
    and a.ino == b.ino
    and a.size == b.size
    and a.mtime.sec == b.mtime.sec
    and a.mtime.nsec == b.mtime.nsec
end

---@param filename string
function UniversalBackend:_watch_file(filename)
  local handle = uv.new_fs_event()
  if not handle then
    log.warn("Could not watch shared clipboard on file events")
    return
  end

  -- A successful save replaces the inode. Watch its parent so the second
  -- and subsequent saves from another editor are visible as well.
  local started, start_err = handle:start(self.dir, {}, function(err)
    if self.handles[filename] ~= handle then
      return
    end
    if err then
      self.handles[filename] = nil
      handle:close()
      log.error("Clipboard watcher stopped:", err)
      return
    end

    local stat = uv.fs_lstat(filename)
    if not stat or stat.type ~= "file" or same_file(stat, self.stats[filename]) then
      return
    end
    self.stats[filename] = stat
    require("neo-tree.clipboard").update_states()
  end)
  if not started then
    handle:close()
    log.warn("Could not watch shared clipboard:", start_err)
    return
  end
  self.handles[filename] = handle
end

-- The filename is a single source name below the configured state directory.
local function prepare(backend, state)
  if state.name:find("[/\\%z]") then
    return nil, "Invalid clipboard source name"
  end
  local ok, made = pcall(vim.fn.mkdir, backend.dir, "p", 448)
  if not ok or made == 0 then
    return nil, "Could not prepare clipboard directory: " .. backend.dir
  end
  local filename = backend:get_filename(state)
  local stat, stat_err, code = uv.fs_lstat(filename)
  if not stat and code ~= "ENOENT" then
    return nil, stat_err
  end
  if stat and stat.type ~= "file" then
    return nil, "Expected a regular clipboard file: " .. filename
  end
  return filename, nil, stat
end

function UniversalBackend:save(state)
  local filename, err = prepare(self, state)
  if not filename then
    return false, err
  end
  local ok, str = pcall(vim.json.encode, { state_name = state.name, contents = state.clipboard })
  if not ok then
    return false, "Couldn't encode clipboard into json: " .. str
  end

  local fd, temp = uv.fs_mkstemp(filename .. ".XXXXXX")
  if not fd then
    return false, temp
  end
  local written, write_err = uv.fs_write(fd, str, 0)
  local stat = uv.fs_fstat(fd)
  local closed, close_err = uv.fs_close(fd)
  if written ~= #str or not closed then
    uv.fs_unlink(temp)
    return false, write_err or close_err or "Incomplete clipboard write"
  end
  local published, rename_err = uv.fs_rename(temp, filename)
  if not published then
    uv.fs_unlink(temp)
    return false, rename_err
  end
  self.stats[filename] = stat
  return true
end

local function valid_clipboard(saved, source)
  if type(saved) ~= "table" or saved.state_name ~= source or type(saved.contents) ~= "table" then
    return false
  end
  for id, item in pairs(saved.contents) do
    if type(item) ~= "table" or (item.action ~= "copy" and item.action ~= "cut") then
      return false
    end
    local node = item.node
    if
      type(node) ~= "table"
      or node.id ~= id
      or type(node.name) ~= "string"
      or (node.path ~= nil and type(node.path) ~= "string")
    then
      return false
    end
  end
  return true
end

function UniversalBackend:load(state)
  local filename, err, stat = prepare(self, state)
  if not filename then
    return nil, err
  end
  if not self.handles[filename] then
    self:_watch_file(filename)
  end
  if not stat then
    -- A peer may have published while the watcher was starting.
    stat = uv.fs_lstat(filename)
    if not stat or stat.type ~= "file" then
      return nil
    end
  end
  local file, open_err = io.open(filename, "r")
  if not file then
    return nil, filename .. " could not be opened: " .. open_err
  end
  local content, read_err = file:read("*a")
  file:close()
  if not content then
    return nil, read_err
  end
  self.stats[filename] = stat
  if vim.trim(content) == "" then
    return nil
  end

  local decoded, saved = pcall(vim.json.decode, content)
  if decoded and valid_clipboard(saved, state.name) then
    return saved.contents
  end
  if
    require("neo-tree.ui.inputs").confirm(
      "Neo-tree universal clipboard file for "
        .. state.name
        .. " seems invalid, clear out clipboard?"
    )
  then
    -- Another editor may have repaired it while the confirmation was open.
    if not same_file(stat, uv.fs_lstat(filename)) then
      return nil, "Clipboard changed while awaiting confirmation"
    end
    local empty = vim.tbl_extend("force", state, { clipboard = {} })
    local ok, save_err = self:save(empty)
    if not ok then
      return nil, save_err
    end
    return {}
  end
  return nil, "Could not parse a valid clipboard from clipboard file"
end

return UniversalBackend
