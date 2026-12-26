local u = require("tests.utils")

describe("Floating preview", function()
  local fixture
  local preview

  before_each(function()
    vim.o.columns = 160
    vim.o.lines = 40
    vim.cmd("40vsplit")
    require("neo-tree").ensure_config()
    preview = require("neo-tree.sources.common.preview")
    fixture = vim.fn.tempname()
    vim.fn.mkdir(fixture .. "/subdir", "p")
  end)

  after_each(function()
    if preview then
      preview.hide()
    end
    if fixture then
      vim.fn.delete(fixture, "rf")
    end
    u.clear_environment()
  end)

  local function make_state(node)
    return {
      name = "filesystem",
      winid = vim.api.nvim_get_current_win(),
      current_position = "left",
      config = {
        use_float = true,
        use_image_nvim = false,
        use_snacks_image = false,
      },
      tree = {
        get_node = function()
          return node
        end,
      },
    }
  end

  local function find_preview_win()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local ok, val = pcall(vim.api.nvim_win_get_var, win, "neo_tree_preview")
      if ok and val == 1 then
        return win
      end
    end
    return nil
  end

  it("reads unloaded files from disk without bufadd, bufload, or BufReadPost", function()
    local path = fixture .. "/Sample.java"
    vim.fn.writefile({ "public class Sample {", "  int x = 1;", "}" }, path)

    local buf_reads = 0
    local grp = vim.api.nvim_create_augroup("test_preview_no_bufload", { clear = true })
    vim.api.nvim_create_autocmd("BufReadPost", {
      group = grp,
      callback = function()
        buf_reads = buf_reads + 1
      end,
    })

    preview.show(make_state({
      type = "file",
      path = path,
      get_id = function()
        return path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same(
      { "public class Sample {", "  int x = 1;", "}" },
      vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
    )
    assert.are.equal(-1, vim.fn.bufnr(path))
    assert.are.equal(0, buf_reads)

    vim.api.nvim_del_augroup_by_id(grp)
  end)

  it("clears the float on directories without creating a directory buffer", function()
    local file_path = fixture .. "/a.txt"
    local dir_path = fixture .. "/subdir"
    vim.fn.writefile({ "hello" }, file_path)

    preview.show(make_state({
      type = "file",
      path = file_path,
      get_id = function()
        return file_path
      end,
    }))
    preview.show(make_state({
      type = "directory",
      path = dir_path,
      get_id = function()
        return dir_path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same({ "" }, vim.api.nvim_buf_get_lines(pbuf, 0, -1, false))
    assert.are.equal(-1, vim.fn.bufnr(dir_path))
  end)

  it("reuses already-loaded buffers so unsaved edits are previewed", function()
    local path = fixture .. "/Loaded.java"
    vim.fn.writefile({ "public class Loaded {}" }, path)
    local lbuf = vim.fn.bufadd(path)
    vim.fn.bufload(lbuf)
    vim.api.nvim_buf_set_lines(lbuf, 0, -1, false, { "public class Loaded { /* unsaved */ }" })

    preview.show(make_state({
      type = "file",
      path = path,
      get_id = function()
        return path
      end,
    }))

    local pwin = find_preview_win()
    assert.is_not_nil(pwin)
    local pbuf = vim.api.nvim_win_get_buf(pwin)
    assert.are.same(
      { "public class Loaded { /* unsaved */ }" },
      vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
    )

    vim.api.nvim_buf_delete(lbuf, { force = true })
  end)
  local function lines()
    return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(find_preview_win()), 0, -1, false)
  end

  it("caps a single line by bytes without splitting a character", function()
    local path = fixture .. "/generated.txt"
    local prefix = string.rep("a", 65535)
    vim.fn.writefile({ prefix .. "界" .. string.rep("b", 2 * 1024 * 1024) }, path)
    preview.show(make_state({ path = path }))
    assert.are.same({ prefix }, lines())

    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "draft", prefix .. "界" })
    preview.show(make_state({ path = path, extra = { bufnr = buf } }))
    assert.are.same({ "draft", prefix:sub(1, 65530) }, lines())
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("limits lines and clears stale text on missing, deleted and binary files", function()
    local path = fixture .. "/generated.cpp"
    local node = { path = path }
    vim.fn.writefile(vim.fn.range(1, 500), path)
    preview.show(make_state(node))
    assert.are.equal(200, #lines())
    vim.fn.delete(path)
    preview.show(make_state(node))
    assert.are.same({ "" }, lines())
    vim.fn.writefile({ "embedded\nzero" }, path, "b")
    preview.show(make_state(node))
    assert.are.same({ "" }, lines())
    assert.are.equal(-1, vim.fn.bufnr(path))
  end)

  it("keeps a handler's result and supplies the original target buffer on demand", function()
    local events = require("neo-tree.events")
    local path = fixture .. "/extension.txt"
    vim.fn.writefile({ "disk" }, path)
    local target
    local handler = {
      event = events.NEO_TREE_PREVIEW_BEFORE_RENDER,
      handler = function(args)
        target = vim.api.nvim_buf_get_name(args.bufnr)
        vim.api.nvim_buf_set_lines(args.preview.bufnr, 0, -1, false, { "handled" })
        return { handled = true }
      end,
    }
    events.subscribe(handler)
    preview.show(make_state({ path = path }))
    events.unsubscribe(handler)
    assert.are.equal(vim.fn.fnamemodify(path, ":p"), target)
    assert.are.same({ "handled" }, lines())
    assert.is_false(vim.api.nvim_buf_is_loaded(vim.fn.bufnr(path)))
  end)

  it("drops a render superseded inside a before-render handler", function()
    local events = require("neo-tree.events")
    local first, second = fixture .. "/first.txt", fixture .. "/second.txt"
    vim.fn.writefile({ "one" }, first)
    vim.fn.writefile({ "two" }, second)
    local handler = {
      event = events.NEO_TREE_PREVIEW_BEFORE_RENDER,
      handler = function(args)
        if args.path == first then
          preview.show(make_state({ path = second }))
        end
      end,
    }
    local ignored = vim.o.eventignore
    events.subscribe(handler)
    preview.show(make_state({ path = first }))
    events.unsubscribe(handler)
    assert.are.same({ "two" }, lines())
    assert.are.equal(ignored, vim.o.eventignore)
  end)

  it("releases image placements on the next target", function()
    local image = package.loaded["snacks.image"]
    local closed, placed = false, nil
    package.loaded["snacks.image"] = {
      supports = function(path)
        return path:match("%.png$")
      end,
      placement = {
        new = function(_, path)
          placed = path
          return {
            close = function()
              closed = true
            end,
          }
        end,
      },
    }
    local path = fixture .. "/test.png"
    local state = make_state({ path = path })
    state.config.use_snacks_image = true
    preview.show(state)
    preview.show(make_state({ path = fixture .. "/second.txt" }))
    package.loaded["snacks.image"] = image
    assert.are.equal(path, placed)
    assert.is_true(closed)
  end)

  it("releases the popup after its owning tab is closed", function()
    vim.cmd("tabnew")
    local path = fixture .. "/popup.txt"
    vim.fn.writefile({ "temporary" }, path)
    vim.cmd("40vsplit")
    preview.show(make_state({ path = path }))
    local buf = vim.api.nvim_win_get_buf(find_preview_win())
    vim.cmd("tabclose")
    u.wait_for(function()
      return not preview.is_active()
    end)
    assert.is_false(vim.api.nvim_buf_is_valid(buf))
  end)
  it("uses image.nvim hijack patterns without adding ordinary files", function()
    local group = vim.api.nvim_create_augroup("image.nvim", { clear = true })
    local image
    vim.api.nvim_create_autocmd("BufWinEnter", {
      group = group,
      pattern = "*.graphic",
      callback = function(args)
        image = args.buf
        vim.bo[image].filetype = "image_nvim"
      end,
    })
    local node = { path = fixture .. "/one.graphic" }
    local state = make_state(node)
    state.config.use_image_nvim = true
    vim.fn.writefile({ "image" }, node.path)
    preview.show(state)
    local displayed = vim.api.nvim_win_get_buf(find_preview_win())
    node.path = fixture .. "/two.txt"
    vim.fn.writefile({ "ordinary" }, node.path)
    preview.show(state)
    vim.api.nvim_del_augroup_by_id(group)
    assert.are.equal(image, displayed)
    assert.are.same({ "ordinary" }, lines())
    assert.are.equal(-1, vim.fn.bufnr(node.path))
  end)

  it("does not restore a borrowed window after the user takes it over", function()
    local path = fixture .. "/borrowed.txt"
    vim.fn.writefile({ "borrowed" }, path)
    local state = make_state({ path = path })
    state.config.use_float = false
    preview.show(state)
    local win = find_preview_win()
    local user = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(win, user)
    preview.hide()
    assert.are.equal(user, vim.api.nvim_win_get_buf(win))
    vim.api.nvim_buf_delete(user, { force = true })
  end)
end)
