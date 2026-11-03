local git = require("gitdiff.git")

local M = {}
local api = vim.api

-- name -> { link, cterm fallback, extra attrs } ; fallback is used when termguicolors is off
-- and the linked group has no cterm colors (true for nightfox's Diff* groups). With extra
-- attrs the group copies the linked group's background instead of linking, so it can add to it.
local HL = {
   GitDiffAdded = { "Added" },
   GitDiffRemoved = { "Removed" },
   GitDiffChanged = { "Changed" },
   GitDiffRenamed = { "Changed" },
   GitDiffConflict = { "DiagnosticWarn" },
   GitDiffDir = { "Directory" },
   GitDiffDim = { "Comment" },
   GitDiffHeader = { "Title" },
   GitDiffRef = { "Constant" },
   GitDiffError = { "ErrorMsg" },
   GitDiffAdd = { "DiffAdd", { ctermbg = 22 } },
   GitDiffChange = { "DiffChange", { ctermbg = 58 } },
   GitDiffDelete = { "DiffDelete", { ctermbg = 52 } },
   GitDiffDeleteLine = { "DiffDelete", { ctermbg = 52 } },
   GitDiffText = { "DiffText", { ctermbg = 94 } },
   GitDiffArrow = { "Special" },
   GitDiffBlame = { "Comment" },
   GitDiffTextAdd ={ "DiffAdd", { ctermbg = 28 }, { bold = true, cterm = { bold = true } } },
   GitDiffTextDelete = { "DiffDelete", { ctermbg = 88 }, { strikethrough = true, cterm = { strikethrough = true } } },
   GitDiffAddSign = { "Added" },
   GitDiffChangeSign = { "Changed" },
   GitDiffDeleteSign = { "Removed" },
   GitDiffAddNr = { "Added" },
   GitDiffChangeNr = { "Changed" },
   GitDiffDeleteNr = { "Removed" },
}

local function set_highlights()
   for name, spec in pairs(HL) do
      local target = api.nvim_get_hl(0, { name = spec[1], link = false })
      if spec[3] then
         local hl = { default = true, bg = target.bg, ctermbg = target.ctermbg or spec[2].ctermbg }
         api.nvim_set_hl(0, name, vim.tbl_extend("force", hl, spec[3]))
      elseif spec[2] and not vim.o.termguicolors and not target.ctermbg then
         api.nvim_set_hl(0, name, vim.tbl_extend("force", { default = true }, spec[2]))
      else
         api.nvim_set_hl(0, name, { link = spec[1], default = true })
      end
   end
end

local function complete_refs(arg_lead)
   local refs = vim.fn.systemlist({
      "git", "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes", "refs/tags",
   })
   if vim.v.shell_error ~= 0 then
      return {}
   end
   table.insert(refs, 1, "HEAD")
   return vim.tbl_filter(function(ref)
      return vim.startswith(ref, arg_lead)
   end, refs)
end

local function complete(arg_lead, cmdline)
   local nargs = #vim.split(vim.trim(cmdline), "%s+")
   if nargs == 1 or (nargs == 2 and not cmdline:match("%s$")) then
      return complete_refs(arg_lead)
   end
   return vim.fn.getcompletion(arg_lead, "file")
end

-- path the user typed (relative to cwd, absolute, or %) -> absolute path with its folder resolved
local function abs_path(p)
   if p:match("^[%%#~$<]") then
      p = vim.fn.expand(p)
   end
   local abs = vim.fs.normalize(vim.fn.fnamemodify(p, ":p"))
   local dir = vim.fs.dirname(abs)
   return vim.fs.joinpath(vim.uv.fs_realpath(dir) or dir, vim.fs.basename(abs))
end

-- :GitDiff [ref] [file]
local function command(opts)
   local ref, file = opts.fargs[1] or "HEAD", opts.fargs[2]
   if not file then
      return require("gitdiff.tree").open(ref)
   end
   -- the repo the file is in (a submodule's, not the superproject's); cwd's if its folder is gone
   local abs = abs_path(file)
   local dir = vim.fs.dirname(abs)
   local root, err = git.root(vim.fn.isdirectory(dir) == 1 and dir or vim.fn.getcwd())
   if not root then
      return vim.notify("gitdiff: " .. (err or "not a git repository"), vim.log.levels.ERROR)
   end
   if not git.validate_ref(ref, root) then
      return vim.notify("gitdiff: unknown revision: " .. ref, vim.log.levels.ERROR)
   end
   local rel = vim.fs.relpath(root, abs)
   if not rel then
      return vim.notify("gitdiff: " .. file .. " is outside " .. root, vim.log.levels.ERROR)
   end
   require("gitdiff.file").open(ref, rel, { root = root, prev_buf = api.nvim_get_current_buf() })
end

function M.setup()
   set_highlights()
   api.nvim_create_autocmd("ColorScheme", {
      group = api.nvim_create_augroup("gitdiff.hl", { clear = true }),
      callback = set_highlights,
   })
   api.nvim_create_user_command("GitDiff", command, {
      nargs = "*",
      complete = complete,
      desc = "Diff the working tree against a ref (folder view, or one file)",
   })
   api.nvim_create_user_command("GitBlameToggle", function() require("gitdiff.blame").toggle() end, {
      desc = "Toggle blame of the cursor line (files, diff buffers, submodules)",
   })
end

return M
