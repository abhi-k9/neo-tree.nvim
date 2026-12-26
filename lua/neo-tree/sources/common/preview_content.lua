local uv = vim.uv or vim.loop
local api = vim.api
local M = {}

-- A line count alone still reads a whole minified file or generated C++ line.
local max_bytes, max_lines = 64 * 1024, 200

-- A bounded read can end partway through the last UTF-8 code point.
local function trim_partial(line)
  local start = line:find("[\194-\244][\128-\191]*$")
  if start then
    local lead = line:byte(start)
    local width = lead < 224 and 2 or lead < 240 and 3 or 4
    if #line - start + 1 < width then
      return line:sub(1, start - 1)
    end
  end
  return line
end

local function read_file(path)
  local stat = uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return {}
  end
  local fd = uv.fs_open(path, "r", 0)
  if not fd then
    return {}
  end
  local data = uv.fs_read(fd, max_bytes, 0)
  uv.fs_close(fd)
  if not data or data:find("\0", 1, true) then
    return {}
  end
  local lines = {}
  data = trim_partial(data)
  local start = 1
  while start <= #data and #lines < max_lines do
    local stop = data:find("\n", start, true) or #data + 1
    lines[#lines + 1] = data:sub(start, stop - 1):gsub("\r$", "")
    start = stop + 1
  end
  return lines, stat.size
end

-- Use offsets before copying lines into Lua, even for an already loaded
-- buffer. Keep the target of a symbol preview inside the slice.
local function read_buffer(buf, row)
  local count = api.nvim_buf_line_count(buf)
  local first = math.max(0, math.min(row or 0, count - 1) - math.floor(max_lines / 2))
  local last = math.min(count, first + max_lines)
  local limit = api.nvim_buf_get_offset(buf, first) + max_bytes
  if api.nvim_buf_get_offset(buf, last) <= limit then
    return api.nvim_buf_get_lines(buf, first, last, false), first
  end
  local lo, hi = first, last
  while hi - lo > 1 do
    local mid = math.floor((lo + hi) / 2)
    if api.nvim_buf_get_offset(buf, mid) <= limit then
      lo = mid
    else
      hi = mid
    end
  end
  local col = limit - api.nvim_buf_get_offset(buf, lo)
  local lines = api.nvim_buf_get_text(buf, first, 0, lo, col, {})
  lines[#lines] = trim_partial(lines[#lines])
  return lines, first
end

---@param buf integer?
---@param path string
---@param row integer?
function M.read(buf, path, row)
  if buf and api.nvim_buf_is_loaded(buf) then
    local lines, first = read_buffer(buf, row)
    return lines,
      vim.bo[buf].filetype,
      first,
      api.nvim_buf_get_offset(buf, api.nvim_buf_line_count(buf))
  end
  local lines, size = read_file(path)
  local ft
  if #lines > 0 and size <= 1024 * 1024 and size <= 1000 * #lines then
    ft = vim.filetype.match({ filename = path, contents = lines })
  end
  return lines, ft, 0, size
end

return M
