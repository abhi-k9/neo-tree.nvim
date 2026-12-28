-- https://specifications.freedesktop.org/trash/latest/
local uv = vim.uv or vim.loop
local log = require("neo-tree.log")
local utils = require("neo-tree.utils")
local xdg = require("neo-tree.utils.xdg")
-- Neovim 0.13 shortened the names in vim.uri.
local uri = require("vim.uri")
local encode = uri.encode or uri.uri_encode
local decode = uri.decode or uri.uri_decode

local M = {}
---@param path string
---@return boolean
local function dir_is_writable(path)
  local stat = uv.fs_stat(path)
  return stat and stat.type == "directory" and uv.fs_access(path, "w") or false
end

---@param path string
---@param opts { recursive: boolean?, remove: boolean?, mode: number? }?
---@return boolean success
---@return string? err
local function mkdir(path, opts)
  opts = opts or {}
  local stat = uv.fs_stat(path)
  if stat then
    if stat.type ~= "directory" then
      return false, path .. " exists and is not a directory"
    end
    return true
  end
  local parent_path = utils.split_path(path)
  if not parent_path then
    return false, "could not determine parent of " .. path
  end
  local parent_stat = uv.fs_stat(parent_path)
  if not parent_stat then
    if opts.recursive then
      mkdir(parent_path, opts)
    else
      return false, "parent dir of " .. path .. " does not exist"
    end
  end
  local res, err = uv.fs_mkdir(path, opts.mode or tonumber("755", 8))
  res = res or false
  return res, err
end

---@param path string
---@return boolean is_writeable_dir
local function ensure_writable_dir(path)
  if dir_is_writable(path) then
    return true
  end
  if not mkdir(path, { recursive = true }) then
    return false
  end
  return dir_is_writable(path)
end

---@param path string
---@return number? dev
local function get_dev(path)
  local stat = uv.fs_lstat(path)
  return stat and stat.dev
end

---@param trashed_filepath string
---@param trash_info_dir string
---@return string? restored_to
---@return string? err
local function restore(trashed_filepath, trash_info_dir)
  local _, filename = utils.split_path(trashed_filepath)
  local info_file_path = utils.path_join(trash_info_dir, filename .. ".trashinfo")

  if not uv.fs_lstat(info_file_path) then
    return nil,
      "XDG trashinfo doesn't exist at " .. info_file_path .. ", cannot determine original path"
  end

  local file, err = io.open(info_file_path, "r")
  if not file then
    return nil, err
  end
  local original_path
  for line in file:lines() do
    local encoded_path = line:match("^Path=([^\n]+)")
    if encoded_path then
      original_path = decode(encoded_path)
      break
    end
  end
  file:close()
  if not original_path then
    return nil, ("Cannot determine original path of `%s`"):format(trashed_filepath)
  end
  if uv.fs_lstat(original_path) then
    local prompt = ("File exists at `%s`'s original path. Overwrite it with the old file from the trash?"):format(
      trashed_filepath
    )
    local choices = {
      "&Yes",
      "&No (default)",
    }
    if vim.fn.confirm(prompt, table.concat(choices, "\n"), 2, "Warning") ~= 1 then
      return nil
    end
  end
  local renamed, move_err = uv.fs_rename(trashed_filepath, original_path)

  if not renamed then
    return nil,
      "Failed to restore " .. trashed_filepath .. " from trash: " .. (move_err or "unknown error")
  end

  os.remove(info_file_path)
  return original_path
end

---@return string trash_dir
---@return string trash_files_dir
---@return string trash_info_dir
M.calculate_trash_paths = function()
  local trash_dir = utils.path_join(xdg.data_home, "Trash")
  return trash_dir, utils.path_join(trash_dir, "files"), utils.path_join(trash_dir, "info")
end

---@type neotree.trash.RestoreFunctionGenerator
M.generate_restorer = function(paths_in_trash)
  local trash_dir, trash_files_dir, trash_info_dir = M.calculate_trash_paths()
  local setup = ensure_writable_dir(trash_dir)
    and ensure_writable_dir(trash_files_dir)
    and ensure_writable_dir(trash_info_dir)

  if not setup then
    return nil
  end
  return function()
    local restored = {}
    for _, filepath in ipairs(paths_in_trash) do
      local restored_filepath, err = restore(filepath, trash_info_dir)
      if restored_filepath then
        restored[#restored + 1] = restored_filepath
      elseif err then
        log.warn(err)
      end
    end

    if #restored == #paths_in_trash then
      if #restored == 1 then
        log.at.info.format("Restored %s from trash", restored[1])
      else
        log.at.info.format("Restored %s files from trash", #restored)
      end
    elseif #restored < #paths_in_trash then
      log.at.info.format("Restored %s/%s files from trash", #restored, #paths_in_trash)
    end
    return #restored == #paths_in_trash
  end
end

---@param path string
---@param trash_files_dir string
---@param trash_info_dir string
---@nodiscard
---@return string? path_in_trash
---@return string? err
local trash_file = function(path, trash_files_dir, trash_info_dir)
  local _, filename = utils.split_path(path)
  assert(filename, "Could not determine filename for " .. path)

  local record = ("[Trash Info]\nPath=%s\nDeletionDate=%s\n"):format(
    encode(path, "rfc2396"),
    os.date("%Y-%m-%dT%H:%M:%S")
  )
  -- The info file reserves a name across processes. Respect unfinished
  -- moves and orphaned payloads, even when only one half exists.
  local stem = vim.fn.fnamemodify(filename, ":t:r")
  local suffix = filename:sub(#stem + 1)
  local counter = 0
  local path_in_trash, info_file_path
  while true do
    local name = counter == 0 and filename or ("%s[%d]%s"):format(stem, counter, suffix)
    path_in_trash = utils.path_join(trash_files_dir, name)
    info_file_path = utils.path_join(trash_info_dir, name .. ".trashinfo")
    local fd, err, code = uv.fs_open(info_file_path, "wx", 384)
    if fd then
      local exists, stat_err, stat_code = uv.fs_lstat(path_in_trash)
      if not exists and stat_code == "ENOENT" then
        local written, write_err = uv.fs_write(fd, record, 0)
        local closed, close_err = uv.fs_close(fd)
        if written == #record and closed then
          break
        end
        uv.fs_unlink(info_file_path)
        return nil, "Failed to write trashinfo: " .. (write_err or close_err or "short write")
      end
      uv.fs_close(fd)
      uv.fs_unlink(info_file_path)
      if not exists then
        return nil, stat_err
      end
    elseif code ~= "EEXIST" then
      return nil, "Failed to create trashinfo: " .. (err or "")
    end
    counter = counter + 1
  end

  local renamed, move_err = uv.fs_rename(path, path_in_trash)

  if not renamed then
    os.remove(info_file_path)
    return nil, "Failed to move " .. path .. " to trash: " .. (move_err or "unknown error")
  end

  return path_in_trash
end

---@type neotree.trash.FunctionGenerator
M.generate_trashfunc = function(paths)
  if utils.is_windows then
    log.warn("Freedesktop trash module does not support Windows.")
    return nil
  end
  local trash_dir, trash_files_dir, trash_info_dir = M.calculate_trash_paths()
  local setup = ensure_writable_dir(trash_dir)
    and ensure_writable_dir(trash_files_dir)
    and ensure_writable_dir(trash_info_dir)

  if not setup then
    return nil
  end

  if vim.fn.has("nvim-0.10") == 0 then
    -- Requires neovim 0.10 for vim.uri module
    return nil
  end
  -- Roughly check that all of these are on the same device.
  -- This check should be fine because if one of the paths contains a mountpoint then the move will fail anyways.
  local trash_dir_dev = get_dev(trash_dir)
  if get_dev(trash_files_dir) ~= trash_dir_dev or get_dev(trash_info_dir) ~= trash_dir_dev then
    log.at.warn.format(
      "%s, %s, and %s are not located on the same device. Skipping freedesktop trash method.",
      trash_dir,
      trash_files_dir,
      trash_info_dir
    )
    return nil
  end

  for _, path in ipairs(paths) do
    if trash_dir_dev ~= get_dev(path) then
      log.at.warn.format(
        "%s and %s are not located on the same device. Skipping freedesktop trash method.",
        trash_dir,
        path
      )
      return nil
    end
  end

  ---@type neotree.trash.InternalFunction
  return function()
    local all_trashed = true
    local trashed_filepaths = {}

    for _, path in ipairs(paths) do
      if uv.fs_lstat(path) then
        local file_in_trash, err = trash_file(path, trash_files_dir, trash_info_dir)
        if file_in_trash then
          trashed_filepaths[#trashed_filepaths + 1] = file_in_trash
        end
        if err then
          log.error(err)
        end
        all_trashed = all_trashed and (file_in_trash ~= nil)
      end
    end
    return all_trashed, M.generate_restorer(trashed_filepaths)
  end
end

return M
