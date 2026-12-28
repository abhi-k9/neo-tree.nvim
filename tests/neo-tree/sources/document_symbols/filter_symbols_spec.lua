pcall(require, "luacov")

local symbols = require("neo-tree.sources.document_symbols.lib.symbols_utils")

describe("document symbol replies", function()
  local filters = require("neo-tree.sources.document_symbols.lib.client_filters")
  local renderer = require("neo-tree.ui.renderer")
  local get_client, get_clients = vim.lsp.get_client_by_id, vim.lsp.get_clients
  local get_active, request = vim.lsp.get_active_clients, vim.lsp.buf_request_all
  local show, filter = renderer.show_nodes, filters.filter_resp

  after_each(function()
    vim.lsp.get_client_by_id, vim.lsp.get_clients = get_client, get_clients
    vim.lsp.get_active_clients, vim.lsp.buf_request_all = get_active, request
    renderer.show_nodes, filters.filter_resp = show, filter
  end)

  it("ignores detached clients and null results", function()
    filters.setup("all")
    vim.lsp.get_client_by_id = function(id)
      if id > 1 then
        return { name = "client" .. id }
      end
    end
    assert.are.same(
      { client3 = {} },
      filters.filter_resp({
        { result = {} },
        { result = vim.NIL },
        { result = {} },
      })
    )
  end)

  it("drops replies from superseded and disposed trees", function()
    local replies, draws, cancellations = {}, 0, 0
    local fake_clients = function()
      return { { server_capabilities = { documentSymbolProvider = true } } }
    end
    vim.lsp.get_clients, vim.lsp.get_active_clients = fake_clients, fake_clients
    vim.lsp.buf_request_all = function(_, _, _, respond)
      table.insert(replies, respond)
      return function()
        cancellations = cancellations + 1
      end
    end
    renderer.show_nodes = function()
      draws = draws + 1
    end
    local state = { lsp_bufnr = vim.api.nvim_get_current_buf(), path = "file.lua" }
    symbols.render_symbols(state)
    symbols.render_symbols(state)
    assert.are.equal(1, cancellations)
    replies[2]({})
    replies[1]({})
    assert.are.equal(1, draws)
    symbols.render_symbols(state)
    state.disposed = true
    replies[3]({})
    state.disposed = false
    state.winid = vim.api.nvim_get_current_win()
    symbols.render_symbols(state)
    state.winid = nil
    replies[4]({})
    assert.are.equal(1, draws)
  end)
end)

local function make_sym(name, kind_name, children)
  children = children or {}
  return {
    id = name,
    name = name,
    type = "symbol",
    path = "/test.lua",
    children = children,
    extra = {
      kind = { name = kind_name, icon = "?", hl = "" },
    },
  }
end

describe("filter_symbols", function()
  it("returns nil when ignore is nil", function()
    local syms = { make_sym("foo", "Function") }
    local got = symbols._filter_symbols(syms, nil)
    assert.are.same(1, #got)
  end)

  it("returns all when ignore is empty", function()
    local syms = { make_sym("foo", "Function") }
    local got = symbols._filter_symbols(syms, {})
    assert.are.same(1, #got)
  end)

  it("removes ignored kinds", function()
    local syms = {
      make_sym("foo", "Function"),
      make_sym("bar", "Variable"),
      make_sym("baz", "Function"),
    }
    local got = symbols._filter_symbols(syms, { variable = true })
    assert.are.same(2, #got)
    assert.are.same("foo", got[1].name)
    assert.are.same("baz", got[2].name)
  end)

  it("removes multiple ignored kinds", function()
    local syms = {
      make_sym("f", "Function"),
      make_sym("v", "Variable"),
      make_sym("c", "Constant"),
      make_sym("k", "Field"),
    }
    local got = symbols._filter_symbols(syms, { variable = true, field = true })
    assert.are.same(2, #got)
    assert.are.same("f", got[1].name)
    assert.are.same("c", got[2].name)
  end)

  it("filters children recursively", function()
    local syms = {
      make_sym("top", "Function", {
        make_sym("inner_var", "Variable"),
        make_sym("inner_func", "Function", {
          make_sym("deep_var", "Variable"),
        }),
      }),
    }
    local got = symbols._filter_symbols(syms, { variable = true })
    assert.are.same(1, #got)
    assert.are.same("top", got[1].name)
    local children = got[1].children
    assert.are.same(1, #children)
    assert.are.same("inner_func", children[1].name)
    local grandchildren = children[1].children
    assert.are.same(0, #grandchildren)
  end)

  it("removes root symbol if its kind matches", function()
    local syms = {
      make_sym("only_var", "Variable"),
    }
    local got = symbols._filter_symbols(syms, { variable = true })
    assert.are.same(0, #got)
  end)

  it("passes through symbols without kind info", function()
    local syms = {
      make_sym("f", "Function"),
      {
        id = "unknown",
        name = "unknown",
        type = "symbol",
        path = "/test.lua",
        children = {},
        extra = {},
      },
    }
    local got = symbols._filter_symbols(syms, { variable = true })
    assert.are.same(2, #got)
  end)
end)
