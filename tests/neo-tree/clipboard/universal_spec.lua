local u = require("tests.utils")
local verify = require("tests.utils.verify")
local renderer = require("neo-tree.ui.renderer")
local UniversalBackend = require("neo-tree.clipboard.sync.universal")
local clipboard = require("neo-tree.clipboard")
local uv = vim.uv or vim.loop

describe("Universal clipboard", function()
  local test = u.fs.init_test({
    items = {
      { name = "topfile1.txt", type = "file", id = "topfile1" },
    },
  })

  test.setup()

  local original_new_fs_event = uv.new_fs_event
  local original_update_states = clipboard.update_states
  local original_write = uv.fs_write
  local inputs = require("neo-tree.ui.inputs")
  local original_confirm = inputs.confirm
  local event_test_dir
  local readers = {}

  local function new_backend(dir)
    local backend = assert(UniversalBackend:new({ dir = dir }))
    readers[#readers + 1] = backend
    return backend
  end

  ---Closes the fs_event handles the backend opens while loading, so that they
  ---do not outlive the test.
  local close_handles = function()
    for _, reader in ipairs(readers) do
      for filename, handle in pairs(reader.handles) do
        if not handle:is_closing() then
          handle:close()
        end
        reader.handles[filename] = nil
      end
    end
    readers = {}
  end

  after_each(function()
    uv.new_fs_event = original_new_fs_event
    uv.fs_write = original_write
    inputs.confirm = original_confirm
    clipboard.update_states = original_update_states
    close_handles()
    if event_test_dir then
      u.fs.remove_dir(event_test_dir, true)
      event_test_dir = nil
    end
    u.clear_environment()
  end)

  it("synchronizes the first external update to a newly created clipboard file", function()
    event_test_dir = u.fs.create_temp_dir()
    local reader = new_backend(event_test_dir)
    local state = { name = "first_event", clipboard = {} }
    local on_event
    uv.new_fs_event = function()
      local closed = false
      return {
        start = function(_, _, _, callback)
          on_event = callback
          return 0
        end,
        is_active = function()
          return not closed
        end,
        is_closing = function()
          return closed
        end,
        close = function()
          closed = true
        end,
      }
    end
    local updates = 0
    clipboard.update_states = function()
      updates = updates + 1
    end

    local loaded, err = reader:load(state)
    assert.is_nil(err)
    assert.is_nil(loaded)
    assert.is_nil(reader.stats[reader:get_filename(state)])

    local contents = { file = { action = "copy", node = { id = "file", name = "file" } } }
    u.fs.write_file(reader:get_filename(state), {
      vim.json.encode({ state_name = state.name, contents = contents }),
    })
    assert.is_function(on_event)
    on_event(nil)
    assert.are.equal(1, updates)
    u.eq(contents, reader:load(state))

    on_event(nil)
    assert.are.equal(1, updates)
  end)

  it("isolates filenames and watchers by backend directory", function()
    event_test_dir = u.fs.create_temp_dir()
    local a = new_backend(event_test_dir .. "/one")
    local b = new_backend(event_test_dir .. "/two")
    local state = { name = "shared", clipboard = {} }
    assert.are_not.equal(a:get_filename(state), b:get_filename(state))
    assert.are_not.equal(a.handles, b.handles)
  end)

  it("preserves the previous file on a short write and removes staging files", function()
    event_test_dir = u.fs.create_temp_dir()
    local writer = new_backend(event_test_dir)
    local state = { name = "short_write", clipboard = {} }
    assert(writer:save(state))
    local path = writer:get_filename(state)
    local before = vim.fn.readfile(path)
    uv.fs_write = function(fd, data, offset)
      return original_write(fd, data:sub(1, 2), offset)
    end
    local saved = writer:save(state)
    uv.fs_write = original_write
    assert.is_false(saved)
    u.eq(before, vim.fn.readfile(path))
    u.eq({ "short_write.json" }, vim.fn.readdir(event_test_dir))
  end)

  it("keeps invalid or mismatched data out of paste when repair is declined", function()
    event_test_dir = u.fs.create_temp_dir()
    local reader = new_backend(event_test_dir)
    local state = { name = "invalid", clipboard = {} }
    local path = reader:get_filename(state)
    inputs.confirm = function()
      return false
    end
    for _, value in ipairs({
      { state_name = "other", contents = {} },
      { state_name = state.name, contents = true },
      { state_name = state.name, contents = { bad = { action = "cut" } } },
    }) do
      local bytes = vim.json.encode(value)
      u.fs.write_file(path, { bytes })
      local loaded, err = reader:load(state)
      assert.is_nil(loaded)
      assert.is_string(err)
      u.eq({ bytes }, vim.fn.readfile(path))
    end
  end)

  it("keeps a peer's repair made during confirmation", function()
    event_test_dir = u.fs.create_temp_dir()
    local reader, writer = new_backend(event_test_dir), new_backend(event_test_dir)
    local state = { name = "repair", clipboard = {} }
    u.fs.write_file(reader:get_filename(state), { "{" })
    inputs.confirm = function()
      assert(writer:save(state))
      return true
    end
    local loaded, err = reader:load(state)
    assert.is_nil(loaded)
    assert.is_string(err)
    u.eq({}, reader:load(state))
  end)

  it("sees repeated external replacements and releases the directory watcher", function()
    event_test_dir = u.fs.create_temp_dir()
    local reader, writer = new_backend(event_test_dir), new_backend(event_test_dir)
    local state = { name = "replace", clipboard = {} }
    local updates = 0
    clipboard.update_states = function()
      updates = updates + 1
    end
    reader:load(state)
    for i = 1, 2 do
      state.clipboard.file = { action = "copy", node = { id = "file", name = tostring(i) } }
      assert(writer:save(state))
      assert(vim.wait(2000, function()
        return updates >= i
      end))
      u.eq(state.clipboard, reader:load(state))
    end
    local handle = reader.handles[reader:get_filename(state)]
    reader:dispose()
    assert.is_true(handle:is_closing())
    assert.is_nil(next(reader.handles))
  end)

  it("should save a clipboard that survives a round-trip through json", function()
    require("neo-tree").setup({})

    vim.cmd("Neotree")
    u.wait_for_neo_tree()
    local state = assert(verify.get_state())

    local topfile = assert(test.fs_tree.lookup["topfile1"])
    renderer.focus_node(state, topfile.abspath)
    verify.filesystem_tree_node_is(topfile.abspath)

    local wait = u.changedtick_waiter()
    u.feedkeys("y")
    wait()

    -- Only the fields that paste_from_clipboard and the clipboard component
    -- read are kept, so that the clipboard stays serializable no matter what
    -- nui puts on its nodes.
    local node = assert(state.tree:get_node())
    u.eq(vim.tbl_count(state.clipboard), 1)
    u.eq(state.clipboard[node:get_id()], {
      action = "copy",
      node = {
        id = node:get_id(),
        name = "topfile1.txt",
        path = node:get_id(),
        type = "file",
      },
    })

    local dir = u.fs.create_temp_dir()
    local writer = new_backend(dir)
    local saved, save_err = writer:save(state)
    assert(saved, save_err)

    -- A separate backend has no cached clipboard, so this reads the file back.
    local reader = new_backend(dir)
    local loaded, load_err = reader:load(state)
    assert(loaded, load_err)
    u.eq(loaded, state.clipboard)

    close_handles()
    u.fs.remove_dir(dir, true)
  end)

  test.teardown()
end)
