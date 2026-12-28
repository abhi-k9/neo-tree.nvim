local u = require("tests.utils")
describe("config.trash.command", function()
  after_each(function()
    u.clear_environment()
  end)

  it("works with functions that return functions", function()
    local paths_from_command
    require("neo-tree").setup({
      trash = {
        command = function(paths)
          return function()
            paths_from_command = paths
            return true
          end
        end,
      },
    })

    local paths = { "/example" }
    require("neo-tree.trash").trash(paths)
    assert.are.equal(paths, paths_from_command, "Internal function should have received paths")
  end)

  it("Should error if no paths are passed in", function()
    local ok = pcall(require("neo-tree.trash").trash, {})
    assert.are.equal(ok, false, "Expected trash to error")
  end)
end)

if vim.fn.has("nvim-0.10") == 1 and vim.fn.has("win32") == 0 then
  describe("Freedesktop trash metadata", function()
    local trash = require("neo-tree.trash.freedesktop")
    local xdg = require("neo-tree.utils.xdg")
    local uv = vim.uv or vim.loop
    local data, root, source, info, files
    local write, confirm = uv.fs_write, vim.fn.confirm

    before_each(function()
      root = u.fs.create_temp_dir()
      data, xdg.data_home = xdg.data_home, root
      source = root .. "/a %界.txt"
      u.fs.write_file(source, { "original" })
      local _
      _, files, info = trash.calculate_trash_paths()
    end)

    after_each(function()
      uv.fs_write = write
      vim.fn.confirm = confirm
      xdg.data_home = data
      u.fs.remove_dir(root, true)
    end)

    it("respects an existing reservation and restores from the new name", function()
      local move = assert(trash.generate_trashfunc({ source }))
      local reserved = info .. "/a %界.txt.trashinfo"
      u.fs.write_file(reserved, { "other writer" })
      local ok, restore = move()
      assert.is_true(ok)
      assert.are.same({ "other writer" }, vim.fn.readfile(reserved))
      assert.is_true(restore())
      assert.are.same({ "original" }, vim.fn.readfile(source))
    end)

    it("keeps both versions when the restore prompt is dismissed", function()
      local move = assert(trash.generate_trashfunc({ source }))
      local ok, restore = move()
      assert.is_true(ok)
      u.fs.write_file(source, { "replacement" })
      local prompts = 0
      vim.fn.confirm = function()
        prompts = prompts + 1
        return prompts == 1 and 0 or 2
      end
      assert.is_false(restore())
      assert.are.equal(1, prompts)
      assert.are.same({ "replacement" }, vim.fn.readfile(source))
      assert.are.same({ "original" }, vim.fn.readfile(files .. "/a %界.txt"))
    end)

    it("leaves the source in place after a short metadata write", function()
      local move = assert(trash.generate_trashfunc({ source }))
      uv.fs_write = function()
        return 1
      end
      local ok = move()
      uv.fs_write = write
      assert.is_false(ok)
      assert.are.same({ "original" }, vim.fn.readfile(source))
      assert.are.same({}, vim.fn.readdir(files))
      assert.are.same({}, vim.fn.readdir(info))
    end)
  end)
end
