pcall(require, "luacov")

local renderer = require("neo-tree.ui.renderer")
local events = require("neo-tree.events")

describe("renderer show_nodes", function()
  it("skips rendering when the state belongs to another tab", function()
    -- A second tab to serve as the state's owner.
    vim.cmd("tabnew")
    local other_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabprevious")

    -- Any field access beyond `tabid` means the guard failed and the renderer
    -- walked into a stale-tab render.
    local state = setmetatable({ tabid = other_tab }, {
      __index = function()
        error("show_nodes touched state fields for a stale tab")
      end,
    })

    -- The guard must return before the BEFORE_RENDER event fires.
    local fired = false
    local orig_fire = events.fire_event
    events.fire_event = function()
      fired = true
    end

    assert.has_no.errors(function()
      renderer.show_nodes({}, state)
    end)
    events.fire_event = orig_fire

    assert.is_false(fired)
  end)

  it("does not block rendering for the current tab", function()
    -- The guard must not trip for the current tab: the render proceeds at
    -- least as far as the BEFORE_RENDER event. The rest of the render chain
    -- needs full plugin state, so it may error here — that is expected and
    -- irrelevant to the guard.
    local fired = false
    local orig_fire = events.fire_event
    events.fire_event = function()
      fired = true
    end

    local current_tab = vim.api.nvim_get_current_tabpage()
    local state = setmetatable({ tabid = current_tab }, {
      __index = function()
        error("render proceeded past the tab guard")
      end,
    })

    pcall(renderer.show_nodes, {}, state)
    events.fire_event = orig_fire

    assert.is_true(fired)
  end)
end)

describe("grouping lazy directories", function()
  after_each(require("tests.utils").clear_environment)

  it("keeps loaded sibling subtrees indexed when replacing a directory twice", function()
    require("neo-tree").setup({ filesystem = { group_empty_dirs = true } })
    local state = require("neo-tree.sources.manager").get_state("filesystem")
    local function dir(id, children)
      return { id = id, path = id, name = id, type = "directory", children = children }
    end

    local file = { id = "test/file", name = "file", path = "test/file", type = "file" }
    renderer.show_nodes({ dir("root", { dir("code"), dir("test", { file }) }) }, state)
    state.tree:get_node("root"):expand()
    state.tree:get_node("test"):expand()
    renderer.show_nodes({ dir("first") }, state, "code")
    assert.is_not_nil(state.tree:get_node("test/file"))
    renderer.show_nodes({ dir("second") }, state, "first")
    assert.is_true(state.tree:get_node("test"):is_expanded())
    assert.equals("test", state.tree:get_node("test/file"):get_parent_id())
    assert.are.same({ "second", "test" }, state.tree:get_node("root"):get_child_ids())
  end)
end)

describe("tree buffer ownership", function()
  after_each(require("tests.utils").clear_environment)

  it("opens a split even when a hidden session buffer holds its name", function()
    require("neo-tree").setup({})
    local state = require("neo-tree.sources.manager").get_state("filesystem")
    local restored = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(restored, ("neo-tree filesystem [%s]"):format(state.id))
    vim.bo[restored].buftype = "nofile"
    vim.bo[restored].filetype = "neo-tree"
    vim.bo[restored].bufhidden = "hide"
    local win = renderer.acquire_window(state)
    assert.equals(state.bufnr, vim.api.nvim_win_get_buf(win))
    assert.equals("neo-tree", vim.bo[state.bufnr].filetype)
    assert.is_not.equals(restored, state.bufnr)
    assert.is_true(vim.api.nvim_buf_is_valid(restored))
    renderer.clean_invalid_neotree_buffers(true)
    assert.is_false(vim.api.nvim_buf_is_valid(restored))
    assert.is_true(vim.api.nvim_buf_is_valid(state.bufnr))
  end)

  it("never claims a draft with the tree name or deletes it during cleanup", function()
    require("neo-tree").setup({})
    local win = vim.api.nvim_get_current_win()
    local state = require("neo-tree.sources.manager").get_state("filesystem", nil, win)
    state.current_position = "current"
    local draft = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(draft, ("neo-tree filesystem [%s]"):format(state.id))
    vim.api.nvim_buf_set_lines(draft, 0, -1, false, { "unsaved" })
    renderer.acquire_window(state)
    assert.is_not.equals(draft, state.bufnr)
    renderer.clean_invalid_neotree_buffers(true)
    assert.are.same({ "unsaved" }, vim.api.nvim_buf_get_lines(draft, 0, -1, false))
  end)
end)
