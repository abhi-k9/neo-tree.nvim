local u = require("tests.utils")
local utils = require("neo-tree.utils")
local filter = require("neo-tree.sources.filesystem.lib.filter_external")

describe("Filesystem search", function()
  local root
  local fd = vim.fn.executable("fd") == 1 and "fd" or vim.fn.executable("fdfind") == 1 and "fdfind"

  before_each(function()
    assert(fd, "fd or fdfind is required; run mise bootstrap")
    root = u.fs.create_temp_dir()
  end)

  after_each(function()
    filter.cancel()
    u.fs.remove_dir(root, true)
  end)

  local function search(term, names, options)
    options = options or {}
    for _, name in ipairs(names) do
      u.fs.write_file(utils.path_join(root, name))
    end
    local results, errors = {}, {}
    local completed, exit_code = false, nil
    local opts = {
      path = options.path or root,
      term = term,
      find_command = options.command or fd,
      find_args = options.find_args,
      find_by_full_path_words = options.full_path_words,
      limit = options.limit,
      fuzzy_finder_mode = options.mode or true,
      filtered_items = options.filters or { visible = true },
      on_insert = function(err, path)
        if err then
          errors[#errors + 1] = err
        elseif path then
          results[#results + 1] = path
        end
      end,
      on_exit = function(code)
        exit_code = code
        completed = true
      end,
    }
    if options.fzy then
      filter.fzy_sort_files(opts, { find_command = opts.find_command })
    else
      filter.find_files(opts)
    end
    assert.is_true(vim.wait(5000, function()
      return completed
    end))
    assert.are.equal(0, exit_code)
    assert.are.same({}, errors)
    for i, path in ipairs(results) do
      results[i] = vim.fn.fnamemodify(utils.remove_trailing_slash(path), ":t")
    end
    table.sort(results)
    return results
  end

  local function dotfile_filters()
    return {
      hide_dotfiles = true,
      always_show = utils.list_to_dict({ ".gitignore", ".ignore[1]" }),
    }
  end

  it("finds always_show dotfiles without including other dotfiles or hidden subtrees", function()
    local names = {
      ".gitignore",
      "src/.gitignore",
      ".gitignore.bak",
      ".cache/.gitignore",
      ".cache/gitignore.txt",
      "gitignore.txt",
    }
    local expected = { ".gitignore", ".gitignore", "gitignore.txt" }
    local options = { filters = dotfile_filters() }
    assert.are.same(expected, search("gitignore", names, options))
    if not utils.is_windows and vim.fn.executable("find") == 1 then
      options.command = "find"
      assert.are.same(expected, search("gitignore", names, options))
    end
  end)

  it("treats always_show names literally in fuzzy sorting", function()
    local names = { ".ignore[1]", ".ignore1", ".ignore2" }
    assert.are.same(
      { ".ignore[1]" },
      search("ignore", names, {
        filters = dotfile_filters(),
        fzy = true,
      })
    )
  end)

  it("finds non-ASCII and special characters in fuzzy sorting", function()
    local names = { "größe.txt", "тест.txt", "[slug].tsx", "(auth).tsx", "c++.md", "a" }
    local commands = { fd }
    if not utils.is_windows and vim.fn.executable("find") == 1 then
      commands[#commands + 1] = "find"
    end
    for _, command in ipairs(commands) do
      local options = { command = command, fzy = true }
      assert.are.same({}, search("+++", names, options))
      assert.are.same({ "größe.txt" }, search("größe", names, options))
      assert.are.same({ "тест.txt" }, search("тест", names, options))
      assert.are.same({ "[slug].tsx" }, search("[slug", names, options))
      assert.are.same({ "(auth).tsx" }, search("(auth", names, options))
      assert.are.same({ "c++.md" }, search("c++", names, options))
      assert.are.same({ "[slug].tsx" }, search("tsx [", names, options))
    end
  end)

  for _, command in ipairs({ "fd", "fdfind", "find", "where" }) do
    if vim.fn.executable(command) == 1 and (command ~= "find" or not utils.is_windows) then
      it("scores literal subsequences and independent words with " .. command, function()
        local opts = { command = command, fzy = true }
        local names = {
          "folder name/界面.txt",
          "Café.cpp",
          "café.cpp",
          "x{ab}(c)+.cc",
          "aabb",
          "ab",
          "noext",
        }
        assert.are.same({ "界面.txt" }, search("界", names, opts))
        assert.are.same({ "界面.txt" }, search("面 folder", {}, opts))
        assert.are.same({ "Café.cpp" }, search("CAFÉ", {}, opts))
        assert.are.same({ "café.cpp" }, search("é", {}, opts))
        assert.are.same({ "x{ab}(c)+.cc" }, search("{ab}(c)+.", {}, opts))
        assert.are.same({ "aabb" }, search("bb aa", {}, opts))
        assert.are.same({ "aabb" }, search("aa", {}, opts))
        assert.are.same({ "aabb", "ab", "x{ab}(c)+.cc" }, search("ab ab", {}, opts))
        assert.are.same({ "noext" }, search("noe", {}, opts))
        assert.are.same({ "ozooz" }, search("z", { "ozooz" }, opts))
        assert.are.same({}, search("aabb.", {}, opts))
      end)
    end
  end

  it("does not match pieces of different UTF-8 characters", function()
    local fzy = require("neo-tree.sources.common.filters.filter_fzy")
    assert.is_false(fzy.has_match("é", "à©"))
  end)

  it("handles literal backslashes and regex operators on Unix", function()
    if utils.is_windows then
      return
    end
    local name = [[a\b^$|[c]*?.txt]]
    for _, cmd in ipairs({ fd, "find" }) do
      if vim.fn.executable(cmd) == 1 then
        assert.are.same({ name }, search([[\b^$|[c]*?]], { name }, { command = cmd, fzy = true }))
      end
    end
  end)

  it("returns only directories for a directory query", function()
    for _, cmd in ipairs({ fd, "find" }) do
      if cmd ~= "find" or not utils.is_windows and vim.fn.executable(cmd) == 1 then
        local opts = { command = cmd, fzy = true, mode = "directory" }
        assert.are.same({ "nested" }, search("nsd", { "nested/nested.txt" }, opts))
      end
    end
  end)

  it("applies pattern exceptions and never_show before the result limit", function()
    local glob = require("neo-tree.sources.filesystem.lib.globtopattern")
    local filters = dotfile_filters()
    filters.always_show_by_pattern = { glob.globtopattern(".env.*") }
    filters.never_show = utils.list_to_dict({ ".env.private" })
    filters.never_show_by_pattern = { glob.globtopattern(".env.temp*") }
    local names = { ".env.private", ".env.temp2", ".env.example", ".other-env" }
    assert.are.same({ ".env.example" }, search("env", names, { filters = filters }))
    assert.are.same({ ".env.example" }, search("env", names, { filters = filters, limit = 1 }))
  end)

  it("keeps fd ignore rules and the result limit when showing dotfiles", function()
    u.fs.create_dir(utils.path_join(root, ".git"))
    u.fs.write_file(utils.path_join(root, ".gitignore"), { "ignored/" })
    local filters = dotfile_filters()
    filters.hide_gitignored = true
    local names = { "src/.gitignore", "ignored/.gitignore", ".gitignore.bak" }
    assert.are.same(
      { ".gitignore", ".gitignore" },
      search("gitignore", names, { filters = filters })
    )
    assert.are.same({ ".gitignore" }, search("gitignore", names, { filters = filters, limit = 1 }))
  end)

  it("leaves hidden and visible modes alone without dotfile exceptions", function()
    local filters = { hide_dotfiles = true, always_show = utils.list_to_dict({ "file" }) }
    local names = { ".file", "file" }
    assert.are.same({ "file" }, search("file", names, { filters = filters }))
    filters.visible = true
    assert.are.same(names, search("file", names, { filters = filters }))
  end)

  it("matches Cyrillic case variants with a lowercase search", function()
    local names = { "1_тест.txt", "2_Тест.txt", "3_ТЕСТ.txt", "4_ТеСт.txt" }
    assert.are.same(names, search("тест", names))
  end)

  it("keeps ASCII substring matching case insensitive", function()
    local names = { "1_test.txt", "2_Test.txt", "3_TEST.txt", "4_TeSt.txt" }
    assert.are.same(names, search("test", names))
  end)

  it("treats regular expression characters as literal filename text", function()
    local name = "1_тест.(a+b)^$.txt"
    assert.are.same({ name }, search("тест.(a+b)^$", { name, "2_тестXaaab.txt" }))
  end)

  it("preserves explicit glob queries", function()
    local names = { "1_test.lua", "2_test.txt", "3_test.md" }
    assert.are.same({ names[1], names[2] }, search("test.{lua,txt}", names))
    assert.are.same({ names[1], names[2] }, search("test.[lt]??", names))
    assert.are.same(names, search("test.*", names))
  end)

  it("matches literal punctuation in full-path words with fd and find", function()
    local names = { "c++/界.(a).txt", "cc/界xa.txt", "c++/界xa.txt" }
    for _, cmd in ipairs({ fd, "find" }) do
      if cmd ~= "find" or not utils.is_windows and vim.fn.executable(cmd) == 1 then
        local opts = { command = cmd, full_path_words = true }
        assert.are.same({ "界.(a).txt" }, search("c++ 界.(a)", names, opts))
        assert.are.same({ "[slug].lua" }, search("app [sl", { "app/[slug].lua" }, opts))
        assert.are.same({ "[slug].lua" }, search("app *ug].l?a", {}, opts))
      end
    end
  end)

  it("preserves full-path word searches", function()
    assert.are.same(
      { "file.lua" },
      search("folder file", { "folder/file.lua" }, { full_path_words = true })
    )
  end)

  it("preserves fd smart case for uppercase queries", function()
    local names = { "1_тест.txt", "2_Тест.txt", "3_ТЕСТ.txt" }
    assert.are.same({ names[2] }, search("Тест", names))
  end)

  it("honors an explicit ignore-case option", function()
    local names = { "1_тест.txt", "2_Тест.txt", "3_ТЕСТ.txt" }
    assert.are.same(names, search("Тест", names, { find_args = { "--ignore-case" } }))
  end)

  it("honors an explicit case-sensitive option", function()
    local names = { "1_тест.txt", "2_Тест.txt", "3_ТЕСТ.txt" }
    assert.are.same({ names[1] }, search("тест", names, { find_args = { "--case-sensitive" } }))
  end)

  it("searches with find inside a folder that is itself a dotfile", function()
    if utils.is_windows or vim.fn.executable("find") == 0 then
      return
    end
    local names = { ".config/init.lua", ".config/.cache/init.lua" }
    for _, filters in ipairs({ { hide_dotfiles = true }, dotfile_filters() }) do
      for _, fzy in ipairs({ false, true }) do
        local options = {
          command = "find",
          path = utils.path_join(root, ".config"),
          filters = filters,
          fzy = fzy,
        }
        assert.are.same({ "init.lua" }, search("init", names, options))
      end
    end
  end)
end)
