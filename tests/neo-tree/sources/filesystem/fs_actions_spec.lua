local u = require("tests.utils")
local utils = require("neo-tree.utils")
local fs_actions = require("neo-tree.sources.filesystem.lib.fs_actions")
local uv = vim.uv or vim.loop

describe("Filesystem deletion", function()
  local root
  local original_execute_command = utils.execute_command
  local original_unlink = uv.fs_unlink

  local function directory_link(target, path)
    local flags = utils.is_windows and { junction = true } or nil
    local ok, err = uv.fs_symlink(target, path, flags)
    assert(ok, err)
    assert.are.equal("link", uv.fs_lstat(path).type)
  end

  before_each(function()
    require("neo-tree").setup({
      enable_git_status = false,
      enable_diagnostics = false,
      filesystem = { use_libuv_file_watcher = false },
    })
    require("neo-tree").ensure_config()
    root = u.fs.create_temp_dir()
    -- Exercise the fallback without relying on OS-specific permissions or tools.
    utils.execute_command = function()
      return false, { "native deletion unavailable" }
    end
  end)

  after_each(function()
    utils.execute_command = original_execute_command
    uv.fs_unlink = original_unlink
    u.clear_environment()
    u.fs.remove_dir(root, true)
  end)

  it("deletes only the directory link when native deletion is unavailable", function()
    local target = utils.path_join(root, "target")
    local marker = utils.path_join(target, "keep.txt")
    local link = utils.path_join(root, "shortcut")
    u.fs.write_file(marker, { "keep this content" })
    directory_link(target, link)

    local deleted
    fs_actions.delete_node(link, function(path)
      deleted = path
    end, true)

    assert.is_not_nil(uv.fs_stat(marker))
    assert.are.same({ "keep this content" }, vim.fn.readfile(marker))
    assert.is_nil(uv.fs_lstat(link))
    u.wait_for(function()
      return deleted ~= nil
    end)
    assert.are.equal(link, deleted)
  end)

  it("preserves the target when unlinking the directory link fails", function()
    local target = utils.path_join(root, "target")
    local marker = utils.path_join(target, "keep.txt")
    local link = utils.path_join(root, "shortcut")
    u.fs.write_file(marker, { "keep this content" })
    directory_link(target, link)
    uv.fs_unlink = function(path, ...)
      if path == link then
        return nil, "EACCES: permission denied"
      end
      return original_unlink(path, ...)
    end

    local deleted = false
    fs_actions.delete_node(link, function()
      deleted = true
    end, true)
    vim.wait(10)

    assert.is_not_nil(uv.fs_stat(marker))
    assert.are.same({ "keep this content" }, vim.fn.readfile(marker))
    assert.is_not_nil(uv.fs_lstat(link))
    assert.is_false(deleted)
  end)

  it("recursively deletes directories without following links inside them", function()
    local target = utils.path_join(root, "target")
    local marker = utils.path_join(target, "keep.txt")
    local directory = utils.path_join(root, "delete-me")
    u.fs.write_file(marker, { "keep this content" })
    u.fs.write_file(utils.path_join(directory, "nested", "remove.txt"), { "remove me" })
    directory_link(target, utils.path_join(directory, "shortcut"))

    fs_actions.delete_node(directory, nil, true)

    assert.is_nil(uv.fs_lstat(directory))
    assert.is_not_nil(uv.fs_stat(marker))
    assert.are.same({ "keep this content" }, vim.fn.readfile(marker))
  end)
end)

describe("Filesystem creation", function()
  local inputs = require("neo-tree.ui.inputs")
  local input, mkdir = inputs.input, uv.fs_mkdir
  local root, handler

  before_each(function()
    require("neo-tree").setup({ enable_git_status = false })
    root = u.fs.create_temp_dir()
    inputs.input = function(_, _, submit)
      submit("new.txt")
    end
  end)

  after_each(function()
    inputs.input, uv.fs_mkdir = input, mkdir
    if handler then
      require("neo-tree.events").unsubscribe(handler)
      handler = nil
    end
    u.clear_environment()
    u.fs.remove_dir(root, true)
  end)

  it("does not truncate a file created while the add hook runs", function()
    local events = require("neo-tree.events")
    handler = {
      event = events.BEFORE_FILE_ADD,
      handler = function(path)
        u.fs.write_file(path, { "keep this content" })
      end,
    }
    events.subscribe(handler)
    local added = false
    fs_actions.create_node(root, function()
      added = true
    end, root)
    vim.wait(10)
    assert.are.same({ "keep this content" }, vim.fn.readfile(utils.path_join(root, "new.txt")))
    assert.is_false(added)
  end)

  it("does not report a directory when creation fails", function()
    local added, attempted = false, false
    uv.fs_mkdir = function()
      attempted = true
      return nil, "EACCES"
    end
    fs_actions.create_directory(root, function()
      added = true
    end, root)
    uv.fs_mkdir = mkdir
    vim.wait(10)
    assert.is_true(attempted)
    assert.is_false(added)
  end)

  it("keeps the suggested parent literal when expanding new files and directories", function()
    local parent = utils.path_join(root, "src{a,b}")
    assert(uv.fs_mkdir(parent, 448))
    inputs.input = function(_, default, submit)
      submit(default .. "child{1,2}")
    end
    fs_actions.create_node(parent, function() end, root)
    for _, name in ipairs({ "child1", "child2" }) do
      assert.are.equal("file", uv.fs_stat(utils.path_join(parent, name)).type)
    end
    inputs.input = function(_, default, submit)
      submit(default .. "dir")
    end
    fs_actions.create_directory(parent, function() end, root)
    assert.are.equal("directory", uv.fs_stat(utils.path_join(parent, "dir")).type)
    assert.is_nil(uv.fs_stat(utils.path_join(root, "srca")))
    assert.is_nil(uv.fs_stat(utils.path_join(root, "srcb")))
    vim.wait(10)
  end)

  it("reports a successfully created file", function()
    local added
    fs_actions.create_node(root, function(path)
      added = path
    end, root)
    u.wait_for(function()
      return added ~= nil
    end)
    assert.are.equal("file", uv.fs_stat(added).type)
  end)
end)
