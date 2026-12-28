local u = require("tests.utils")
local filter = require("neo-tree.sources.filesystem.lib.filter_external")
local fs = require("neo-tree.sources.filesystem")
local renderer = require("neo-tree.ui.renderer")

-- Control the delivery of buffered data and exit notifications independently
-- of cancellation. The matching tests in filter_external_spec use real jobs.
describe("Filesystem search lifetime", function()
  local jobstart, jobstop, system = vim.fn.jobstart, vim.fn.jobstop, vim.system
  local jobs, stopped, results, exits, restore_os

  before_each(function()
    jobs, stopped, results, exits = {}, {}, {}, {}
    vim.fn.jobstart = function(_, callbacks)
      table.insert(jobs, callbacks)
      return #jobs
    end
    vim.fn.jobstop = function(id)
      table.insert(stopped, id)
      return 1
    end
  end)

  after_each(function()
    filter.cancel()
    if restore_os then
      restore_os()
      restore_os = nil
    end
    vim.fn.jobstart, vim.fn.jobstop, vim.system = jobstart, jobstop, system
  end)

  local function options()
    return {
      path = vim.fn.getcwd(),
      term = "a",
      find_command = "find",
      filtered_items = { visible = true },
      on_insert = function(err, path)
        table.insert(results, err and "error: " .. err or path)
      end,
      on_exit = function(code)
        table.insert(exits, code)
      end,
    }
  end

  it("runs where relative to the job directory even for forward-slash roots", function()
    local opts = options()
    opts.path = "C:/source folder"
    opts.find_command = "where"
    local argv, cwd
    vim.fn.jobstart = function(command, callbacks)
      argv, cwd = command, callbacks.cwd
      return 1
    end
    vim.system = vim.fn.jobstart
    filter.find_files(opts)
    assert.are.equal(opts.path, cwd)
    assert.are.same({ "where", "/r", ".", "*a*" }, argv)
    filter.fzy_sort_files(opts, { find_command = "where" })
    assert.are.same({ "where", "/r", ".", "*" }, argv)
  end)

  it("keeps split UTF-8 and discards queued output from a stopped where process", function()
    restore_os = u.os_to_windows(true)
    local opts = options()
    opts.path, opts.term, opts.limit = "C:/src", "界", 1
    vim.system = function(_, callbacks, done)
      local job = {
        is_closing = function()
          return false
        end,
        kill = function(self)
          table.insert(stopped, self)
        end,
        stdout = callbacks.stdout,
        done = done,
      }
      table.insert(jobs, job)
      return job
    end
    local state = { find_command = "where" }
    filter.fzy_sort_files(opts, state)
    jobs[1].stdout(nil, "界-old\r\n")
    filter.fzy_sort_files(opts, state)
    jobs[1].done({ code = 1 })
    local file = "C:\\src\\界面.txt"
    jobs[2].stdout(nil, file:sub(1, 8))
    jobs[2].stdout(nil, file:sub(9) .. "\r\n界-extra\r\n")
    jobs[2].done({ code = 1 })
    assert.is_true(vim.wait(1000, function()
      return #exits > 0
    end))
    assert.are.same({ file }, results)
    assert.are.same({ 0 }, exits)
    assert.are.same({ jobs[1], jobs[2] }, stopped)
  end)

  it("ignores late output and exit from an identical replaced query", function()
    filter.find_files(options())
    filter.find_files(options())
    jobs[1].on_stdout(1, { "stale", "" })
    jobs[1].on_stderr(1, { "stale error", "" })
    jobs[1].on_exit(1, 143)
    jobs[2].on_stdout(2, { "a path" })
    jobs[2].on_stderr(2, { "bad" })
    jobs[2].on_stdout(2, { " [1]\r", "last" })
    jobs[2].on_stderr(2, { " flag", "" })
    jobs[2].on_stdout(2, { "" })
    jobs[2].on_exit(2, 2)
    filter.cancel()
    assert.are.same({ 1 }, stopped)
    assert.are.same({ "a path [1]", "error: bad flag", "last" }, results)
    assert.are.same({ 2 }, exits)
  end)

  it("cannot stop a replacement started by the last fuzzy result", function()
    local opts = options()
    opts.limit = 1
    opts.on_insert = function()
      filter.find_files(options())
    end
    filter.fzy_sort_files(opts, { find_command = "find" })
    jobs[1].on_stdout(1, { "alpha", "another", "" })
    jobs[1].on_exit(1, 0)
    jobs[2].on_stdout(2, { "active", "" })
    jobs[2].on_exit(2, 0)
    assert.are.same({ 1 }, stopped)
    assert.are.same({ "active" }, results)
    assert.are.same({ 0 }, exits)
  end)

  it("finishes a limited search once and leaves another tree running", function()
    local a, b = {}, {}
    local first, second = options(), options()
    first.request, second.request = filter.begin(a), filter.begin(b)
    first.limit = 1
    filter.find_files(first)
    filter.find_files(second)
    jobs[1].on_stdout(1, { "one", "two", "" })
    jobs[1].on_exit(1, 143)
    filter.cancel(a)
    jobs[2].on_stdout(2, { "other", "" })
    filter.cancel(b)
    filter.cancel(b)
    jobs[2].on_exit(2, 143)
    assert.are.same({ 1, 2 }, stopped)
    assert.are.same({ "one", "other" }, results)
    assert.are.same({ 0 }, exits)
  end)

  it("completes without launching a job if no search tool is installed", function()
    local opts = options()
    opts.find_command = nil
    local executable = vim.fn.executable
    vim.fn.executable = function()
      return 0
    end
    local ok, err = pcall(filter.find_files, opts)
    vim.fn.executable = executable
    assert(ok, err)
    assert.matches("No supported search command", results[1])
    assert.are.same({ -1 }, exits)
    assert.are.same({}, jobs)
  end)

  it("reports a failed spawn and permits the next request", function()
    local start = vim.fn.jobstart
    vim.fn.jobstart = function()
      error("missing executable")
    end
    filter.find_files(options())
    vim.fn.jobstart = start
    filter.find_files(options())
    jobs[1].on_exit(1, 0)
    assert.matches("missing executable", results[1])
    assert.are.same({ -1, 0 }, exits)
    assert.are.same({}, stopped)
  end)
end)

describe("Filesystem search window", function()
  local root, state
  local start, defer = vim.fn.jobstart, vim.defer_fn

  before_each(function()
    root = u.fs.create_temp_dir()
    u.fs.write_file(root .. "/needle.txt")
    require("neo-tree").setup({
      enable_git_status = false,
      filesystem = {
        bind_to_cwd = false,
        async_directory_scan = "never",
        filtered_items = { hide_gitignored = false },
      },
    })
    require("neo-tree.command").execute({ source = "filesystem", action = "focus", dir = root })
    u.wait_for_neo_tree()
    state = require("neo-tree.sources.manager").get_state("filesystem")
  end)

  after_each(function()
    vim.fn.jobstart, vim.defer_fn = start, defer
    u.clear_environment()
    u.fs.remove_dir(root, true)
  end)

  -- Flush the queued draw and the selection callback it can schedule.
  local function drain()
    local done = false
    vim.schedule(function()
      vim.schedule(function()
        done = true
      end)
    end)
    u.wait_for(function()
      return done
    end)
  end

  it("accepts a shorter first edit when reopening a kept filter", function()
    state.config = {}
    state.search_pattern = "needle"
    require("neo-tree.sources.filesystem.commands").fuzzy_finder(state)
    drain()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { " need" })
    assert.are.equal("need", state.search_pattern)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { " " })
    assert.is_nil(state.search_pattern)
    vim.api.nvim_set_current_win(state.winid)
    drain()
  end)

  it("clears the original filter after switching tabs without moving focus", function()
    vim.cmd("tabnew")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("tabprevious")
    state.config = {}
    require("neo-tree.sources.filesystem.commands").fuzzy_finder(state)
    drain()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { " needle" })
    local request = state._search
    vim.cmd("tabnext")
    drain()
    assert.are.equal(other, vim.api.nvim_get_current_win())
    assert.is_nil(state.search_pattern)
    assert.is_false(request.current())
    vim.cmd("tabclose")
    assert.is_nil(state.tree:get_nodes()[1].search_pattern)
  end)

  it("drops a debounced refresh when its window closes before scanning", function()
    local manager = require("neo-tree.sources.manager")
    -- At least one refresh will trail the first call in the debounce period.
    manager.refresh("filesystem")
    manager.refresh("filesystem")
    renderer.close(state)
    local win = vim.api.nvim_get_current_win()
    assert.is_false(vim.wait(250, function()
      return renderer.window_exists(state)
    end, 10))
    assert.are.equal(win, vim.api.nvim_get_current_win())
  end)

  it("does not reopen a closed tree for the queued clear-filter draw", function()
    state.search_pattern = "needle"
    fs.reset_search(state, false)
    fs._navigate_internal(state)
    renderer.close(state)
    local win = vim.api.nvim_get_current_win()
    drain()
    assert.is_false(renderer.window_exists(state))
    assert.are.equal(win, vim.api.nvim_get_current_win())
  end)

  it("discards an already queued debounce after the filter and tree close", function()
    state.config = {}
    require("neo-tree.sources.filesystem.commands").fuzzy_finder(state)
    u.wait_for(function()
      return vim.bo.filetype == "neo-tree-popup"
    end)
    -- Simulate the timer firing just before cancellation, with its Lua
    -- callback still waiting in the main event queue.
    local pending
    vim.defer_fn = function(fn, ms)
      if ms == 500 then
        pending = fn
        return
      end
      return defer(fn, ms)
    end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { " n" })
    vim.defer_fn = defer
    assert.is_function(pending)
    vim.cmd("stopinsert")
    vim.api.nvim_set_current_win(state.winid)
    fs.reset_search(state, false)
    renderer.close(state)
    pending()
    assert.is_false(renderer.window_exists(state))
  end)

  local function complete_search()
    local job
    state.find_command = "find"
    state.search_pattern = "needle"
    vim.fn.jobstart = function(_, opts)
      job = opts
      return 1
    end
    local selected = false
    fs._navigate_internal(state, nil, nil, function()
      selected = true
    end)
    vim.fn.jobstart = start
    job.on_stdout(1, { root .. "/needle.txt", "" })
    job.on_exit(1, 0)
    return function()
      return selected
    end
  end

  it("discards queued results even when the replacement term is identical", function()
    local selected = complete_search()
    filter.begin(state)
    drain()
    assert.is_nil(state.tree:get_nodes()[1].search_pattern)
    assert.is_false(selected())
  end)

  it("does not select stale results when replaced between draw and focus", function()
    local selected = complete_search()
    vim.schedule(function()
      filter.begin(state)
    end)
    drain()
    assert.are.equal("needle", state.tree:get_nodes()[1].search_pattern)
    assert.is_false(selected())
  end)

  it("retires pending work on a root change or a window close", function()
    state.search_pattern = "needle"
    local old = filter.begin(state)
    state.path = root .. "/other"
    assert.is_false(old.current())
    local next_request = filter.begin(state)
    assert.is_true(next_request.current())
    renderer.close(state)
    assert.is_false(next_request.current())
  end)
end)
