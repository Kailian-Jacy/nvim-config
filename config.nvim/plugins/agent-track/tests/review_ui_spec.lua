-- Headless UI spec for the [review] CodeDiff review tab: subcommit pane, tree explorer,
-- Touch-Order stepping, next/prev + comment-approve keys, picker <c-q> quickfix. Needs git >= 2.38, python3, codediff.nvim.
--   nvim --headless -u NONE -i NONE -n -l config.nvim/plugins/agent-track/tests/review_ui_spec.lua
-- Env: AGENT_TRACK_CODEDIFF=<codediff.nvim checkout> (default: lazy.nvim install dir).
local api = vim.api
local here = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local PLUGIN, REPO = vim.fn.fnamemodify(here, ":h"), vim.fn.fnamemodify(here, ":h:h:h:h")
local CODEDIFF = vim.env.AGENT_TRACK_CODEDIFF or vim.fn.stdpath("data") .. "/lazy/codediff.nvim"
local AT = REPO .. "/.agents/skills/agent-track/scripts/agent_track.py"
local passed, failed = 0, 0
local function check(cond, msg) if cond then passed = passed + 1 else failed = failed + 1; io.write("FAIL: " .. msg .. "\n") end end
local function eq(a, b, msg) check(a == b, string.format("%s (expected %s, got %s)", msg, vim.inspect(b), vim.inspect(a))) end
local function wait(cond, ms) return vim.wait(ms or 5000, function() local ok, v = pcall(cond); return ok and v end, 20) end
local function sh(argv, cwd)
  local r = vim.system(argv, { cwd = cwd, text = true }):wait()
  assert(r.code == 0, table.concat(argv, " ") .. "\n" .. (r.stderr or ""))
  return vim.trim(r.stdout or "")
end
local function skip(why) io.write("SKIP: " .. why .. "\n"); os.exit(0) end

local gv = vim.system({ "git", "--version" }, { text = true }):wait().stdout or ""
local maj, min = gv:match("(%d+)%.(%d+)")
if not maj or tonumber(maj) * 100 + tonumber(min) < 238 then skip("git >= 2.38 required, found: " .. vim.trim(gv)) end
if vim.fn.isdirectory(CODEDIFF) == 0 then skip("codediff.nvim not found at " .. CODEDIFF) end
if vim.fn.executable("python3") == 0 then skip("python3 not found") end

-- Agent replica R: base + 3 subcommits written by the real CLI; human repo L: a clone of R.
local tmp = vim.fn.tempname(); local R, L = tmp .. "/R", tmp .. "/L"
vim.fn.mkdir(R .. "/src/core", "p"); vim.fn.mkdir(R .. "/src/ui", "p"); vim.fn.mkdir(R .. "/tests", "p")
local function write(path, s) local f = assert(io.open(R .. "/" .. path, "w")); f:write(s); f:close() end
sh({ "git", "init", "-q", "-b", "main", R }); sh({ "git", "config", "user.name", "t" }, R); sh({ "git", "config", "user.email", "t@t" }, R)
write("src/core/math.lua", "local M = {}\nfunction M.add(a, b) return a + b end\nreturn M\n")
write("src/ui/view.lua", "return { render = function() return 'v1' end }\n"); write("tests/basic_spec.lua", "print('ok')\n"); write("README.md", "# demo\n")
sh({ "git", "add", "-A" }, R); sh({ "git", "commit", "-qm", "base" }, R)
local function subcommit(msg, files, order)
  sh({ "python3", AT, "--no-nvim", "-C", R, "subcommit", "--session", "demo", "-m", msg, "--files", files, "--order", order or files })
end
sh({ "python3", AT, "--no-nvim", "-C", R, "init-agent", "--session", "demo" })
write("src/core/math.lua", "local M = {}\nfunction M.add(a, b) return a + b end\nfunction M.backoff(n) return 2 ^ n end\nreturn M\n")
subcommit("core: add retry backoff math with jitter and caps", "src/core/math.lua")
write("src/ui/view.lua", "return { render = function() return 'v2' end }\n"); write("tests/basic_spec.lua", "assert(true)\n")
subcommit("ui: render backoff in view", "src/ui/view.lua,tests/basic_spec.lua", "tests/basic_spec.lua,src/ui/view.lua")
write("README.md", "# demo\n\nRetry docs.\n"); subcommit("docs: describe retry", "README.md")
sh({ "git", "clone", "-q", R, L })

-- Editor: real codediff opts from lua/plugins/git.lua, local agent-track plugin, leader = <Space>.
vim.o.columns, vim.o.lines, vim.g.mapleader = 180, 45, " "
vim.opt.rtp:prepend(CODEDIFF); vim.opt.rtp:prepend(PLUGIN); vim.cmd("runtime! plugin/codediff.lua")
local cd_spec
vim.g.modules = vim.g.modules or {} -- git.lua reads vim.g.modules.svn at load time
for _, s in ipairs(dofile(REPO .. "/config.nvim/lua/plugins/git.lua")) do if s[1] == "esmuellert/codediff.nvim" then cd_spec = s end end
vim.cmd("filetype on"); if cd_spec then cd_spec.config(cd_spec, cd_spec.opts) else require("codediff").setup({}) end -- real config(): opts + autocmds
vim.cmd.cd(L)
local at, pane, rv, lc = require("agent-track").setup({ notify_on_arrival = false }), require("agent-track.pane"), require("agent-track.reviewer"), require("codediff.ui.lifecycle")
local function cur() return api.nvim_get_current_tabpage() end
local function explorer() return lc.get_explorer(cur()) end
local function map(buf, lhs) return api.nvim_buf_call(buf, function() return vim.fn.maparg(lhs, "n", false, true) end) end
local function press(buf, lhs) local m = map(buf, lhs); check(m.buffer == 1 and m.callback ~= nil, "buffer-local mapping " .. lhs .. " in buf " .. buf); if m.callback then m.callback() end end
local function diff_ready(t) -- the diff window shows rendered content, not codediff's "CodeDiff N.inline" placeholder
  local s = lc.get_session(t); local w = s and s.modified_win; if not (w and api.nvim_win_is_valid(w)) then return false end
  local b = api.nvim_win_get_buf(w); return not api.nvim_buf_get_name(b):match("CodeDiff %d+%.inline$") and api.nvim_buf_line_count(b) >= 1
end
local function opened(sha) return wait(function() local t = cur(); return vim.t[t].agent_track_sha == sha and explorer() and pane.get(t) and pane.get(t).win and diff_ready(t) end) end
local function note(repo, sha) -- latest review event (+ newest comment body) from the append-only JSONL note
  local r = vim.system({ "git", "-C", repo, "notes", "--ref=subcommits/demo", "show", sha }, { text = true }):wait()
  if r.code ~= 0 then return nil end
  local n = require("agent-track.git").parse_note(r.stdout)
  return { status = n.review and n.review.status, comment = (n.comments[#n.comments] or {}).body, comments = n.comments, raw = r.stdout }
end

-- an ft-scoped plugin map registered at startup, like lazy.nvim `{ "J", ..., ft = "rust" }` (here: lua files)
vim.api.nvim_create_autocmd("FileType", { pattern = "lua", callback = function(ev) vim.keymap.set("n", "J", "<cmd>echo 'ft J'<cr>", { buffer = ev.buf, desc = "ft-scoped J" }) end })
vim.cmd("AgentTrack attach " .. vim.fn.fnameescape(R) .. " demo")
local ar = { ok = at.list("demo").ok }
check(ar.ok, "attach local agent repo")
local items = at.list("demo").items
eq(#items, 3, "three subcommits fetched into L")
check(opened(items[1].sha), ":AgentTrack attach opens the first pending subcommit's [review] diff")
rv.close(); api.nvim_set_current_win(api.nvim_list_wins()[1])

-- 0. review picker <c-q> (its qflist action) -> quickfix list whose <CR> / :cnext open subcommit diffs.
--    Snacks is stubbed: the spec captures the picker opts and runs the action <c-q> resolves to (a real snacks
--    picker can segfault *headless* nvim intermittently; the real keypress was verified under a UI).
local home_win, home_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
local real_snacks, popts = rawget(_G, "Snacks"), nil
_G.Snacks = { picker = { pick = function(o) popts = o; return { closed = true } end } }
rv.panel({ session = "demo" }); _G.Snacks = real_snacks
check(popts and popts.actions and type(popts.actions.qflist) == "function", "review picker overrides the snacks qflist action (<c-q>)")
local rows, closed = {}, false; for i, it in ipairs(items) do rows[i] = { idx = i, _sc = it } end
popts.actions.qflist({ main = home_win, selected = function() return {} end, items = function() return rows end, close = function() closed = true end })
check(closed, "<c-q> closes the picker")
local q = vim.fn.getqflist({ title = 0, items = 0, qfbufnr = 0 })
eq(q.title, "AgentTrack [demo]", "<c-q> in the review picker builds the agent-track quickfix list"); eq(#q.items, 3, "one quickfix entry per subcommit")
eq(api.nvim_buf_get_lines(q.qfbufnr, 1, 2, false)[1]:sub(1, 11), items[2].short_sha .. "|2| ", "quickfix rows read <sha>|<index>| ...")
api.nvim_win_set_cursor(0, { 2, 0 }); api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
check(opened(items[2].sha), "<CR> on a quickfix entry opens that subcommit's [review] diff")
eq(api.nvim_win_get_buf(home_win), home_buf, "the quickfix jump window keeps its own buffer")
vim.cmd("cnext"); check(opened(items[3].sha), ":cnext (<leader>qj) steps to the next subcommit's diff")
local ph = vim.fn.bufnr("agenttrack://demo/" .. items[2].sha) -- default g:agent_track_qf_prefix
check(ph > 0 and not vim.bo[ph].buflisted and not api.nvim_buf_is_loaded(ph), "quickfix placeholder buffers stay unlisted and unloaded")
vim.g.agent_track_qf_prefix = "review://"; rv.qflist({ items[1] }, { session = "demo" }); vim.g.agent_track_qf_prefix = nil
eq(vim.fn.bufname(vim.fn.getqflist({ items = 0 }).items[1].bufnr), "review://demo/" .. items[1].sha, "quickfix prefix comes from g:agent_track_qf_prefix (options.lua)")
vim.cmd("cclose")

-- 0b. :AgentTrack list: every session with accept/reject/pending, printed and offered in a picker
local ov = at.overview()
eq(#ov.sessions, 1, "overview lists the one session"); eq(ov.sessions[1].session, "demo", "overview session name")
eq(ov.sessions[1].total, 3, "overview counts subcommits"); eq(ov.sessions[1].pending, 3, "overview counts pending")
local picked; local real_select = vim.ui.select
vim.ui.select = function(list) picked = list end
vim.cmd("messages clear"); vim.cmd("AgentTrack list --raw"); vim.ui.select = real_select
check(vim.fn.execute("messages"):find("demo%s+✓0%s+✗0%s+·3%s+%(3%)") ~= nil, ":AgentTrack list --raw prints accept/reject/pending per session")
check(picked == nil, ":AgentTrack list --raw opens no picker")
local real_snacks, popts = rawget(_G, "Snacks"), nil
local function stub_pick() _G.Snacks = { picker = { pick = function(o) popts = o; return { find = function() end } end } } end
local function rows() return popts and popts.finder() or {} end
stub_pick(); vim.cmd("messages clear"); vim.cmd("AgentTrack list"); _G.Snacks = real_snacks
check(popts and #rows() == 1 and rows()[1].text == "demo", ":AgentTrack list opens a Snacks picker of sessions")
local row = popts and table.concat(vim.tbl_map(function(c) return c[1] end, popts.format(rows()[1])), "")
eq(row, "* demo  ✓0 ✗0 ·3", "picker rows are minimal: active mark, name, ✓/✗/· counts")
check(not vim.fn.execute("messages"):find("agent-track sessions", 1, true), "the picker form does not also print the table")
-- listing (list / list --raw / an open picker) is read-only and idempotent; fetching is :AgentTrack update
sh({ "git", "update-ref", "refs/subcommits/other/agent", items[1].sha }, L); sh({ "git", "update-ref", "refs/subcommits/other/base", items[1].parent }, L)
local function repo_state()
  return table.concat({ sh({ "git", "for-each-ref", "--format=%(objectname) %(refname)" }, L), sh({ "git", "config", "--local", "--list" }, L),
    sh({ "sh", "-c", "find .git -maxdepth 3 -type f -path '*agent-track*' -exec md5sum {} + 2>/dev/null | sort" }, L),
    at.statusline(), require("agent-track.config").resolve_session() }, "\n")
end
local st0, quiet = repo_state(), api.nvim_echo; api.nvim_echo = function() end
vim.cmd("AgentTrack list --raw"); vim.cmd("AgentTrack list --raw"); api.nvim_echo = quiet
stub_pick(); vim.cmd("AgentTrack list"); _G.Snacks = real_snacks; vim.wait(300)
eq(repo_state(), st0, "list, list --raw and an open picker change no refs, config, state, statusline or active session")
-- a session that exists only on R shows up in the open picker after the background ls-remote
sh({ "git", "update-ref", "refs/subcommits/onlyremote/agent", items[1].sha }, R); sh({ "git", "update-ref", "refs/subcommits/onlyremote/base", items[1].parent }, R)
stub_pick(); vim.cmd("AgentTrack list"); _G.Snacks = real_snacks
check(wait(function() return vim.iter(rows()):any(function(x) return x.text == "onlyremote" and x._s.remote_only end) end), "remote-only sessions are added to the open picker asynchronously")
eq(table.concat(vim.tbl_map(function(c) return c[1] end, popts.format(vim.iter(rows()):find(function(x) return x.text == "onlyremote" end))), ""), "  onlyremote  (remote)", "remote-only rows are marked (remote)")
check(sh({ "git", "for-each-ref", "refs/subcommits/onlyremote" }, L) == "", "discovering a remote session fetches nothing")
-- <CR> connects: the session becomes active and is followed (watcher), then its review panel opens
local panel_for, real_panel = nil, rv.panel
rv.panel = function(o) panel_for = o and o.session end
popts.confirm({ close = function() end }, vim.iter(rows()):find(function(x) return x.text == "onlyremote" end)); rv.panel = real_panel
eq(panel_for, "onlyremote", "<CR> opens the picked session's review panel")
eq(require("agent-track.config").resolve_session(), "onlyremote", "<CR> connects: the picked session becomes active")
check(require("agent-track.watch").status("onlyremote").active, "<CR> connects: the picked session is watched")
check(sh({ "git", "for-each-ref", "refs/subcommits/onlyremote/agent" }, L) ~= "", "connecting a remote-only session fetches it")
at.connect("demo"); eq(require("agent-track.config").resolve_session(), "demo", "reconnect demo")
check(not require("agent-track.watch").status("onlyremote").active, "only one session is connected (watched) at a time")
for _, r in ipairs({ "other", "onlyremote" }) do for _, k in ipairs({ "agent", "base" }) do pcall(sh, { "git", "update-ref", "-d", "refs/subcommits/" .. r .. "/" .. k }, L) end end
for _, k in ipairs({ "agent", "base" }) do pcall(sh, { "git", "update-ref", "-d", "refs/subcommits/onlyremote/" .. k }, R) end

-- 1. explorer opens as a directory tree; pane docks directly under it in the same column
eq(require("codediff.config").options.explorer.view_mode, "tree", "git.lua makes the CodeDiff explorer a tree by default")
eq(require("codediff.config").options.diff.layout, "inline", "git.lua makes inline (unified) the default diff layout")
rv.open(1, { session = "demo" }); check(opened(items[1].sha), "subcommit #1 opens with explorer + pane")
local tab, ex, P = cur(), explorer(), pane.get()
check(wait(function() return #vim.tbl_filter(function(n) return n.data and n.data.type == "directory" end, (function()
  local out = {}; for l = 1, api.nvim_buf_line_count(ex.bufnr) do out[#out + 1] = ex.tree:get_node(l) end; return out end)()) > 0 end), "explorer renders directory nodes (tree view)")
local ep, pp = api.nvim_win_get_position(ex.winid), api.nvim_win_get_position(P.win)
local function at_bottom(w) local q = api.nvim_win_get_position(w); return q[2] == 0 and api.nvim_win_get_width(w) == vim.o.columns end
check(at_bottom(P.win) and pp[1] > ep[1] + api.nvim_win_get_height(ex.winid) - 1, "pane is a full-width bottom split (like botright copen)")
eq(api.nvim_win_get_height(P.win), 4, "pane height = header + 3 rows")
eq(vim.wo[P.win].number, false, "pane has no number column"); eq(vim.wo[P.win].winfixheight, true, "pane height is fixed")
local lines = api.nvim_buf_get_lines(P.buf, 0, -1, false)
check(lines[1]:find("^ Subcommits %(3%)") ~= nil, "pane header: " .. lines[1])
check(lines[2]:find("core: add retry", 1, true) and lines[4]:find("docs: describe retry", 1, true), "pane rows in order")
check(lines[2]:find(items[1].short_sha .. " core: add retry backoff math with jitter and caps", 1, true) ~= nil, "full width shows the sha and the whole subject")
check(lines[2]:find("^ · 1 ") ~= nil, "row starts with the review badge (no sync circle)")
check(vim.iter({ "⚡", "○", "●" }):all(function(g) return not table.concat(lines, "\n"):find(g, 1, true) end), "no ⚡ / sync circles in the pane")
local cur_rows = vim.tbl_map(function(m) return m[2] end, vim.tbl_filter(function(m) return m[4].line_hl_group ~= nil end,
  api.nvim_buf_get_extmarks(P.buf, -1, 0, -1, { details = true })))
eq(vim.inspect(cur_rows), vim.inspect({ 1 }), "only the open subcommit row is highlighted")
eq(#vim.tbl_filter(function(t) return vim.t[t].agent_track_tab end, api.nvim_list_tabpages()), 1, "single reused [review] tab")
eq(vim.t[cur()].tabname, "[review] demo", "the review tab is named [review] <session>, not by sha")

-- 2. keys exist on explorer + pane buffers; <leader>tj / <leader>tk step subcommits
for _, b in ipairs({ ex.bufnr, P.buf }) do for _, lhs in ipairs({ "<leader>tj", "<leader>tk", "]c", "[c", "<leader>tc", "<leader>ta" }) do
  check(map(b, lhs).buffer == 1, "mapping " .. lhs .. " on " .. vim.bo[b].filetype)
end end
-- single-letter review keys (the tab is read-only): present on diff + explorer, pane keeps row-based A/R/m
do local mb = api.nvim_win_get_buf(lc.get_session(cur()).modified_win); vim.wait(100)
  eq(vim.bo[mb].filetype, "lua", "review buffer has a filetype (so ft-scoped maps fire)")
  check((map(mb, "J").desc or ""):find("AgentTrack", 1, true) ~= nil, "review J wins over an ft-scoped J (FileType re-install)") end
local dbuf = api.nvim_win_get_buf(lc.get_session(cur()).modified_win)
for _, b in ipairs({ dbuf, ex.bufnr }) do for _, lhs in ipairs({ "A", "R", "m", "J", "K", "b", "c", "<D-j>", "<D-k>" }) do
  local m = map(b, lhs); check(m.buffer == 1 and (m.desc or ""):find("AgentTrack", 1, true), "single-letter " .. lhs .. " on " .. (vim.bo[b].filetype ~= "" and vim.bo[b].filetype or "diff"))
end end
for _, lhs in ipairs({ "A", "R", "m", "r" }) do check((map(P.buf, lhs).desc or "") == "AgentTrack pane", "pane row key " .. lhs) end
press(dbuf, "<D-j>"); check(opened(items[2].sha), "<D-j> opens the next subcommit")
press(api.nvim_win_get_buf(lc.get_session(cur()).modified_win), "<D-k>"); check(opened(items[1].sha), "<D-k> goes back")
local tab_b = cur(); press(explorer().bufnr, "b"); check(wait(function() return explorer().is_hidden end), "b hides the file tree")
press(api.nvim_win_get_buf(lc.get_session(tab_b).modified_win), "b"); check(wait(function() return not explorer().is_hidden end), "b shows it again")
press(api.nvim_win_get_buf(lc.get_session(tab_b).modified_win), "c"); check(wait(function() return pane.get(tab_b).win == nil end), "c hides the subcommit pane")
press(api.nvim_win_get_buf(lc.get_session(tab_b).modified_win), "c"); check(wait(function() return pane.get(tab_b).win ~= nil end), "c shows it again")
press(ex.bufnr, "<leader>tj"); check(opened(items[2].sha), "<leader>tj opens subcommit #2")
eq(#vim.tbl_filter(function(t) return vim.t[t].agent_track_tab end, api.nvim_list_tabpages()), 1, "still one [review] tab after jumping")

-- 3. Touch-Order: #2 starts at tests/basic_spec.lua (not the alphabetical first), ]f stays in the same tab
check(wait(function() return explorer().current_file_path == "tests/basic_spec.lua" end), "explorer starts at Touch-Order #1")
tab = cur(); press(api.nvim_win_get_buf(lc.get_session(cur()).modified_win), "J")
check(wait(function() return explorer().current_file_path == "src/ui/view.lua" end), "J selects Touch-Order #2 inside the explorer")
press(api.nvim_win_get_buf(lc.get_session(cur()).modified_win), "K"); check(wait(function() return explorer().current_file_path == "tests/basic_spec.lua" end), "K goes back to Touch-Order #1")
rv.next_touch_file(); check(wait(function() return explorer().current_file_path == "src/ui/view.lua" end), "]f selects Touch-Order #2 inside the explorer")
eq(cur(), tab, "]f keeps the same tab (tree + pane stay visible)")
check(pane.get(tab).win ~= nil, "pane survives ]f")
local function diff_ft(side) local s = lc.get_session(cur()); local w = s and s[side .. "_win"]; return (w and api.nvim_win_is_valid(w)) and vim.bo[api.nvim_win_get_buf(w)].filetype or nil end
check(wait(function() return diff_ft("modified") == "lua" end), "inline diff buffer keeps the file's filetype (lua)")
require("codediff.ui.view").toggle_layout(tab)
check(wait(function() return lc.get_session(tab).layout == "side-by-side" and diff_ft("original") == "lua" and diff_ft("modified") == "lua" end),
  "side-by-side codediff:// revision buffers get a filetype on both sides")
require("codediff.ui.view").toggle_layout(tab); check(wait(function() return lc.get_session(tab).layout == "inline" end), "t toggles back to inline")
press(explorer().bufnr, "<leader>tk"); check(opened(items[1].sha), "<leader>tk goes back to #1")
-- a file-only open that cannot select in place (another subcommit's tab) reopens the explorer at that file; it used to
-- run `:CodeDiff file <rev> <rev> <path>` (a codediff usage error) after closing the tab, leaving a [No Name] buffer
rv.open(items[2].sha, { session = "demo", file_only = true, touch_idx = 2 })
check(opened(items[2].sha) and wait(function() return explorer().current_file_path == "src/ui/view.lua" end), "file-only open of another subcommit lands on its Touch-Order file")
check(api.nvim_buf_get_name(0) ~= "", "the review tab never leaves you on a [No Name] buffer")
eq(#vim.tbl_filter(function(t) return vim.t[t].agent_track_tab end, api.nvim_list_tabpages()), 1, "file-only reopen still keeps one [review] tab")
rv.open(items[1].sha, { session = "demo" }); check(opened(items[1].sha), "back on #1")

-- 3b. <leader>tq line comments: select-and-comment, append-only, any number, independent of approve/reject
local orig_input = vim.ui.input
local cmt = require("agent-track.comments")
local function diff_win(side) local s = lc.get_session(cur()); return s and s[side .. "_win"] end
wait(function() local w = diff_win("modified"); return w and api.nvim_win_is_valid(w) and api.nvim_buf_line_count(api.nvim_win_get_buf(w)) >= 1 end)
local mw = diff_win("modified"); api.nvim_set_current_win(mw); local cpath = cmt.locate(mw).path
vim.ui.input = function(_, cb) cb("why this name?") end
api.nvim_win_set_cursor(mw, { 1, 0 }); press(api.nvim_win_get_buf(mw), "<leader>tq")
local nq = note(L, items[1].sha)
eq(nq and #nq.comments, 1, "<leader>tq appends one comment"); eq(nq and nq.status, nil, "a comment does not set a review status")
eq(nq and nq.comments[1].path, cpath, "comment anchors the file path"); eq(cpath, "src/core/math.lua", "the stored path is repo-relative even with the review checkout (absolute session path)"); eq(nq and nq.comments[1].line, 1, "comment anchors the cursor line")
eq(nq and nq.comments[1].side, "new", "inline window comments the new side")
check(wait(function() return #api.nvim_buf_get_extmarks(api.nvim_win_get_buf(mw), cmt.ns, 0, -1, {}) == 1 end), "comment shows as virtual text on its line")
local xm = vim.fn.maparg("<leader>tq", "x", false, true); check(xm.buffer == 1 and xm.callback ~= nil, "<leader>tq is mapped in visual mode")
local nl = api.nvim_buf_line_count(api.nvim_win_get_buf(mw))
vim.ui.input = function(_, cb) cb("this block needs a test") end
api.nvim_set_current_win(mw); api.nvim_win_set_cursor(mw, { 1, 0 })
api.nvim_feedkeys("V" .. (nl > 1 and (nl - 1) .. "j" or ""), "nx", false) -- linewise selection over lines 1..nl, then the real visual map
xm.callback()
nq = note(L, items[1].sha)
eq(#nq.comments, 2, "a second comment is appended, the first is kept"); eq(nq.comments[2].end_line, nl > 1 and nl or nil, "range comments keep end_line")
check(nq.raw:find("why this name?", 1, true) ~= nil, "earlier comment lines are never rewritten")
require("codediff.ui.view").toggle_layout(cur()) -- side-by-side creates the old-side window on re-render
wait(function() local w = diff_win("original"); return lc.get_session(cur()).layout == "side-by-side" and w and api.nvim_win_is_valid(w) end)
local ow = diff_win("original"); local oloc = ow and cmt.locate(ow)
eq(oloc and oloc.side, "old", "side-by-side left window comments the old side")
require("codediff.ui.view").toggle_layout(cur()); wait(function() return lc.get_session(cur()).layout == "inline" end)
check(wait(function() local p = pane.get(); return p and api.nvim_buf_get_lines(p.buf, 1, 2, false)[1]:find("💬2", 1, true) end), "pane row shows the comment count")

-- 3c. comment review: ids, M float on the line, pickers (<leader>mm all / <leader>mM this subcommit), dd deletes (tombstone)
nq = note(L, items[1].sha); check(nq.comments[1].id and nq.comments[2].id and nq.comments[1].id ~= nq.comments[2].id, "comments carry unique ids")
mw = diff_win("modified"); api.nvim_set_current_win(mw); api.nvim_win_set_cursor(mw, { 1, 0 }); press(api.nvim_win_get_buf(mw), "M")
local fl = vim.tbl_filter(function(w) return api.nvim_win_get_config(w).relative ~= "" end, api.nvim_tabpage_list_wins(0))
check(#fl == 1 and table.concat(api.nvim_buf_get_lines(api.nvim_win_get_buf(fl[1]), 0, -1, false), "\n"):find("why this name?", 1, true) ~= nil, "M floats the comments on the cursor line")
for _, w in ipairs(fl) do api.nvim_win_close(w, true) end
local real_snacks2, copts = rawget(_G, "Snacks"), nil
_G.Snacks = { picker = { pick = function(o) copts = o; return { closed = true } end } }
press(api.nvim_win_get_buf(mw), "<leader>mM"); _G.Snacks = real_snacks2
local crows = copts and copts.finder() or {}
eq(#crows, 2, "<leader>mM lists this subcommit's comments"); check(crows[1].text:find("why this name?", 1, true) and crows[1].text:find("#1 " .. cpath .. ":1", 1, true), "comment rows: #index path:line body")
local victim = crows[2]._x; copts.actions.delete_comment({ closed = true }, crows[2])
nq = note(L, items[1].sha)
eq(#nq.comments, 1, "dd deletes the comment (hidden)"); check(nq.raw:find(victim.c.body, 1, true) ~= nil and nq.raw:find('"t":"delete"', 1, true) ~= nil, "deletion is a tombstone; the original line stays")
check(wait(function() return #api.nvim_buf_get_extmarks(api.nvim_win_get_buf(diff_win("modified")), cmt.ns, 0, -1, {}) == 1 end), "virtual text of the deleted comment is gone")
local inbox_d = vim.json.decode(sh({ "python3", AT, "--no-nvim", "-C", L, "list", "--session", "demo", "--json" }))
eq(#inbox_d.items[1].comments, 1, "the CLI hides the tombstoned comment too")
_G.Snacks = { picker = { pick = function(o) copts = o; return { closed = true } end } }; rv.comments({ session = "demo" }); _G.Snacks = real_snacks2
check(#copts.finder() == 1, "<leader>mm lists every comment of the session (1 left)")
rv.open(items[2].sha, { session = "demo" }); check(opened(items[2].sha), "move to #2")
copts.confirm({ close = function() end }, copts.finder()[1])
check(wait(function() local sx = lc.get_session(cur()); return vim.t.agent_track_sha == items[1].sha and explorer() and explorer().current_file_path == cpath and sx and api.nvim_get_current_win() == sx.modified_win and api.nvim_win_get_cursor(0)[1] == 1 end), "<CR> on a comment opens its subcommit, focuses the diff at the file and line")

-- 4. <leader>tc: comment + approve, note reaches R, then advance to next pending
vim.ui.input = function(_, cb) cb("LGTM; rename backoff later") end
press(explorer().bufnr, "<leader>tc")
local n1 = note(L, items[1].sha)
eq(n1 and n1.status, "approved", "<leader>tc approves"); eq(n1 and n1.comment, "LGTM; rename backoff later", "<leader>tc stores the comment")
check(opened(items[2].sha), "<leader>tc advances to the next pending subcommit")
check(wait(function() local n = note(R, items[1].sha); return n and n.comment == "LGTM; rename backoff later" end), "comment pushed back to agent repo R")
local inbox = vim.json.decode(sh({ "python3", AT, "--no-nvim", "-C", R, "inbox", "--session", "demo", "--json" }))
eq(inbox.items[1].comment, "LGTM; rename backoff later", "agent inbox shows the approval comment")
check(api.nvim_buf_get_lines(pane.get().buf, 1, 2, false)[1]:find("✓", 1, true) ~= nil, "pane marks #1 approved")
vim.ui.input = function(_, cb) cb("split the test change out") end
press(api.nvim_win_get_buf(lc.get_session(cur()).modified_win), "R")
eq((note(L, items[2].sha) or {}).status, "rejected", "R rejects the open subcommit")
check(opened(items[3].sha), "R advances to the next pending subcommit")

-- 5. pane-local keys act on the row under the cursor
P = pane.get(); api.nvim_set_current_win(P.win); api.nvim_win_set_cursor(P.win, { 2, 0 }); press(P.buf, "p")
local fl = vim.tbl_filter(function(w) return api.nvim_win_get_config(w).relative ~= "" end, api.nvim_tabpage_list_wins(0))
check(#fl == 1 and table.concat(api.nvim_buf_get_lines(api.nvim_win_get_buf(fl[1]), 0, -1, false), "\n"):find("with jitter and caps", 1, true) ~= nil, "pane p shows the full (untruncated) message in a float")
for _, w in ipairs(fl) do api.nvim_win_close(w, true) end
api.nvim_set_current_win(P.win); api.nvim_win_set_cursor(P.win, { 4, 0 })
vim.ui.input = function(_, cb) cb("docs ok") end
press(P.buf, "C"); eq((note(L, items[3].sha) or {}).comment, "docs ok", "pane C comment-approves the row under cursor")
api.nvim_win_set_cursor(P.win, { 4, 0 }); press(P.buf, "<CR>"); check(opened(items[3].sha), "pane <CR> opens the row under cursor")
vim.ui.input = orig_input

-- 6. the bottom pane survives <leader>b hide/show (re-shown full-height explorer column -> back to full width); a user-closed pane stays closed
tab, ex = cur(), explorer()
require("codediff.ui.explorer").toggle_visibility(ex); vim.wait(150); check(pane.get(tab).win and at_bottom(pane.get(tab).win), "pane stays at the bottom while the explorer is hidden")
require("codediff.ui.explorer").toggle_visibility(ex)
check(wait(function() local w = pane.get(tab).win; return w and at_bottom(w) end), "pane is full width again after the explorer returns")
api.nvim_win_close(pane.get(tab).win, true); vim.wait(100)
require("codediff.ui.explorer").toggle_visibility(ex); require("codediff.ui.explorer").toggle_visibility(ex); vim.wait(200)
check(pane.get(tab).win == nil and pane.get(tab).user_closed, "user-closed pane is not resurrected")

-- 7. a new subcommit streamed from R appears in the pane of the next opened tab
write("src/ui/view.lua", "return { render = function() return 'v3' end }\n"); subcommit("ui: tidy view", "src/ui/view.lua")
local upd = at.update() -- :AgentTrack update pulls every session from the attached remote and reports the diff
check(upd.ok and #upd.changes == 1 and upd.changes[1].session == "demo" and upd.changes[1].now.total == 4, ":AgentTrack update reports the new subcommit in demo")
eq(#at.update().changes, 0, "a second :AgentTrack update reports no changes")
rv.open(4, { session = "demo" })
check(wait(function() local p = pane.get(); return p and p.win and api.nvim_buf_get_lines(p.buf, 0, 1, false)[1]:find("%(4%)") end), "pane lists the streamed 4th subcommit")
eq(api.nvim_win_get_height(pane.get().win), 5, "pane is 5 rows tall at most by default (header + 4)")
write("README.md", "# demo\n\nmore\n"); subcommit("docs: more", "README.md"); at.fetch("demo", { async = false }); rv.open(5, { session = "demo" })
check(wait(function() local p = pane.get(); return p and p.win and api.nvim_buf_get_lines(p.buf, 0, 1, false)[1]:find("%(5%)") end), "pane lists a 5th subcommit")
eq(api.nvim_win_get_height(pane.get().win), 5, "pane stays at max_height = 5 with more subcommits")
eq(api.nvim_win_get_cursor(pane.get().win)[1], 6, "the open subcommit's row is kept in view (row 6 = #5)")

at.detach("demo")
-- update fetches from every known remote; a dead one (e.g. a stale /tmp attach) is reported, not fatal
local gitm = require("agent-track.git"); local st_demo = gitm.read_state(L, "demo")
local dead = vim.fn.tempname() .. "/gone"
gitm.write_state(L, "deadsess", { remote = dead }); sh({ "git", "update-ref", "refs/subcommits/deadsess/agent", items[1].sha }, L)
local kr = at.known_remotes(L)
check(vim.tbl_contains(kr, R) and vim.tbl_contains(kr, dead) and kr[1] == st_demo.remote, "known remotes: the active session's first, then every session's")
local before_total = #at.list("demo").items
write("src/core/retry.lua", "return { attempts = 3, again = true }\n"); subcommit("core: retry again", "src/core/retry.lua")
local upd2 = at.update()
check(upd2.ok and vim.tbl_contains(upd2.remotes, R), "update succeeds through the reachable remote")
check(#upd2.failed == 1 and upd2.failed[1].remote == dead, "the dead remote is reported as failed")
check(vim.iter(upd2.changes):any(function(c) return c.session == "demo" and c.now.total == before_total + 1 end), "update still pulls the new subcommit when another remote is dead")
eq(require("agent-track.config").resolve_session(), "demo", "update never switches the active session")
for _, k in ipairs({ "agent", "state" }) do sh({ "git", "update-ref", "-d", "refs/subcommits/deadsess/" .. k }, L) end


-- J/K follow codediff's file order (= <leader>qj/qk, the tree), ]f/[f follow Touch-Order; review keys reach every buffer
vim.fn.mkdir(R .. "/nav", "p")
write("nav/a.lua", "return 'a'\n"); write("nav/m.lua", "return 'm'\n"); write("nav/z.lua", "return 'z'\n")
subcommit("nav: three files", "nav/a.lua,nav/m.lua,nav/z.lua", "nav/z.lua,nav/m.lua,nav/a.lua") -- Touch-Order reverses the tree
at.fetch("demo", { silent = true }); local navs = at.list("demo").items; local nav = navs[#navs]
rv.open(nav.sha, { session = "demo" }); check(opened(nav.sha), "open the 3-file subcommit")
local function curf() return explorer().current_file_path end
check(wait(function() return curf() == "nav/z.lua" end), "opens at Touch-Order #1 (nav/z.lua)")
local function key(lhs) local w = lc.get_session(cur()).modified_win; api.nvim_set_current_win(w); press(api.nvim_win_get_buf(w), lhs) end
local seq_j = {}; for _ = 1, 2 do local before = curf(); key("J"); wait(function() return curf() ~= before end); seq_j[#seq_j + 1] = curf() end
rv.open(nav.sha, { session = "demo" }); wait(function() return curf() == "nav/z.lua" end)
local seq_q = {}; for _ = 1, 2 do local before = curf(); require("codediff.ui.view.navigation").next_file(); wait(function() return curf() ~= before end); seq_q[#seq_q + 1] = curf() end
eq(vim.inspect(seq_j), vim.inspect(seq_q), "J visits files in the same order as <leader>qj (codediff next_file)")
check(seq_j[1] ~= "nav/m.lua", "J does not follow Touch-Order")
key("K"); check(wait(function() return curf() == seq_q[1] end), "K steps back like <leader>qk")
rv.open(nav.sha, { session = "demo" }); wait(function() return curf() == "nav/z.lua" end)
key("]f"); check(wait(function() return curf() == "nav/m.lua" end), "]f still follows Touch-Order (z -> m)")
-- switch the file from the tree (explorer focused): the new diff buffer gets the review keys right away
api.nvim_set_current_win(explorer().winid); require("codediff.ui.view.navigation").next_file(); vim.wait(300)
local nb = api.nvim_win_get_buf(lc.get_session(cur()).modified_win)
check(wait(function() return (map(nb, "J").desc or ""):find("AgentTrack", 1, true) ~= nil end), "a buffer swapped in while the tree has focus gets J/K (BufWinEnter)")
-- m outside a diff window: a subcommit-level comment instead of a warning
vim.ui.input = function(_, cb) cb("whole slice ok?") end
api.nvim_set_current_win(explorer().winid); press(explorer().bufnr, "m")
local nn = note(L, nav.sha); check(nn and #nn.comments == 1 and nn.comments[1].path == nil and nn.comments[1].body == "whole slice ok?", "m in the file tree writes a subcommit-level comment")


-- gf: the real working-tree file (where LSP attaches) opens in the previous tab at the same line; also from the tree
local home_tab = api.nvim_list_tabpages()[1]
sh({ "git", "-C", L, "fetch", "-q", R, "refs/subcommits/demo/agent:refs/subcommits/demo/agent" }); sh({ "git", "-C", L, "checkout", "-q", "--detach", "refs/subcommits/demo/agent" })
rv.open(nav.sha, { session = "demo" }); check(opened(nav.sha), "reopen the 3-file subcommit")
local rtab = cur(); local mw = lc.get_session(rtab).modified_win
eq((map(api.nvim_win_get_buf(mw), "gf").desc or ""), "Open buffer in previous tab", "diff buffer keeps codediff's own gf")
api.nvim_set_current_win(explorer().winid); vim.wait(50) -- WinEnter re-installs after codediff's async key setup
check((map(explorer().bufnr, "gf").desc or ""):find("AgentTrack", 1, true) ~= nil, "the file tree gets a gf (re-installed on focus)")
press(explorer().bufnr, "gf"); vim.wait(400)
check(cur() == home_tab and api.nvim_buf_get_name(0):sub(-#"nav/z.lua") == "nav/z.lua" and vim.bo.buftype == "", "gf from the tree opens the real file in the previous tab")
api.nvim_set_current_tabpage(rtab)


-- review checkout: opening a subcommit detaches the working tree at it; the new side is the real file (LSP territory),
-- read-only while shown; close restores the original branch; a dirty tree falls back to revision-vs-revision
sh({ "git", "checkout", "-q", "main" }, L)
rv.open(nav.sha, { session = "demo" }); check(opened(nav.sha), "open with the tree on main")
eq(sh({ "git", "rev-parse", "HEAD" }, L), nav.sha, "the working tree is checked out at the open subcommit (detached)")
local mb = api.nvim_win_get_buf(lc.get_session(cur()).modified_win)
check(vim.bo[mb].buftype == "" and api.nvim_buf_get_name(mb):sub(-#"nav/z.lua") == "nav/z.lua", "the diff's new side is the real file on disk")
eq(vim.bo[mb].modifiable, false, "the real file is read-only while shown in the review tab")
rv.close(); vim.wait(300)
eq(sh({ "git", "symbolic-ref", "--short", "HEAD" }, L), "main", "close restores the original branch")
check(vim.wait(1000, function() return vim.bo[mb].modifiable == true end), "close gives the file its modifiable back")
write_L = function(path, txt) local f = assert(io.open(L .. "/" .. path, "w")); f:write(txt); f:close() end
write_L("src/core/math.lua", "-- local edit\n")
rv.open(nav.sha, { session = "demo" }); check(opened(nav.sha), "open with a dirty tree")
eq(sh({ "git", "symbolic-ref", "--short", "HEAD" }, L), "main", "a dirty tracked tree is never checked out (auto)")
mb = api.nvim_win_get_buf(lc.get_session(cur()).modified_win)
check(vim.bo[mb].buftype ~= "" or api.nvim_buf_get_name(mb) == "", "dirty tree: revision-vs-revision diff (virtual new side)")
rv.close(); sh({ "git", "checkout", "-q", "--", "src/core/math.lua" }, L)


-- notes push never blocks the editor: a remote that takes 2s per transport must not hold review()/comment()
local slow = tmp .. "/slow-git.sh"
do local f = assert(io.open(slow, "w")); f:write("#!/bin/sh\ncase \" $*\" in *push*|*fetch*|*ls-remote*) sleep 2;; esac\nexec " .. vim.fn.exepath("git") .. " \"$@\"\n"); f:close(); vim.fn.setfperm(slow, "rwxr-xr-x") end
local cfgm = require("agent-track.config"); local real_git_cmd = cfgm.get().git_cmd; cfgm.get().git_cmd = { slow } -- every git call goes through the wrapper; only push/fetch/ls-remote sleep
local t0 = vim.uv.hrtime(); local rr = at.review(navs[1].sha, "approved", { session = "demo" }); local ms = (vim.uv.hrtime() - t0) / 1e6
check(rr.ok and rr.push_async and ms < 1000, string.format("review() returns at once while the push runs in the background (%.0f ms)", ms))
t0 = vim.uv.hrtime(); local rc = at.comment(navs[1].sha, "slow remote comment", nil, { session = "demo" }); ms = (vim.uv.hrtime() - t0) / 1e6
check(rc.ok and ms < 1000, string.format("comment() returns at once too (%.0f ms)", ms))
check(wait(function() local n = note(R, navs[1].sha); return n and n.status == "approved" and vim.iter(n.comments):any(function(c) return c.body == "slow remote comment" end) end, 15000), "both still reach R once the slow pushes finish")
-- the rejected-push path (R gained a line meanwhile -> fetch, union, re-push) must be async as well
sh({ "git", "notes", "--ref=subcommits/demo", "append", "-m", '{"t":"comment","body":"agent reply","at":1}', navs[1].sha }, R)
t0 = vim.uv.hrtime(); local rj = at.review(navs[1].sha, "rejected", { session = "demo" }); ms = (vim.uv.hrtime() - t0) / 1e6
check(rj.ok and ms < 1000, string.format("a rejected push (remote moved) retries in the background, review() still returns at once (%.0f ms)", ms))
check(wait(function() local n = note(R, navs[1].sha); return n and n.status == "rejected" and vim.iter(n.comments):any(function(c) return c.body == "agent reply" end) end, 20000), "after fetch+union+re-push R has the new status and keeps the agent's line")
cfgm.get().git_cmd = real_git_cmd

io.write(string.format("review_ui_spec: %d passed, %d failed\n", passed, failed))
vim.fn.delete(tmp, "rf"); os.exit(failed > 0 and 1 or 0)
