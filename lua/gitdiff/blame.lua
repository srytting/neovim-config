-- current-line blame as end-of-line virtual text, for file buffers and gitdiff:// buffers
local M = {}
local api = vim.api

local ns = api.nvim_create_namespace("gitdiff.blame")
local group = api.nvim_create_augroup("gitdiff.blame", { clear = true })

M.config = {
   template = " • <author> • <date>", -- fields: <author> <date> <summary> <sha>
   uncommitted = " • Not committed yet", -- added lines, new files
   changed = " • Not committed yet (<author> • <date>)", -- edited lines; fields are the replaced line's commit
   date_format = "%m-%d-%Y",
   delay = 200, -- ms to wait after an edit before blaming again
}

M.enabled = false
local cache = {} -- buf -> { tick = changedtick blamed, lines = { [lnum] = commit }, wanted = tick queued }

-- what to blame for buf: { args, cwd, stdin, abs, lines }, or nil when buf has nothing to blame
local function target(buf)
   local src = require("gitdiff.file").source(buf)
   if src and src.rev then
      -- file deleted from the working tree: the buffer shows it as it was at rev
      return { args = { src.rev, "--", src.path }, cwd = src.root }
   end
   if not src and vim.bo[buf].buftype ~= "" then
      return
   end
   -- resolve symlinks so the path is inside the worktree git finds; running git from the
   -- file's directory makes it pick up the submodule (or nested repo) the file belongs to
   local abs = vim.uv.fs_realpath(src and src.abs or api.nvim_buf_get_name(buf))
   if not abs or vim.fn.isdirectory(abs) == 1 then
      return
   end
   local nl = vim.bo[buf].fileformat == "dos" and "\r\n" or "\n"
   local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
   local stdin = table.concat(lines, nl) .. ((vim.bo[buf].eol or vim.bo[buf].fixeol) and nl or "")
   return { args = { "--contents", "-", "--", abs }, cwd = vim.fs.dirname(abs), stdin = stdin, abs = abs, lines = lines }
end

-- cb(res) on the main loop; res.code ~= 0 when git could not run
local function blame(args, cwd, stdin, cb)
   local cmd = vim.list_extend({ "git", "--no-optional-locks", "blame", "--porcelain" }, args)
   local ok, err = pcall(vim.system, cmd, { cwd = cwd, stdin = stdin, text = true }, function(res)
      vim.schedule(function() cb(res) end)
   end)
   if not ok then
      vim.schedule(function() cb({ code = -1, stderr = tostring(err) }) end)
   end
end

-- --porcelain output -> { [final lnum] = { sha, author, time, summary } }, { [final lnum] = text }
local function parse(out)
   local lines, texts, commits, cur, lnum = {}, {}, {}, nil, nil
   for l in vim.gsplit(out, "\n", { plain = true }) do
      local sha, n = l:match("^(%x+) %d+ (%d+)")
      if l:sub(1, 1) == "\t" then
         if lnum then texts[lnum] = (l:sub(2):gsub("\r$", "")) end
      elseif sha and #sha >= 40 then
         lnum = tonumber(n)
         cur = commits[sha] or { sha = sha }
         commits[sha] = cur
         lines[lnum] = cur
      elseif cur then
         local k, v = l:match("^(%S+) ?(.*)")
         if k == "author" then
            cur.author = v
         elseif k == "author-time" then
            cur.time = tonumber(v)
         elseif k == "summary" then
            cur.summary = v
         end
      end
   end
   return lines, texts
end

local function uncommitted(c)
   return c.sha:match("^0+$") ~= nil
end

-- give uncommitted lines that replace a committed line the replaced line's commit (as .prev);
-- the k-th new line of a changed hunk replaces its k-th old line, extra new lines are additions
local function attach_previous(lines, new_text, old_lines, old_text)
   local function join(t)
      return #t > 0 and table.concat(t, "\n") .. "\n" or ""
   end
   for _, h in ipairs(vim.text.diff(join(old_text), join(new_text), { result_type = "indices" })) do
      local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
      for k = 0, math.min(ca, cb) - 1 do
         local c = lines[sb + k]
         if c and uncommitted(c) and old_lines[sa + k] then
            lines[sb + k] = { sha = c.sha, prev = old_lines[sa + k] }
         end
      end
   end
end

local function message(c)
   local function fill(template, commit)
      return (template:gsub("<(%w+)>", {
         author = commit.author or "",
         date = commit.time and os.date(M.config.date_format, commit.time) or "",
         summary = commit.summary or "",
         sha = commit.sha:sub(1, 8),
      }))
   end
   if c.prev then
      return fill(M.config.changed, c.prev)
   end
   if uncommitted(c) then
      return M.config.uncommitted
   end
   return fill(M.config.template, c)
end

local function clear(buf)
   if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_clear_namespace(buf, ns, 0, -1)
   end
end

local request

local function show()
   local buf, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
   clear(buf)
   if not M.enabled or api.nvim_get_mode().mode:find("^[iR]") then
      return
   end
   local c = cache[buf]
   if not c or c.tick ~= api.nvim_buf_get_changedtick(buf) then
      -- line numbers would be off until the new blame arrives, so show nothing meanwhile
      return request(buf)
   end
   local lnum = api.nvim_win_get_cursor(win)[1]
   local commit = c.untracked and { sha = string.rep("0", 40) } or c.lines[lnum]
   if commit then
      api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
         virt_text = { { message(commit), "GitDiffBlame" } }, virt_text_pos = "eol", hl_mode = "combine",
      })
   end
end

local function run(buf, tick)
   local c = cache[buf]
   local t = target(buf)
   if not t then
      c.tick, c.lines, c.untracked = tick, {}, nil
      return
   end
   -- false when buf was edited (or blame turned off) while git ran; blame the new text instead
   local function current()
      if cache[buf] ~= c or not api.nvim_buf_is_valid(buf) then return false end
      if api.nvim_buf_get_changedtick(buf) ~= tick then
         request(buf)
         return false
      end
      return true
   end
   local function done(lines, untracked)
      c.tick, c.lines, c.untracked = tick, lines, untracked
      if api.nvim_get_current_buf() == buf then show() end
   end
   blame(t.args, t.cwd, t.stdin, function(res)
      if not current() then return end
      if res.code ~= 0 then
         return done({}, (res.stderr or ""):find("no such path", 1, true) ~= nil or nil)
      end
      local lines = parse(res.stdout or "")
      if not (t.lines and vim.iter(pairs(lines)):any(function(_, l) return uncommitted(l) end)) then
         return done(lines)
      end
      -- uncommitted lines: find the committed lines they replaced by diffing against HEAD
      blame({ "HEAD", "--", t.abs }, t.cwd, nil, function(head)
         if not current() then return end
         if head.code == 0 then
            local old_lines, old_text = parse(head.stdout or "")
            attach_previous(lines, t.lines, old_lines, old_text)
         end
         done(lines)
      end)
   end)
end

function request(buf)
   local c = cache[buf] or {}
   cache[buf] = c
   local tick = api.nvim_buf_get_changedtick(buf)
   if c.wanted == tick then
      return
   end
   c.wanted = tick
   vim.defer_fn(function()
      if cache[buf] == c and api.nvim_buf_is_valid(buf) and api.nvim_buf_get_changedtick(buf) == tick then
         run(buf, tick)
      end
   end, c.tick and M.config.delay or 0)
end

-- forget cached blame so it is fetched again (new commits, checkouts, ...)
local function invalidate(buf)
   cache[buf] = nil
end

local function enable()
   M.enabled = true
   api.nvim_create_autocmd({ "CursorMoved", "BufEnter", "WinEnter", "TextChanged", "InsertLeave" },
      { group = group, callback = show })
   api.nvim_create_autocmd("InsertEnter", { group = group, callback = function(a) clear(a.buf) end })
   api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, { group = group, callback = function(a) clear(a.buf) end })
   api.nvim_create_autocmd({ "BufWritePost", "FocusGained" }, { group = group, callback = function(a)
      invalidate(a.buf)
      show()
   end })
   api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(a) invalidate(a.buf) end })
   show()
end

local function disable()
   M.enabled = false
   api.nvim_clear_autocmds({ group = group })
   for buf in pairs(cache) do
      clear(buf)
   end
   cache = {}
end

function M.toggle()
   if M.enabled then disable() else enable() end
end

return M
