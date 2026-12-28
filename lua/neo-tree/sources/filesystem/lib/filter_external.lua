local log = require("neo-tree.log")
local utils = require("neo-tree.utils")

local M = {}
local fd_supports_max_results = nil

local test_for_max_results = function(cmd)
  if fd_supports_max_results == nil then
    if cmd == "fd" or cmd == "fdfind" then
      --test if it supports the max-results option
      local test = vim.fn.system(cmd .. " this_is_only_a_test --max-depth=1 --max-results=1")
      if test:match("^error:") then
        fd_supports_max_results = false
        log.debug(cmd, "does NOT support max-results")
      else
        fd_supports_max_results = true
        log.debug(cmd, "supports max-results")
      end
    end
  end
end

local get_find_command = function(state)
  if state.find_command then
    test_for_max_results(state.find_command)
    return state.find_command
  end

  if 1 == vim.fn.executable("fdfind") then
    state.find_command = "fdfind"
  elseif 1 == vim.fn.executable("fd") then
    state.find_command = "fd"
  elseif 1 == vim.fn.executable("find") and vim.fn.has("win32") == 0 then
    state.find_command = "find"
  elseif 1 == vim.fn.executable("where") then
    state.find_command = "where"
  end

  test_for_max_results(state.find_command)
  return state.find_command
end

-- Searches in different trees can run concurrently. Direct callers without
-- a tree still share a single slot.
---@class neotree.SearchRequest
---@field job? integer|vim.SystemObj
---@field timer? uv.uv_timer_t
---@field current fun(): boolean
---@field limited? boolean
---@field fuzzy? boolean

local default_owner = {}

-- Release the handle before stopping it. Exit may already be queued, and
-- a second cancellation must never try to stop the same job again.
local function stop_job(request)
  local job = request.job
  request.job = nil
  if type(job) == "number" then
    pcall(vim.fn.jobstop, job)
  elseif job and not job:is_closing() then
    job:kill(15)
  end
end

---@param state? neotree.sources.filesystem.State
M.cancel = function(state)
  local owner = state or default_owner
  local request = owner._search
  if not request then
    return
  end
  -- Invalidate first. Neovim may still deliver buffered output and on_exit.
  owner._search = nil
  if request.timer and not request.timer:is_closing() then
    request.timer:close()
  end
  stop_job(request)
end

-- A query can be replaced while waiting for input, reading results or
-- waiting for a scheduled render. Equal search strings need not be the same
-- request (for example, typing, deleting and retyping the last character).
---@param state? neotree.sources.filesystem.State
M.begin = function(state)
  M.cancel(state)
  local owner = state or default_owner
  local buf, win, path, term = owner.bufnr, owner.winid, owner.path, owner.search_pattern
  ---@type neotree.SearchRequest
  local request
  request = {
    current = function()
      return owner._search == request
        and not owner.disposed
        and owner.path == path
        and owner.search_pattern == term
        and owner.bufnr == buf
        and owner.winid == win
    end,
  }
  owner._search = request
  if buf and owner._search_buffer ~= buf then
    owner._search_buffer = buf
    vim.api.nvim_create_autocmd("BufWinLeave", {
      buffer = buf,
      once = true,
      callback = function()
        if owner._search_buffer == buf then
          owner._search_buffer = nil
          M.cancel(state)
        end
      end,
    })
  end
  return request
end

-- Reaching a result limit completes this search successfully. An insert
-- callback may have already started another search on the same tree.
local function finish(request)
  if request.current() and request.job then
    request.limited = true
    stop_job(request)
  end
end

-- Channel callbacks may split a filename between chunks. Each stream has
-- its own partial line, including a possible unterminated final line at EOF.
local function read_lines(consume)
  local partial = ""
  return function(_, data)
    local eof = #data == 1 and data[1] == ""
    data[1] = partial .. data[1]
    partial = eof and "" or data[#data]
    for i = 1, eof and 1 or #data - 1 do
      local line = data[i]:gsub("\r$", "")
      if line ~= "" and consume(line) == false then
        break
      end
    end
  end
end

-- On Windows jobstart runs where.exe without the editor's console code
-- page. A filename such as 界面.txt can arrive as ??.txt, before scoring.
-- vim.system keeps the console encoding. Feed its chunks through the same
-- line reader and schedule all three callbacks in delivery order.
local function start_where(argv, opts)
  local function stream(callback)
    return vim.schedule_wrap(function(_, data)
      callback(nil, data and vim.split(data, "\n", { plain = true }) or { "" })
    end)
  end
  return vim.system(
    argv,
    {
      cwd = opts.cwd,
      stdout = stream(opts.on_stdout),
      stderr = stream(opts.on_stderr),
    },
    vim.schedule_wrap(function(result)
      opts.on_exit(nil, result.code)
    end)
  )
end

---@class neotree.FileKind
---@field file boolean?
---@field directory boolean?
---@field symlink boolean?
---@field socket boolean?
---@field pipe boolean?
---@field executable boolean?
---@field empty boolean?
---@field block boolean? Only for `find`
---@field character boolean? Only for `find`

---@class neotree.SearchIgnore
---@field dotfiles? boolean
---@field gitignore? boolean
---@field keep_dotfile? fun(path: string, name: string): boolean

local function get_search_ignore(filters, directory_only)
  ---@type neotree.SearchIgnore
  local ignore = {
    dotfiles = not filters.visible and filters.hide_dotfiles,
    gitignore = not filters.visible and filters.hide_gitignored,
  }
  if not ignore.dotfiles or directory_only then
    return ignore
  end

  local always = filters.always_show or {}
  local patterns = filters.always_show_by_pattern or {}
  local has_exceptions = next(patterns) ~= nil
  for name, enabled in pairs(always) do
    if enabled and type(name) == "string" and name:sub(1, 1) == "." then
      has_exceptions = true
      break
    end
  end
  if has_exceptions then
    local never = filters.never_show or {}
    ignore.keep_dotfile = function(path, name)
      if never[name] or utils.is_filtered_by_pattern(filters.never_show_by_pattern, path, name) then
        return false
      end
      return always[name] or utils.is_filtered_by_pattern(patterns, path, name)
    end
  end
  return ignore
end

local function escape_regex(term)
  return (term:gsub("([\\.^$|?*+(){}%[%]])", "\\%1"))
end

---filter_files_external
-- Spawns a filter command based on `cmd`
---@param cmd string Command to execute. Use `get_find_command` most times.
---@param path string Base directory to start the search.
---@param glob string | nil If not nil, do glob search. Take precedence on `regex`
---@param regex string | nil If not nil, do regex search if command supports. if glob ~= nil, ignored
---@param full_path boolean If true, search agaist the absolute path
---@param kind neotree.FileKind | nil Return only true filetypes. If nil, all are returned.
---@param ignore neotree.SearchIgnore If true, ignored from result. Default: false
---@param limit? integer Maximum number of results. nil will return everything.
---@param find_args? string[] | table<string, string[]> Any additional options passed to command if any.
---@param on_insert? fun(err: string?, line: string): any Executed for each line of stdout and stderr.
---@param on_exit? fun(return_val: number): any Runs only for the current search.
---@param request? neotree.SearchRequest
M.filter_files_external = function(
  cmd,
  path,
  glob,
  regex,
  full_path,
  kind,
  ignore,
  limit,
  find_args,
  on_insert,
  on_exit,
  request
)
  request = request or M.begin()
  if glob and regex then
    log.at.warn.format(
      "both glob and regex are set. glob will take precedence. glob: %s, regex: %s",
      glob,
      regex
    )
  end
  ignore = ignore or {}
  kind = kind or {}
  limit = limit or math.huge -- math.huge == no limit
  local file_kind_map = {
    file = "f",
    directory = "d",
    symlink = "l",
    socket = "s",
    pipe = "p",
    executable = "x", -- only for `fd`
    empty = "e", -- only for `fd`
    block = "b", -- only for `find`
    character = "c", -- only for `find`
  }

  local args = {}
  local function append(...)
    for _, v in pairs({ ... }) do
      if v ~= nil then
        args[#args + 1] = v
      end
    end
  end

  local function append_find_args()
    if find_args then
      if type(find_args) == "string" then
        append(find_args)
      elseif type(find_args) == "table" then
        if find_args[1] then
          append(unpack(find_args))
        elseif find_args[cmd] then
          append(unpack(find_args[cmd])) ---@diagnostic disable-line
        end
      elseif type(find_args) == "function" then
        args = find_args(cmd, path, glob, args)
      end
    end
  end

  local function failed(message)
    if request.current() and on_insert then
      on_insert(message, message)
    end
    if request.current() and on_exit then
      on_exit(-1)
    end
  end

  if cmd == "fd" or cmd == "fdfind" then
    if ignore.keep_dotfile then
      -- Let individual dotfiles reach the filter without descending into hidden trees.
      append("--hidden", "--exclude", ".*/")
    elseif not ignore.dotfiles then
      append("--hidden")
    end
    if not ignore.gitignore then
      append("--no-ignore")
    end
    append("--color", "never")
    if request.fuzzy then
      -- Match fzy's case folding. Explicit find_args still take precedence.
      append("--ignore-case")
    end
    -- Rejected dotfiles must not consume the result limit.
    if fd_supports_max_results and not ignore.keep_dotfile then
      if 0 < limit and limit < math.huge then
        append("--max-results", limit)
      end
      limit = math.huge
    end
    for k, v in pairs(kind) do
      if v and file_kind_map[k] ~= nil then
        append("--type", k)
      end
    end
    if full_path then
      append("--full-path")
      if glob ~= nil then
        -- Words are filename text, not fragments of an fd regex.
        regex = escape_regex(glob):gsub("\\%*", ".*"):gsub("\\%?", "."):gsub(" +", ".*")
        glob = nil
      end
    end
    if glob ~= nil then
      append("--glob")
    end
    append_find_args()
    append("--", glob or regex or "")
    append(path)
  elseif cmd == "find" then
    -- The dotfile filter must not prune the search root itself.
    append(path, "-mindepth", "1")
    local file_kinds = {}
    for k, v in pairs(kind) do
      if v and file_kind_map[k] ~= nil then
        file_kinds[#file_kinds + 1] = file_kind_map[k]
      end
    end
    if ignore.dotfiles then
      if ignore.keep_dotfile then
        append("-type", "d")
      end
      append("-name", ".*", "-prune", "-o")
    end
    if #file_kinds > 0 then
      append("-type", table.concat(file_kinds, ","))
    end
    if kind.empty then
      append("-empty")
    end
    if kind.executable then
      append("-executable")
    end
    if request.fuzzy then
      -- Works on BSD find too, which has no GNU -regextype option.
      append("-ipath", glob)
    elseif glob ~= nil and not full_path then
      append("-iname", glob)
    elseif glob ~= nil and full_path then
      -- -ipath also works on BSD find. Keep * and ? as wildcards.
      local pattern = glob:gsub("([\\%[%]])", "\\%1"):gsub(" +", "*")
      append("-ipath", pattern)
    elseif regex ~= nil then
      append("-regextype", "sed", "-regex", regex)
    end
    append("-print")
    append_find_args()
  elseif cmd == "where" then
    append_find_args()
    -- where.exe rejects forward slashes in /r roots. The job already
    -- starts in path and where returns absolute names for ".".
    append("/r", ".", glob or regex)
  else
    return failed("No supported search command found (fd, fdfind, find or where)")
  end

  -- Job IDs and system handles belong to this invocation. Never signal a
  -- cached PID or cancel whichever search runs next.
  if not request.current() then
    return
  end
  local item_count = 0
  local function consume(line, err)
    if not request.current() or request.limited then
      return false
    end
    if not on_insert or item_count >= limit then
      return
    end
    if not err and ignore.keep_dotfile then
      local _, name = utils.split_path(line)
      if name and name:sub(1, 1) == "." and not ignore.keep_dotfile(line, name) then
        return
      end
    end
    on_insert(err, line)
    if not err then
      item_count = item_count + 1
      if item_count == limit then
        finish(request)
      end
    end
  end

  local start = cmd == "where" and utils.is_windows and vim.system and start_where
    or vim.fn.jobstart
  local ok, id = pcall(start, vim.list_extend({ cmd }, args), {
    cwd = path,
    on_stdout = read_lines(consume),
    on_stderr = read_lines(function(line)
      return consume(line, line)
    end),
    on_exit = function(_, code)
      request.job = nil
      if request.current() and on_exit then
        on_exit(request.limited and 0 or code)
      end
    end,
  })
  if ok and (type(id) == "table" or id > 0) then
    request.job = id
  else
    -- A missing executable can raise E475 instead of returning -1.
    failed("Could not start filesystem search: " .. cmd .. " (" .. tostring(id) .. ")")
  end
end

-- Each word is an independent subsequence. Filtering on one long word
-- keeps repeats without imposing an order between words. fzy checks all
-- terms, including punctuation omitted from find's locale-dependent glob.
local function fuzzy_pattern(cmd, word)
  if cmd == "where" then
    -- where /r matches basenames with DOS wildcards, never full paths.
    return "*", nil
  end
  local chars = {}
  for char in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    if cmd == "find" then
      if char:match("^[%w_%-%.]$") then
        chars[#chars + 1] = char
      end
    else
      chars[#chars + 1] = char:gsub("([\\.^$|?*+(){}%[%]])", "\\%1")
    end
  end
  if cmd == "find" then
    return "*" .. table.concat(chars, "*") .. "*", nil
  end
  return nil, table.concat(chars, ".*")
end

local function fzy_sort_get_total_score(terms, path)
  local fzy = require("neo-tree.sources.common.filters.filter_fzy")
  if #terms == 0 then
    return nil
  end
  if path:find("[\128-\255]") then
    path = vim.fn.tolower(path)
  end
  local total_score = 0
  for _, term in ipairs(terms) do
    if not fzy.has_match(term, path) then
      return nil
    end
    local score = fzy.score(term, path)
    if score == fzy.get_score_min() then
      return nil
    end
    total_score = total_score + score
  end
  return total_score
end

local function modify_parent_scores(result_scores, path, score)
  local parent, _ = utils.split_path(path)
  while parent ~= nil do -- back propagate the score to its ancesters
    if score > (result_scores[parent] or -math.huge) then
      result_scores[parent] = score
      parent, _ = utils.split_path(parent)
    else
      break
    end
  end
end

---@param state neotree.State
M.fzy_sort_files = function(opts, state)
  local request = opts.request or M.begin()
  state = state or {}
  local filters = opts.filtered_items
  local limit = opts.limit or 100
  local full_path_words = opts.find_by_full_path_words
  local fuzzy_finder_mode = opts.fuzzy_finder_mode
  local cmd = get_find_command(state)
  local pwd = utils.is_windows and utils.windowize_path(opts.path) or opts.path
  if pwd:sub(-1) ~= utils.path_separator then
    pwd = pwd .. utils.path_separator
  end
  local terms, longest = {}, ""
  for term in opts.term:gmatch("%S+") do
    terms[#terms + 1] = vim.fn.tolower(term)
    if #term > #longest then
      longest = term
    end
  end
  request.fuzzy = true
  local glob, regex = fuzzy_pattern(cmd, longest)

  local result_counter = 0
  local scores = {}
  state.fzy_sort_result_scores = scores
  local function on_insert(err, path)
    if err then
      opts.on_insert(err, path)
    else
      local relative_path = path
      if not full_path_words and path:sub(1, #pwd) == pwd then
        relative_path = path:sub(#pwd + 1)
      end
      local score = fzy_sort_get_total_score(terms, relative_path)
      -- A valid match can have a zero or negative gap score.
      if score then
        scores[path] = score
        result_counter = result_counter + 1
        modify_parent_scores(scores, path, score)
        opts.on_insert(nil, path)
        if result_counter >= limit then
          finish(request)
        end
      end
    end
  end

  M.filter_files_external(
    cmd,
    pwd,
    glob,
    regex,
    true,
    { directory = fuzzy_finder_mode == "directory", file = fuzzy_finder_mode ~= "directory" },
    get_search_ignore(filters, fuzzy_finder_mode == "directory"),
    nil,
    opts.find_args,
    on_insert,
    opts.on_exit,
    request
  )
end

M.find_files = function(opts)
  local request = opts.request or M.begin()
  local filters = opts.filtered_items
  local full_path_words = opts.find_by_full_path_words
  local regex, glob = nil, nil
  local fuzzy_finder_mode = opts.fuzzy_finder_mode
  local find_command = get_find_command(opts)

  if
    (find_command == "fd" or find_command == "fdfind")
    and not full_path_words
    and not opts.term:find("[*?%[%]{}\\]")
  then
    -- fd's glob mode only folds ASCII case; regex mode supports Unicode.
    regex = escape_regex(opts.term)
  else
    glob = opts.term
    if glob:sub(1) ~= "*" then
      glob = "*" .. glob
    end
    if glob:sub(-1) ~= "*" then
      glob = glob .. "*"
    end
  end

  M.filter_files_external(
    find_command,
    opts.path,
    glob,
    regex,
    full_path_words,
    { directory = fuzzy_finder_mode == "directory" },
    get_search_ignore(filters, fuzzy_finder_mode == "directory"),
    opts.limit or 200,
    opts.find_args,
    opts.on_insert,
    opts.on_exit,
    request
  )
end

return M
