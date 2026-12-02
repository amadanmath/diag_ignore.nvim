---@class diag_ignore.IgnoreSpec
---@field [1] '"prevline"'|'"endline"'
---@field [2] string
---@field [3] string|nil
---@field [4] string|nil
---@field code string|fun(diag:vim.Diagnostic):string?|nil

---@class diag_ignore.FiletypeConfig
---@field default diag_ignore.IgnoreSpec|nil
---@field [string] diag_ignore.IgnoreSpec|nil

---@class diag_ignore.UserConfig
---@field ignores table<string, diag_ignore.IgnoreSpec|diag_ignore.FiletypeConfig>|nil

local M = {}

---@type diag_ignore.UserConfig
M.default_config = {
  ignores = {
    python = {
      pyright = {
        "endline",
        " # pyright: ignore[",
        "]",
      },

      ty = {
        "endline",
        " # ty: ignore[",
        "]",
      },
    },

    lua = {
      default = {
        "prevline",
        "---@diagnostic disable-next-line: ",
      },
    },
  },
}

local function is_type_valid(spec)
  return spec == "prevline" or spec == "endline"
end

local function get_code(ignore, diag)
  local code_field = ignore.code or "code"

  if type(code_field) == "string" then
    return diag[code_field]
  end

  if type(code_field) == "function" then
    return code_field(diag)
  end

  return nil
end

---@param value any
---@return boolean
local function is_ignore_spec(value)
  return type(value) == "table"
      and type(value[1]) == "string"
end

---@param diag vim.Diagnostic
---@return diag_ignore.IgnoreSpec|nil
local function get_ignore_for_diag(diag)
  local cfg = M.config.ignores[vim.bo.filetype]
  if not cfg then
    return nil
  end

  if is_ignore_spec(cfg) then
    return cfg --[[@as diag_ignore.IgnoreSpec]]
  end

  if diag.source then
    local source = diag.source:lower()

    for name, spec in pairs(cfg) do
      if type(name) == "string"
          and name ~= "default"
          and name:lower() == source then
        return spec
      end
    end
  end

  return cfg.default
end

local function validate_ignore_spec(name, spec)
  vim.validate({
    [name .. "[1]"] = {
      spec[1],
      is_type_valid,
      '"prevline" or "endline"',
    },

    [name .. "[2]"] = {
      spec[2],
      "string",
    },

    [name .. "[3]"] = {
      spec[3],
      { "string", "nil" },
    },

    [name .. "[4]"] = {
      spec[4],
      { "string", "nil" },
    },

    [name .. ".code"] = {
      spec.code,
      { "string", "function", "nil" },
    },
  })
end

local function validate_config(config)
  vim.validate({
    ignores = { config.ignores, "table" },
  })

  for ft, cfg in pairs(config.ignores) do
    if is_ignore_spec(cfg) then
      validate_ignore_spec(("ignores.%s"):format(ft), cfg)
    else
      vim.validate({
        [("ignores.%s"):format(ft)] = { cfg, "table" },
      })

      for source, spec in pairs(cfg) do
        validate_ignore_spec(
          ("ignores.%s.%s"):format(ft, source),
          spec
        )
      end
    end
  end
end

local function collect_candidates(diags)
  local ret = {}

  for _, diag in ipairs(diags) do
    if get_ignore_for_diag(diag) then
      table.insert(ret, diag)
    end
  end

  return ret
end

local function add_code(line, code, start_col, end_col, joiner)
  local current = line:sub(start_col + 1, end_col)

  local values

  if current == "" then
    values = {}
  else
    values = vim.split(current, joiner, {
      plain = true,
      trimempty = true,
    })
  end

  if code and not vim.tbl_contains(values, code) then
    table.insert(values, code)
  end

  return table.concat(values, joiner)
end

local function apply_ignore(lnum, ignore, diag)
  local where, prefix, suffix, joiner = unpack(ignore)

  suffix = suffix or ""
  joiner = joiner or ", "

  local line
  local col
  local pto
  local sfrom

  if where == "prevline" then
    if lnum > 0 then
      line = vim.api.nvim_buf_get_lines(
        0,
        lnum - 1,
        lnum,
        true
      )[1]

      _, pto = line:find(prefix, 1, true)
    end

    if pto then
      lnum = lnum - 1
    else
      line = vim.api.nvim_buf_get_lines(
        0,
        lnum,
        lnum + 1,
        true
      )[1]

      _, col = line:find("^ *")
      local indent = line:sub(1, col)

      line = indent .. prefix .. suffix

      vim.api.nvim_buf_set_lines(
        0,
        lnum,
        lnum,
        true,
        { line }
      )
    end
  else
    line = vim.api.nvim_buf_get_lines(
      0,
      lnum,
      lnum + 1,
      true
    )[1]

    _, pto = line:find(prefix, 1, true)

    if not pto then
      col = #line

      vim.api.nvim_buf_set_text(
        0,
        lnum,
        col,
        lnum,
        col,
        { prefix .. suffix }
      )

      line = line .. prefix .. suffix
    end
  end

  if not pto then
    pto = col + #prefix
  end

  if suffix == "" then
    sfrom = #line + 1
  else
    sfrom = assert(select(
      1,
      line:find(suffix, pto + 1, true)
    ))
  end

  local replacement = add_code(
    line,
    get_code(ignore, diag),
    pto,
    sfrom - 1,
    joiner
  )

  vim.api.nvim_buf_set_text(
    0,
    lnum,
    pto,
    lnum,
    sfrom - 1,
    { replacement }
  )
end

function M.diag_ignore()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1

  local diags = vim.diagnostic.get(0, {
    lnum = lnum,
  })

  if #diags == 0 then
    return
  end

  local candidates = collect_candidates(diags)

  if #candidates == 0 then
    vim.notify(
      "No matching ignore configuration",
      vim.log.levels.WARN
    )
    return
  end

  vim.ui.select(
    candidates,
    {
      prompt = "Ignore diagnostic:",

      format_item = function(diag)
        local ignore = get_ignore_for_diag(diag)

        local source = diag.source
            and ("[" .. diag.source .. "] ")
            or ""

        local code = get_code(ignore, diag)

        local codestr = code
            and (" [" .. tostring(code) .. "]")
            or ""

        return source .. diag.message .. codestr
      end,
    },

    function(choice)
      if not choice then
        return
      end

      local ignore = get_ignore_for_diag(choice)
      if not ignore then
        return
      end

      apply_ignore(lnum, ignore, choice)
    end
  )
end

---@param user_config diag_ignore.UserConfig|nil
function M.setup(user_config)
  M.config = vim.tbl_deep_extend(
    "force",
    M.default_config,
    user_config or {}
  )

  validate_config(M.config)

  vim.keymap.set(
    "n",
    "<Plug>(diag_ignore)",
    M.diag_ignore,
    {
      noremap = true,
      silent = true,
    }
  )
end

return M
