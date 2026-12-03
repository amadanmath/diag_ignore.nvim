---@class diag_ignore.IgnoreSpec
---@field [1] '"prevline"'|'"endline"'
---@field [2] string
---@field [3] string|nil
---@field [4] string|nil
---@field code string|fun(diag:vim.Diagnostic):string?|nil

---Maps `diagnostic.source` to a spec; `false` disables a source.
---Sources are matched exactly first, then case-insensitively;
---`default` is used for unlisted sources.
---@alias diag_ignore.SourceMap table<string, diag_ignore.IgnoreSpec | false>

---@class diag_ignore.UserConfig
---@field ignores table<string, diag_ignore.IgnoreSpec | diag_ignore.SourceMap | false> | nil

local M = {}

---@type diag_ignore.UserConfig
M.default_config = {
  ignores = {
    python = {
      ty = { 'endline', '  # ty: ignore[', ']' },
      Ruff = { 'endline', '  # noqa: ' },
      default = { 'endline', '  # pyright: ignore[', ']' },
    },
    lua = { 'prevline', '---@diagnostic disable-next-line: ' },
  },
}

local function is_type_valid(where)
  return where == 'prevline' or where == 'endline'
end

local function is_spec(ignore)
  return type(ignore) == 'table' and type(ignore[1]) == 'string'
end

---@param ignore diag_ignore.IgnoreSpec|diag_ignore.SourceMap
---@param diag vim.Diagnostic
---@return diag_ignore.IgnoreSpec|nil
local function get_spec(ignore, diag)
  if is_spec(ignore) then
    return ignore
  end

  local spec
  local source = diag.source
  if source then
    spec = ignore[source]
    if spec == nil then
      local lower = source:lower()
      for name, s in pairs(ignore) do
        if type(name) == 'string' and name ~= 'default' and name:lower() == lower then
          spec = s
          break
        end
      end
    end
  end
  if spec == nil then
    spec = ignore.default
  end
  return spec or nil
end

local function get_code(spec, diag)
  local code_field = spec.code or 'code'
  local field_type = type(code_field)
  if field_type == 'string' then
    return diag[code_field]
  elseif field_type == 'function' then
    return code_field(diag)
  end
  return nil
end

local function notify(msg, level)
  vim.notify('diag_ignore: ' .. msg, level)
end

local function get_line(bufnr, lnum)
  return vim.api.nvim_buf_get_lines(bufnr, lnum, lnum + 1, true)[1]
end

-- Returns the start and end of the last plain-text occurrence of `needle`.
local function find_last(s, needle)
  local from, to
  local init = 1
  while true do
    local f, t = s:find(needle, init, true)
    if not f then
      return from, to
    end
    from, to = f, t
    init = f + 1
  end
end

---@param bufnr integer
---@param lnum integer 0-based line of the diagnostic
---@param spec diag_ignore.IgnoreSpec
---@param code string
local function apply_ignore(bufnr, lnum, spec, code)
  local where, prefix, suffix, joiner = unpack(spec)
  suffix = suffix or ''
  joiner = joiner or ', '

  -- Look for an existing annotation; leading whitespace of the prefix is
  -- not required to match.
  local search = (prefix:gsub('^%s+', ''))
  local target = where == 'prevline' and lnum - 1 or lnum
  local line, pto
  if target >= 0 then
    line = get_line(bufnr, target)
    _, pto = find_last(line, search)
  end

  if not pto then
    local annotation = prefix .. code .. suffix
    if where == 'prevline' then
      local indent = get_line(bufnr, lnum):match('^%s*')
      vim.api.nvim_buf_set_lines(bufnr, lnum, lnum, true, { indent .. annotation })
    else
      vim.api.nvim_buf_set_text(bufnr, lnum, #line, lnum, #line, { annotation })
    end
    return
  end

  local sfrom
  if suffix == '' then
    -- Without a suffix, the code list ends at the next comment or at the end of line.
    sfrom = line:find('%s+#', pto + 1) or (#line + 1)
  else
    sfrom = line:find(suffix, pto + 1, true)
    if not sfrom then
      notify(('existing annotation is missing "%s"'):format(suffix), vim.log.levels.ERROR)
      return
    end
  end

  local existing = line:sub(pto + 1, sfrom - 1)
  local codes = vim.split(existing, joiner, { plain = true, trimempty = true })
  for _, c in ipairs(codes) do
    if vim.trim(c) == code then
      notify(('"%s" is already ignored'):format(code), vim.log.levels.INFO)
      return
    end
  end
  table.insert(codes, code)
  vim.api.nvim_buf_set_text(bufnr, target, pto, target, sfrom - 1, { table.concat(codes, joiner) })
end

function M.diag_ignore()
  local ft = vim.bo.filetype
  local ignore = M.config.ignores[ft]
  if not ignore then
    notify(('no annotation configured for filetype "%s"'):format(ft), vim.log.levels.WARN)
    return
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  local diags = vim.diagnostic.get(bufnr, { lnum = lnum })
  if #diags == 0 then
    notify('no diagnostics on this line', vim.log.levels.INFO)
    return
  end

  -- Keep only diagnostics that can be ignored, one per annotation and code.
  local items = {}
  local seen = {}
  for _, diag in ipairs(diags) do
    local spec = get_spec(ignore, diag)
    local code = spec and get_code(spec, diag)
    if code ~= nil then
      code = tostring(code)
      seen[spec] = seen[spec] or {}
      if not seen[spec][code] then
        seen[spec][code] = true
        table.insert(items, { diag = diag, spec = spec, code = code })
      end
    end
  end
  if #items == 0 then
    notify('no matching ignore configuration for the diagnostics on this line', vim.log.levels.WARN)
    return
  end

  vim.ui.select(items, {
    prompt = 'Ignore diagnostic:',
    format_item = function(item)
      local source = item.diag.source and ('[%s] '):format(item.diag.source) or ''
      return ('%s%s [%s]'):format(source, item.diag.message, item.code)
    end,
  }, function(choice)
    if choice then
      apply_ignore(bufnr, lnum, choice.spec, choice.code)
    end
  end)
end

-- `vim.validate{...}` is deprecated since Nvim 0.11, but the replacement
-- signature does not exist before it.
local function validate(name, value, validator, optional, message)
  if vim.fn.has('nvim-0.11') == 1 then
    vim.validate(name, value, validator, optional, message)
  else
    vim.validate({ [name] = { value, validator, message or optional } })
  end
end

local function validate_spec(name, spec)
  validate(name, spec, 'table')
  validate(('%s[1] (type)'):format(name), spec[1], is_type_valid, false, '"prevline" or "endline"')
  validate(('%s[2] (prefix)'):format(name), spec[2], 'string')
  validate(('%s[3] (suffix)'):format(name), spec[3], 'string', true)
  validate(('%s[4] (joiner)'):format(name), spec[4], 'string', true)
  validate(('%s.code'):format(name), spec.code, { 'string', 'function' }, true)
end

---@param user_config diag_ignore.UserConfig|nil
function M.setup(user_config)
  user_config = user_config or {}
  M.config = vim.tbl_deep_extend('force', M.default_config, user_config)
  validate('ignores', M.config.ignores, 'table')

  -- A spec and a source map must not be merged into each other:
  -- if the user's entry has a different shape than the default, it replaces it.
  for ft, ignore in pairs(user_config.ignores or {}) do
    local default = M.default_config.ignores[ft]
    if type(ignore) == 'table' and default and is_spec(ignore) ~= is_spec(default) then
      M.config.ignores[ft] = ignore
    end
  end

  for ft, ignore in pairs(M.config.ignores) do
    local name = ('ignores.%s'):format(ft)
    if is_spec(ignore) then
      validate_spec(name, ignore)
    elseif ignore then
      validate(name, ignore, 'table')
      for source, spec in pairs(ignore) do
        if spec then
          validate_spec(('%s.%s'):format(name, source), spec)
        end
      end
    end
  end

  vim.keymap.set('n', '<Plug>(diag_ignore)', M.diag_ignore, {
    silent = true,
    desc = 'Add an ignore annotation for a diagnostic on this line',
  })
end

return M
