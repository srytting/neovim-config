-- Per-project settings from `.nvim/project.toml`, found upward from the buffer.
--
--   [lsp]
--   preferred = { cpp = "gcc-lsp", c = "gcc-lsp" }   # or [["cpp", "gcc-lsp"], ...]
--
--   [format]
--   preferred = { cpp = "cpp-format" }   # a conform formatter, or a list of them
--
-- The file is plain data: it only selects among LSP configs and formatters already defined in
-- this config.
local M = {}

local cache = {} -- path -> { mtime = number, data = table }

local function read_toml(path)
   local stat = vim.uv.fs_stat(path)
   if not stat then return {} end
   local hit = cache[path]
   if hit and hit.mtime == stat.mtime.sec then return hit.data end

   local res = vim.system({
      "python3", "-I", "-c",
      "import sys, json, tomllib; json.dump(tomllib.load(open(sys.argv[1], 'rb')), sys.stdout)",
      path,
   }, { text = true }):wait()
   local ok, data = pcall(vim.json.decode, res.stdout or "")
   if res.code ~= 0 or not ok then
      vim.notify(("%s: %s"):format(path, vim.trim(res.stderr or "parse error")), vim.log.levels.WARN)
      data = {}
   end
   cache[path] = { mtime = stat.mtime.sec, data = data }
   return data
end

--- Settings table for the project containing `bufnr` ({} if none).
function M.settings(bufnr)
   local name = vim.api.nvim_buf_get_name(bufnr)
   if name == "" then return {} end
   local file = vim.fs.find(".nvim/project.toml", { path = vim.fs.dirname(name), upward = true, type = "file" })[1]
   return file and read_toml(file) or {}
end

--- filetype -> LSP config name ("gcc-lsp" and "gcc_lsp" both name the gcc_lsp config).
function M.preferred_lsps(bufnr)
   local pref = vim.tbl_get(M.settings(bufnr), "lsp", "preferred") or {}
   local pairs_list = vim.islist(pref) and pref
      or vim.iter(pref):map(function(ft, server) return { ft, server } end):totable()
   return vim.iter(pairs_list):fold({}, function(acc, pair)
      acc[pair[1]] = (pair[2]:gsub("-", "_"))
      return acc
   end)
end

--- Conform formatter names the project prefers for `filetype`, or nil to use the defaults.
--- ("cpp-format" and "cpp_format" both name the cpp_format formatter.)
function M.preferred_formatters(bufnr, filetype)
   local pref = vim.tbl_get(M.settings(bufnr), "format", "preferred", filetype)
   if pref == nil then return nil end
   return vim.iter(type(pref) == "table" and pref or { pref })
      :map(function(name) return (name:gsub("-", "_")) end)
      :totable()
end

--- A root_dir for LSP config `name` that respects the project's [lsp] preferred table.
--- If the project prefers another server for this filetype, `name` doesn't attach.
--- With `opt_in`, `name` attaches only where the project prefers it.
function M.lsp_root_dir(name, markers, opts)
   opts = opts or {}
   return function(bufnr, on_dir)
      local preferred = M.preferred_lsps(bufnr)[vim.bo[bufnr].filetype]
      local attach = preferred == name or (preferred == nil and not opts.opt_in)
      if attach then
         on_dir(vim.fs.root(bufnr, markers) or vim.uv.cwd())
      end
   end
end

return M
