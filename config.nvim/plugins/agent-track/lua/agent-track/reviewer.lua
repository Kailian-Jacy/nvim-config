local M = {}
local EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local BUILTIN_SELECT, BUILTIN_INPUT = vim.ui.select, vim.ui.input
local BADGE = { approved = "✓", rejected = "✗", stale = "~", pending = "·" }
local HL = { approved = "AgentTrackApproved", rejected = "AgentTrackRejected", stale = "AgentTrackStale", pending = "AgentTrackPending" }
local DEF_HL = { AgentTrackComment = "DiagnosticVirtualTextInfo", AgentTrackApproved = "DiagnosticOk", AgentTrackRejected = "DiagnosticError", AgentTrackStale = "DiagnosticWarn", AgentTrackPending = "Comment", AgentTrackSynced = "DiagnosticOk", AgentTrackConflict = "DiagnosticError" }
-- The review tab is read-only, so single letters are free: A accept, R reject, m comment, J/K file, <D-j>/<D-k> subcommit,
-- b file tree, c subcommit pane. The <leader>t* keys stay as aliases.
local DEF_KEYS = { next_subcommit = { "<D-j>", "<leader>tj", "]c" }, prev_subcommit = { "<D-k>", "<leader>tk", "[c" },
  next_file = "J", prev_file = "K", next_touch_file = "]f", prev_touch_file = "[f",
  approve = { "A", "<leader>ta" }, approve_comment = "<leader>tc", approve_prefix = "<leader>tA", reject = { "R", "<leader>tx" },
  sync = "<leader>ts", panel = "<leader>tp", comment = { "m", "<leader>tq" }, toggle_explorer = "b", toggle_pane = "c", open_source = "gf",
  show_comments = "M", comments = "<leader>mm", comments_here = "<leader>mM" }
local S = { session = nil, root = nil, tab = nil, sha = nil, index = 0, touch_idx = 1, co = nil, ro = {} } -- co: { root, sha, orig = { sha, branch } }
local function track() return require("agent-track") end
local function pane() return require("agent-track.pane") end
local function get_cfg()
  local ok, t = pcall(track); local c = ok and t.get_config and t.get_config() or {}; local r = c.reviewer or {}
  return { tab_prefix = r.tab_prefix or "[review] ", reuse_tab = r.reuse_tab ~= false, checkout = r.checkout or "auto", keymaps = vim.tbl_extend("force", DEF_KEYS, r.keymaps or {}) }, c
end
local function ask(p, cb) if #vim.api.nvim_list_uis() > 0 or vim.ui.input ~= BUILTIN_INPUT then return vim.ui.input({ prompt = p }, cb) end; cb("") end
local function check(r) if type(r) == "table" and r.ok == false and r.error then vim.notify("agent-track: " .. r.error, vim.log.levels.WARN) end; return r end
local function rev_badge(it) return (it.review_status == "approved" and it.review_via == "prefix") and "✓*" or (BADGE[it.review_status] or "·") end
local function ordered_files(it)
  local out, seen = {}, {}
  local function add(p) p = vim.trim(tostring(p or "")); if p ~= "" and not seen[p] then seen[p], out[#out + 1] = true, p end end
  for _, p in ipairs((it and it.touch_order) or {}) do add(p) end
  for _, f in ipairs((it and it.files) or {}) do add(type(f) == "table" and f.path or f) end
  return out
end
local function touch_str(f) return #f == 0 and "" or string.format("  [Touch: %s%s]", table.concat(vim.list_slice(f, 1, 3), ", "), #f > 3 and (" +" .. (#f - 3)) or "") end
local function format_row(it)
  return string.format("%s %d. %s %s%s", rev_badge(it), it.index or 0, it.short_sha or (it.sha and it.sha:sub(1, 7)) or "?", it.subject or "", touch_str(ordered_files(it)))
end
local function qf_prefix() return vim.g.agent_track_qf_prefix or "agenttrack://" end -- set in lua/config/options.lua; entries are <prefix><session>/<sha>
local function qf_text(info) -- rows read like any other list: <sha>|<index>| <status> <subject>  [Touch: ...]
  local what = { id = info.id, items = 0 }
  local list, out = (info.quickfix == 1 and vim.fn.getqflist(what) or vim.fn.getloclist(info.winid, what)).items or {}, {}
  for i = info.start_idx, info.end_idx do
    local e = list[i] or {}; out[#out + 1] = string.format("%s|%d| %s", (vim.fn.bufname(e.bufnr or 0):match("/(%x+)$") or ""):sub(1, 7), e.lnum or 0, e.text or "")
  end
  return out
end
local function summary_title(res)
  local items, syn, app, pend, rej = res.items or {}, 0, 0, 0, 0
  for _, it in ipairs(items) do
    syn, app, rej = syn + (it.synced and 1 or 0), app + (it.review_status == "approved" and 1 or 0), rej + (it.review_status == "rejected" and 1 or 0)
    pend = pend + ((it.review_status == "pending" or it.review_status == "stale") and 1 or 0)
  end
  local rem = res.remote and (" <- " .. vim.fn.fnamemodify(res.remote, ":t")) or ""
  return string.format("AgentTrack [%s%s] synced %d/%d | approved %d | pending %d | rejected %d", res.session or "default", rem, syn, #items, app, pend, rej)
end
local function fetch_list(session)
  local res = track().list(session or S.session) or { ok = false, items = {} }
  if res.session then S.session = res.session end
  if res.root then S.root = res.root end
  S.items = res.items
  return res
end
local function resolve_item(items, target)
  if target == nil or target == "" then
    for i, it in ipairs(items) do if it.review_status == "pending" or it.review_status == "stale" then return it, i end end
    return items[#items], #items
  end
  if type(target) == "number" then return items[target], target end
  local s, n = tostring(target), tonumber(target)
  for i, it in ipairs(items) do if it.sha == s or it.short_sha == s or it.subcommit_id == s or (#s >= 4 and (it.sha or ""):sub(1, #s) == s) then return it, i end end
  return n and items[n] or nil, n or 0
end
local function git_diff(parent, sha)
  local argv = vim.deepcopy((select(2, get_cfg())).git_cmd or { "git" })
  if S.root and S.root ~= "" then vim.list_extend(argv, { "-C", S.root }) end
  local r = vim.system(vim.list_extend(argv, { "diff", "--no-color", parent, sha }), { text = true }):wait()
  return (r.code == 0 and r.stdout) or ""
end
local function close_prev_tab(keep)
  local t = S.tab
  if t and t ~= keep and not S.in_place and vim.api.nvim_tabpage_is_valid(t) and #vim.api.nvim_list_tabpages() > 1 then
    vim.api.nvim_set_current_tabpage(t); vim.cmd("silent! tabclose")
    if keep and vim.api.nvim_tabpage_is_valid(keep) then vim.api.nvim_set_current_tabpage(keep) end
    if S.tab == t then S.tab = nil end
  end
end
local OPS = {
  approve = function(t, sha, s, cb) if sha then check(t.review(sha, "approved", { session = s, async_push = true })); cb() end end,
  approve_comment = function(t, sha, s, cb) if sha then ask("Approve comment: ", function(r) if r ~= nil then check(t.review(sha, "approved", { comment = r, session = s, async_push = true })); cb() end end) end end,
  approve_prefix = function(t, sha, s, cb) if sha then check(t.review(sha, "approved", { prefix = true, session = s, async_push = true })); cb() end end,
  clear = function(t, sha, s, cb) if sha then check(t.review(sha, "pending", { comment = "", session = s, async_push = true })); cb() end end,
  reject = function(t, sha, s, cb) if sha then ask("Reject reason (optional): ", function(r) if r ~= nil then check(t.review(sha, "rejected", { comment = r, session = s, async_push = true })); cb() end end) end end,
  sync = function(t, _, s, cb) check(t.apply("approved", { session = s })); cb() end,
  sync_prefix = function(t, sha, s, cb) if sha then check(t.apply(sha, { session = s })); cb() end end,
  undo = function(t, _, s, cb) check(t.undo(s)); cb() end, fetch = function(t, _, s, cb) check(t.fetch(s)); cb() end,
}
local function run_op(op, sha, s, cb) OPS[op](track(), sha, s, cb or function() end) end
-- Review-mode checkout: switch the working tree to the subcommit (detached), so the diff's new side is the real file
-- on disk and LSP/treesitter work there. Only when the tracked tree is clean (untracked files are fine); otherwise the
-- revision-vs-revision diff is used. The original branch/commit is restored on close/detach.
local function checkout_for(it, mode)
  local g = require("agent-track.git"); local root = S.root
  if mode == "never" or not root or not it or not it.sha then return false end
  local head = g.head_info(root)
  if head.sha == it.sha then S.co = S.co or { root = root, sha = it.sha, orig = { sha = it.sha } }; S.co.sha = it.sha; return true end
  if g.worktree_dirty(root) then
    if mode == "always" then vim.notify("agent-track: working tree has tracked changes; not checking out " .. (it.short_sha or it.sha:sub(1, 7)), vim.log.levels.WARN) end
    return false
  end
  local orig = (S.co and S.co.root == root) and S.co.orig or { sha = head.sha, branch = head.branch }
  local r = g.checkout_detached(root, it.sha)
  if not r.ok then vim.notify("agent-track: checkout failed: " .. vim.trim(r.stderr), vim.log.levels.WARN); return false end
  S.co = { root = root, sha = it.sha, orig = orig }
  return true
end
local function restore_checkout()
  local co = S.co; if not co then return end
  S.co = nil
  local g = require("agent-track.git")
  if g.rev_parse(co.root, "HEAD") ~= co.sha then return end -- the user moved HEAD themselves: leave it
  local target = co.orig.branch or co.orig.sha; if not target or target == co.sha then return end
  local r = g.checkout_ref(co.root, target)
  if not r.ok then vim.notify("agent-track: could not restore " .. target .. ": " .. vim.trim(r.stderr), vim.log.levels.WARN) end
end
M.restore_checkout = restore_checkout
local function restore_ro(only_buf) -- give real-file buffers their 'modifiable' back once no review-tab window shows them
  for buf, was in pairs(S.ro) do
    if only_buf == nil or buf == only_buf then
      local shown = false
      for _, w in ipairs(vim.api.nvim_buf_is_valid(buf) and vim.fn.win_findbuf(buf) or {}) do
        local t = vim.api.nvim_win_get_tabpage(w); if vim.api.nvim_tabpage_is_valid(t) and vim.t[t].agent_track_tab then shown = true end
      end
      if not shown then if vim.api.nvim_buf_is_valid(buf) then vim.bo[buf].modifiable = was end; S.ro[buf] = nil end
    end
  end
end
local function codediff_gf(buf) -- codediff's own buffer-local gf ("Open buffer in previous tab"), if this buffer has it
  local m = vim.api.nvim_buf_call(buf, function() return vim.fn.maparg("gf", "n", false, true) end)
  return (m.buffer == 1 and m.callback and (m.desc or ""):find("previous tab", 1, true)) and m.callback or nil
end
local function is_diff_buf(buf) -- a buffer shown as one of the two diff sides of the tab's CodeDiff session
  local okl, lc = pcall(require, "codediff.ui.lifecycle"); if not okl then return false end
  local s = lc.get_session(vim.api.nvim_get_current_tabpage()); if not s then return false end
  return buf == s.original_bufnr or buf == s.modified_bufnr
end
local function install_buf_keymaps(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype == "prompt" or (vim.bo[buf].filetype or ""):find("^snacks_") then return end
  local km, refresh = (get_cfg()).keymaps, function() if S.sha then M.open(S.sha, { session = S.session }) end end
  local function advance() -- after approving: open the next pending/stale subcommit, else re-open the current one
    local items = fetch_list(S.session).items or {}
    for step = 1, #items do local it = items[((S.index - 1 + step) % #items) + 1]; if it.review_status == "pending" or it.review_status == "stale" then return M.open(it.sha, { session = S.session }) end end
    refresh()
  end
  local acts = {
    next_subcommit = M.next_subcommit, prev_subcommit = M.prev_subcommit, next_touch_file = M.next_touch_file, prev_touch_file = M.prev_touch_file,
    -- J/K: codediff's own file navigation, i.e. the explorer order of <leader>qj/qk (]f/[f follow Touch-Order)
    next_file = function() pcall(function() require("codediff.ui.view.navigation").next_file() end) end,
    prev_file = function() pcall(function() require("codediff.ui.view.navigation").prev_file() end) end,
    approve = function() run_op("approve", S.sha, S.session, advance) end, approve_comment = function() run_op("approve_comment", S.sha, S.session, advance) end,
    approve_prefix = function() run_op("approve_prefix", S.sha, S.session, refresh) end, reject = function() run_op("reject", S.sha, S.session, advance) end,
    panel = function() M.panel({ session = S.session }) end,
    comment = function() M.comment_here() end,
    toggle_explorer = function()
      local okl, lc = pcall(require, "codediff.ui.lifecycle"); local ex = okl and lc.get_explorer(vim.api.nvim_get_current_tabpage()) or nil
      if ex then require("codediff.ui.explorer").toggle_visibility(ex) end
    end,
    toggle_pane = function() pane().toggle(vim.api.nvim_get_current_tabpage()) end,
    open_source = function() M.open_source() end,
    show_comments = function() M.show_comments() end,
    comments = function() M.comments({ session = S.session }) end,
    comments_here = function() M.comments({ session = S.session, sha = vim.t.agent_track_sha }) end,
    sync = function()
      local app = vim.iter(fetch_list(S.session).items or {}):any(function(x) return x.review_status == "approved" end)
      run_op(app and "sync" or "sync_prefix", S.sha, S.session, refresh)
    end,
  }
  -- in the pane, the single-letter A/R/m act on the row under its cursor (pane.lua); their <leader> aliases stay
  local is_pane = vim.bo[buf].filetype == "agent-track-pane"
  local ROW = { approve = true, reject = true, comment = true }
  for name, fn in pairs(acts) do -- each keymap option is one lhs or a list of lhs
    for _, lhs in ipairs(type(km[name]) == "table" and km[name] or { km[name] }) do
      if type(lhs) == "string" and lhs ~= "" and not (is_pane and ROW[name] and #lhs == 1) and not (name == "open_source" and is_diff_buf(buf) and codediff_gf(buf)) then
        vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true, desc = "AgentTrack: " .. (name:gsub("_", " ")) })
        if name == "comment" then vim.keymap.set("x", lhs, function() M.comment_here(true) end, { buffer = buf, silent = true, nowait = true, desc = "AgentTrack: comment on selected lines" }) end
      end
    end
  end
end
local function select_in_explorer(tab, path) -- show `path` inside the tab's CodeDiff explorer instead of opening a new tab
  local okl, lc = pcall(require, "codediff.ui.lifecycle")
  local ex = (okl and path and tab and vim.api.nvim_tabpage_is_valid(tab)) and lc.get_explorer(tab) or nil
  if not (ex and ex.tree and type(ex.on_file_select) == "function") then return false end
  local function find(nodes)
    for _, n in ipairs(nodes or {}) do
      if n.data and not n.data.type and n.data.path == path then return n end
      local hit = n:has_children() and find(vim.tbl_map(function(id) return ex.tree:get_node(id) end, n:get_child_ids())); if hit then return hit end
    end
  end
  local ok, node = pcall(find, ex.tree:get_nodes()); if not (ok and node) then return false end
  if ex.winid and vim.api.nvim_win_is_valid(ex.winid) and ex.bufnr and vim.api.nvim_buf_is_valid(ex.bufnr) then
    for l = 1, vim.api.nvim_buf_line_count(ex.bufnr) do if ex.tree:get_node(l) == node then pcall(vim.api.nvim_win_set_cursor, ex.winid, { l, 0 }); break end end
  end
  return (pcall(ex.on_file_select, node.data))
end
local function render_comments(tab)
  tab = tab or S.tab; if not (tab and vim.api.nvim_tabpage_is_valid(tab) and vim.t[tab].agent_track_sha) then return end
  local sha = vim.t[tab].agent_track_sha
  local it = vim.iter(S.items or {}):find(function(x) return x.sha == sha end)
  vim.schedule(function() pcall(require("agent-track.comments").render, tab, it and it.comments or {}) end)
end
local function ensure_setup()
  for g, tgt in pairs(DEF_HL) do vim.api.nvim_set_hl(0, g, { link = tgt, default = true }) end
  if S.augroup then return end
  S.augroup = vim.api.nvim_create_augroup("AgentTrackReviewer", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", { group = S.augroup, callback = function(ev)
    if vim.t.agent_track_tab and vim.api.nvim_win_get_config(0).relative == "" then
      if vim.t.agent_track_tabname and vim.t.tabname ~= vim.t.agent_track_tabname then vim.t.tabname = vim.t.agent_track_tabname end
      install_buf_keymaps(ev.buf)
    end
  end })
  -- codediff (re)installs its own buffer keys asynchronously after each render, which can clobber ours on the explorer
  -- (its gf there is a silent no-op): re-install when a review-tab window gains focus, i.e. right before a key is used.
  vim.api.nvim_create_autocmd("WinEnter", { group = S.augroup, callback = function()
    if vim.t.agent_track_tab and vim.api.nvim_win_get_config(0).relative == "" then install_buf_keymaps(vim.api.nvim_get_current_buf()) end
  end })
  -- codediff swaps a new buffer into the diff window on every file switch, often while the explorer has focus (no
  -- BufEnter there): install on BufWinEnter for any window of a [review] tab, after codediff's own keymap setup.
  vim.api.nvim_create_autocmd("BufWinEnter", { group = S.augroup, callback = function(ev)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(ev.buf) then return end
      for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
        if vim.t[vim.api.nvim_win_get_tabpage(w)].agent_track_tab and vim.api.nvim_win_get_config(w).relative == "" then
          install_buf_keymaps(ev.buf)
          -- a real file shown as the diff's new side (review checkout): read-only while it is in the review tab
          if vim.bo[ev.buf].buftype == "" and vim.api.nvim_buf_get_name(ev.buf) ~= "" and S.ro[ev.buf] == nil then S.ro[ev.buf] = vim.bo[ev.buf].modifiable; vim.bo[ev.buf].modifiable = false end
          return
        end
      end
    end)
  end })
  vim.api.nvim_create_autocmd({ "BufWinLeave", "TabClosed" }, { group = S.augroup, callback = function(ev)
    if ev.event == "BufWinLeave" and S.ro[ev.buf] == nil then return end
    vim.schedule(function() restore_ro(ev.event == "BufWinLeave" and ev.buf or nil) end)
  end })
  -- ft-scoped plugin keys (e.g. lazy.nvim `ft = "rust"` maps for J) are installed on FileType, which fires when a review
  -- buffer gets its filetype and would shadow the review keys; re-install after every other FileType handler ran.
  vim.api.nvim_create_autocmd("FileType", { group = S.augroup, callback = function(ev)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(ev.buf) then return end
      for _, w in ipairs(vim.fn.win_findbuf(ev.buf)) do
        local tab = vim.api.nvim_win_get_tabpage(w)
        if vim.t[tab].agent_track_tab and vim.api.nvim_win_get_config(w).relative == "" then install_buf_keymaps(ev.buf); return end
      end
    end)
  end })
  vim.api.nvim_create_autocmd("User", { group = S.augroup, pattern = { "AgentTrackUpdated", "AgentTrackSynced", "AgentTrackReviewed" },
    callback = function(ev)
      if ev.data and ev.data.session then S.session = ev.data.session end
      if S.picker and not S.picker.closed then pcall(function() S.picker:find() end) end
      if S.tab and vim.api.nvim_tabpage_is_valid(S.tab) then fetch_list(S.session); render_comments(S.tab) end
    end })
  vim.api.nvim_create_autocmd("User", { group = S.augroup, pattern = "CodeDiffFileSelect", callback = function()
    local tab = vim.api.nvim_get_current_tabpage(); if not vim.t[tab].agent_track_tab then return end
    vim.defer_fn(function()
      if not vim.api.nvim_tabpage_is_valid(tab) then return end
      -- codediff re-installs its own keys on every file select (overwriting e.g. the tree's gf): re-install ours after it
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do if vim.api.nvim_win_get_config(w).relative == "" then install_buf_keymaps(vim.api.nvim_win_get_buf(w)) end end
      render_comments(tab)
      local okl, lc = pcall(require, "codediff.ui.lifecycle"); local ex = okl and lc.get_explorer(tab) or nil
      local it = vim.iter(S.items or {}):find(function(x) return x.sha == vim.t[tab].agent_track_sha end)
      if ex and it and ex.current_file_path then
        for i, f in ipairs(ordered_files(it)) do if f == ex.current_file_path then S.touch_idx = i; vim.t[tab].agent_track_touch_file = f end end
      end
    end, 50)
  end })
  vim.api.nvim_create_autocmd("BufReadCmd", { group = S.augroup, pattern = qf_prefix() .. "*", callback = function(ev) -- <CR>/:cc/:cnext on M.qflist() entries
    local buf, s, sha = ev.buf, ev.match:match("^" .. vim.pesc(qf_prefix()) .. "(.+)/(%x+)$")
    for k, v in pairs({ buftype = "nofile", bufhidden = "unload", buflisted = false, swapfile = false, modifiable = false }) do vim.bo[buf][k] = v end
    vim.schedule(function()
      for _, w in ipairs(vim.fn.win_findbuf(buf)) do -- hand the jump window its previous buffer back (the placeholder unloads itself)
        vim.api.nvim_win_call(w, function()
          local alt = vim.fn.bufnr("#")
          if alt > 0 and alt ~= buf and vim.api.nvim_buf_is_valid(alt) then vim.cmd("silent! buffer " .. alt)
          elseif #vim.api.nvim_tabpage_list_wins(0) > 1 then vim.cmd("silent! close") else vim.cmd("silent! enew") end
        end)
      end
      if sha then M.open(sha, { session = s }) end
    end)
  end })
end
--- Send subcommits to the quickfix list (or `opts.win`'s location list). <CR>, :cc and :cnext/:cprev on an
--- entry open that subcommit in the [review] CodeDiff tab. The picker's <c-q> (qflist/qflist_all/loclist) lands here.
function M.qflist(items, opts)
  opts = opts or {}; ensure_setup()
  local s = opts.session or S.session or require("agent-track.config").resolve_session()
  local qf = vim.tbl_map(function(it)
    return { filename = qf_prefix() .. s .. "/" .. it.sha, lnum = it.index or 1, text = string.format("%s %s%s", rev_badge(it), it.subject or "", touch_str(ordered_files(it))) }
  end, items or {})
  local what = { title = "AgentTrack [" .. s .. "]", items = qf, context = { agent_track = { session = s } }, quickfixtextfunc = qf_text }
  if opts.win then vim.fn.setloclist(opts.win, {}, " ", what); vim.cmd("botright lopen") else vim.fn.setqflist({}, " ", what); vim.cmd("botright copen") end
  return { ok = true, count = #qf }
end
local function open_view(it, idx, total, touch_idx, file_only)
  ensure_setup()
  local rcfg, files = get_cfg(), ordered_files(it)
  touch_idx = #files > 0 and (((touch_idx - 1) % #files) + 1) or 0
  local cur_file, short = files[touch_idx], it.short_sha or it.sha:sub(1, 7)
  local header = string.format("[%d/%d] %s %s: %s | Touch [%d/%d]: %s", idx, total,
    rev_badge(it), short, it.subject or "", touch_idx, #files, cur_file or "-")
  S.sha, S.index, S.touch_idx = it.sha, idx, math.max(1, touch_idx)
  local function tag_tab(tab)
    if not tab or not vim.api.nvim_tabpage_is_valid(tab) then return end
    local tname = rcfg.tab_prefix .. (S.session or "") -- "[review] <session>": the tab is the session's review, not one sha
    vim.t[tab].agent_track_tab, vim.t[tab].agent_track_header, vim.t[tab].agent_track_tabname, vim.t[tab].agent_track_sha, vim.t[tab].agent_track_touch_file = true, header, tname, it.sha, cur_file
    vim.fn.settabvar(vim.api.nvim_tabpage_get_number(tab), "tabname", tname)
    local okp, perr = pcall(function() pane().show(tab, { session = S.session, root = S.root, sha = it.sha, items = S.items }) end)
    render_comments(tab)
    if not okp then vim.notify("agent-track pane: " .. tostring(perr), vim.log.levels.WARN) end
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do install_buf_keymaps(vim.api.nvim_win_get_buf(w)) end
    vim.schedule(function() if vim.api.nvim_tabpage_is_valid(tab) then vim.fn.settabvar(vim.api.nvim_tabpage_get_number(tab), "tabname", tname); vim.cmd("redrawtabline") end end)
    vim.cmd("redrawtabline"); vim.api.nvim_echo({ { header, "Title" } }, false, {})
  end
  local parent = (it.parent and it.parent ~= "") and it.parent or EMPTY_TREE
  if vim.fn.exists(":CodeDiff") == 2 then
    if file_only and S.tab and vim.api.nvim_tabpage_is_valid(S.tab) and vim.t[S.tab].agent_track_sha == it.sha and select_in_explorer(S.tab, cur_file) then
      tag_tab(S.tab); return { ok = true, sha = it.sha, index = idx, touch_index = touch_idx, file = cur_file, header = header, tab = S.tab }
    end
    if rcfg.reuse_tab then close_prev_tab(nil) end
    local before, opened, grp = {}, false, vim.api.nvim_create_augroup("AgentTrackCodeDiffOpen", { clear = true })
    for _, t in ipairs(vim.api.nvim_list_tabpages()) do before[t] = true end
    local function finish(tab)
      if rcfg.reuse_tab then close_prev_tab(tab) end; S.tab, S.in_place = tab, false; tag_tab(tab)
      if cur_file then vim.schedule(function() select_in_explorer(tab, cur_file) end) end -- start at Touch-Order #k, not the alphabetical first file
    end
    vim.api.nvim_create_autocmd("User", { group = grp, pattern = "CodeDiffOpen", once = true, callback = function(ev)
      if ev.data and ev.data.tabpage and vim.api.nvim_tabpage_is_valid(ev.data.tabpage) then opened = true; finish(ev.data.tabpage) end
    end })
    -- Always the explorer form: `:CodeDiff file <rev> <rev> <path>` is a usage error in codediff (nothing opens, and the
    -- [review] tab closed above left you on a [No Name] buffer). A file-only request reopens the explorer at that file.
    -- With the working tree checked out at the subcommit, diff parent vs WORKING: the new side is then the real file.
    local on_disk = checkout_for(it, rcfg.checkout)
    local ok, err = pcall(vim.cmd, on_disk and ("CodeDiff " .. parent) or ("CodeDiff " .. parent .. " " .. it.sha))
    if not ok then pcall(vim.api.nvim_del_augroup_by_id, grp); return { ok = false, error = tostring(err) } end
    local cur = vim.api.nvim_get_current_tabpage()
    if not opened and not before[cur] then finish(cur) elseif not opened and not package.loaded["codediff"] then S.tab, S.in_place = cur, true; tag_tab(cur) end
  else
    if rcfg.reuse_tab and S.tab and vim.api.nvim_tabpage_is_valid(S.tab) then vim.api.nvim_set_current_tabpage(S.tab) else vim.cmd("tabnew"); S.tab = vim.api.nvim_get_current_tabpage() end
    S.buf = (S.buf and vim.api.nvim_buf_is_valid(S.buf)) and S.buf or vim.api.nvim_create_buf(false, true)
    vim.bo[S.buf].buftype, vim.bo[S.buf].bufhidden, vim.bo[S.buf].filetype, vim.bo[S.buf].modifiable = "nofile", "hide", "diff", true
    vim.api.nvim_win_set_buf(0, S.buf)
    local d = git_diff(parent, it.sha)
    if d == "" then d = table.concat(vim.tbl_map(function(f) return "diff --git a/" .. f .. " b/" .. f end, files), "\n") end
    vim.api.nvim_buf_set_lines(S.buf, 0, -1, false, vim.split("# " .. header .. "\n\n" .. d, "\n")); vim.bo[S.buf].modifiable = false
    if cur_file then vim.fn.search("\\V\\^diff --git a/" .. vim.fn.escape(cur_file, "\\") .. " ", "cw") end
    tag_tab(S.tab)
  end
  return { ok = true, sha = it.sha, index = idx, touch_index = touch_idx, file = cur_file, header = header, tab = S.tab }
end
--- gf: open the real working-tree file of the shown diff in the previous tab, cursor on the same line (codediff's
--- own `gf`, which only exists on the diff buffers). From the file tree or the pane it runs on the diff window.
--- The review buffers are revisions, not files, so LSP never attaches there; it does in the file opened this way.
function M.open_source()
  local okl, lc = pcall(require, "codediff.ui.lifecycle"); local s = okl and lc.get_session(vim.api.nvim_get_current_tabpage()) or nil
  if not s then return vim.notify("agent-track: no diff in this tab", vim.log.levels.WARN) end
  local w = (s.modified_win and vim.api.nvim_win_is_valid(s.modified_win)) and s.modified_win or s.original_win
  if not (w and vim.api.nvim_win_is_valid(w)) then return vim.notify("agent-track: no diff window", vim.log.levels.WARN) end
  local cb = codediff_gf(vim.api.nvim_win_get_buf(w))
  if not cb then return vim.notify("agent-track: codediff gf is not available here", vim.log.levels.WARN) end
  vim.api.nvim_set_current_win(w); cb()
end
local function comment_loc(c)
  return c.path and (c.path .. ":" .. tostring(c.line) .. (c.end_line and ("-" .. c.end_line) or "") .. (c.side == "old" and " (old)" or "")) or "(subcommit)"
end
--- All comments of the session (opts.sha: only that subcommit's), newest subcommit first: { it = item, c = comment }.
local function all_comments(session, sha)
  local out = {}
  for _, it in ipairs(fetch_list(session).items or {}) do
    if not sha or it.sha == sha then for _, c in ipairs(it.comments or {}) do out[#out + 1] = { it = it, c = c } end end
  end
  table.sort(out, function(a, b)
    if a.it.index ~= b.it.index then return a.it.index > b.it.index end
    if (a.c.path or "") ~= (b.c.path or "") then return (a.c.path or "") < (b.c.path or "") end
    return (tonumber(a.c.line) or 0) < (tonumber(b.c.line) or 0)
  end)
  return out
end
--- Open a comment's subcommit at its file and put the cursor on its line.
local function goto_comment(x, session)
  local files, cpath = ordered_files(x.it), x.c.path; local ti = 1
  do local okl, lc = pcall(require, "codediff.ui.lifecycle"); local s0 = okl and S.tab and vim.api.nvim_tabpage_is_valid(S.tab) and lc.get_session(S.tab) or nil
    cpath = require("agent-track.comments").norm(cpath, (s0 and s0.git_root) or S.root) end
  for i, f in ipairs(files) do if f == cpath then ti = i end end
  M.open(x.it.sha, { session = session, touch_idx = ti })
  if not x.c.path or not tonumber(x.c.line) then return end
  -- the tab opens asynchronously (CodeDiffOpen -> Touch-Order select -> render): wait until the explorer shows the
  -- comment's file and the diff window has rendered it and stayed put for two polls, then focus + place the cursor
  local tries, stable, last = 0, 0, nil
  local function place()
    tries = tries + 1
    local tab = S.tab -- M.open replaces the [review] tab (reuse_tab), so resolve it on every poll
    local okl, lc = pcall(require, "codediff.ui.lifecycle"); local s = okl and tab and vim.api.nvim_tabpage_is_valid(tab) and vim.t[tab].agent_track_sha == x.it.sha and lc.get_session(tab) or nil
    local ex = s and lc.get_explorer(tab)
    local w = s and ((x.c.side == "old" and s.layout ~= "inline") and s.original_win or s.modified_win)
    local b = w and vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) or nil
    local ready = ex and ex.current_file_path == require("agent-track.comments").norm(x.c.path, s.git_root) and b and not vim.api.nvim_buf_get_name(b):match("CodeDiff %d+%.inline$") and vim.api.nvim_buf_line_count(b) >= x.c.line
    stable = (ready and b == last) and stable + 1 or 0; last = b
    if ready and stable >= 2 then vim.api.nvim_set_current_win(w); pcall(vim.api.nvim_win_set_cursor, w, { x.c.line, 0 }); vim.cmd("normal! zz")
    elseif tries < 60 then vim.defer_fn(place, 50) end
  end
  vim.defer_fn(place, 50)
end
--- <leader>mm / <leader>mM: picker of every comment (or of one subcommit). <CR> jumps to it, dd deletes it.
function M.comments(opts)
  opts = opts or {}; ensure_setup()
  local session = opts.session or S.session or require("agent-track.config").resolve_session()
  local rows = all_comments(session, opts.sha)
  if #rows == 0 then return vim.notify("agent-track: no comments" .. (opts.sha and " on this subcommit" or ""), vim.log.levels.INFO) end
  local title = opts.sha and ("AgentTrack comments #" .. (rows[1].it.index or "?")) or ("AgentTrack comments [" .. session .. "]")
  local function del(x, done)
    local r = check(track().delete_comment(x.it.sha, x.c.id, { session = session })); if r.ok then vim.notify("agent-track: comment deleted", vim.log.levels.INFO) end
    render_comments(S.tab); if done then done() end
  end
  if type(_G.Snacks) == "table" and _G.Snacks.picker then
    local pick = type(_G.Snacks.picker.pick) == "function" and _G.Snacks.picker.pick or _G.Snacks.picker
    pick({
      title = title, focus = "list",
      finder = function() return vim.tbl_map(function(x) return { text = string.format("#%d %s %s", x.it.index or 0, comment_loc(x.c), x.c.body or ""), _x = x } end, all_comments(session, opts.sha)) end,
      format = function(item) local x = item._x; return {
        { string.format("#%-3d", x.it.index or 0), "Number" }, { comment_loc(x.c) .. "  ", "Directory" }, { x.c.body or "" } } end,
      preview = function(ctx)
        local x = ctx.item and ctx.item._x; if not x then return end
        local out = { string.format("Subcommit #%d %s  %s", x.it.index or 0, x.it.short_sha or "", x.it.subject or ""), comment_loc(x.c), "", x.c.body or "", "", "Keys: <CR> open at line  dd delete" }
        ctx.preview:set_lines(out)
      end,
      confirm = function(p, item) p:close(); if item and item._x then goto_comment(item._x, session) end end,
      actions = { delete_comment = function(p, item) if item and item._x then del(item._x, function() if p and not p.closed then p:find() end end) end end },
      win = { list = { keys = { dd = { "delete_comment", mode = "n" } } }, input = { keys = { dd = { "delete_comment", mode = "n" }, ["<c-d>"] = { "delete_comment", mode = { "n", "i" } } } } },
    })
    return { ok = true, backend = "snacks", count = #rows }
  end
  if #vim.api.nvim_list_uis() > 0 or vim.ui.select ~= BUILTIN_SELECT then
    vim.ui.select(rows, { prompt = title .. " (<CR> open)", format_item = function(x) return string.format("#%d %s %s", x.it.index or 0, comment_loc(x.c), x.c.body or "") end },
      function(x) if x then goto_comment(x, session) end end)
  end
  return { ok = true, backend = "select", count = #rows }
end
--- M: float with the comments on the cursor line (or, outside a diff window, the subcommit-level ones).
function M.show_comments()
  local sha = vim.t.agent_track_sha; if not sha then return vim.notify("agent-track: open a subcommit first", vim.log.levels.WARN) end
  local it = vim.iter(S.items or {}):find(function(x) return x.sha == sha end); if not it then return end
  local loc = require("agent-track.comments").locate(vim.api.nvim_get_current_win(), { new = sha, old = it.parent })
  local line, hits = vim.api.nvim_win_get_cursor(0)[1], {}
  for _, c in ipairs(it.comments or {}) do
    if loc and require("agent-track.comments").norm(c.path, S.root) == loc.path and (c.side or "new") == loc.side and tonumber(c.line) and line >= c.line and line <= (c.end_line or c.line) then hits[#hits + 1] = c
    elseif not loc and not c.path then hits[#hits + 1] = c end
  end
  if #hits == 0 then return vim.notify("agent-track: no comment on this line (M in the tree/pane: subcommit-level comments)", vim.log.levels.INFO) end
  local out = {}
  for i, c in ipairs(hits) do
    if i > 1 then out[#out + 1] = "" end
    out[#out + 1] = "💬 " .. comment_loc(c) .. "  [" .. (c.id or "") .. "]"
    vim.list_extend(out, vim.split(c.body or "", "\n", { plain = true }))
  end
  out[#out + 1] = ""; out[#out + 1] = "<leader>mM: all comments of this subcommit (dd deletes)"
  vim.lsp.util.open_floating_preview(out, "markdown", { border = "rounded", max_width = 100, wrap = true, focus_id = "agent_track_comments" })
end
--- <leader>tq: comment on the cursor line (normal) or the selected lines (visual) of the open subcommit.
function M.comment_here(visual)
  local range
  if visual then
    local a, b = vim.fn.line("v"), vim.fn.line("."); range = { math.min(a, b), math.max(a, b) }
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  local sha = vim.t.agent_track_sha
  if not sha then return vim.notify("agent-track: open a subcommit first", vim.log.levels.WARN) end
  local it = vim.iter(S.items or {}):find(function(x) return x.sha == sha end)
  local loc = require("agent-track.comments").anchor(range, { new = sha, old = it and it.parent })
  -- outside a diff window (file tree, pane): a subcommit-level comment instead of refusing
  local where = loc and (loc.path .. ":" .. loc.line .. (loc.end_line and ("-" .. loc.end_line) or "") .. (loc.side == "old" and " (old)" or "")) or "(subcommit)"
  ask("Comment " .. where .. ": ", function(body)
    if body == nil or vim.trim(body) == "" then return end
    check(track().comment(sha, body, loc, { session = S.session }))
    fetch_list(S.session); render_comments(vim.api.nvim_get_current_tabpage())
  end)
end
function M.open(target, opts)
  opts = opts or {}; local items = fetch_list(opts.session or require("agent-track.config").resolve_session()).items or {}; local it, idx = resolve_item(items, target)
  if not it then vim.notify("agent-track: no matching subcommit", vim.log.levels.INFO); return { ok = false, error = "no matching subcommit" } end
  return open_view(it, idx, #items, opts.touch_idx or 1, opts.file_only == true)
end
local function step_sc(d)
  local items = fetch_list(S.session).items or {}
  return #items == 0 and { ok = false, error = "no subcommits" } or open_view(items[((math.max(1, S.index) - 1 + d) % #items) + 1], ((math.max(1, S.index) - 1 + d) % #items) + 1, #items, 1, false)
end
local function step_tf(d)
  local items = fetch_list(S.session).items or {}; local it, idx = resolve_item(items, S.sha); local files = it and ordered_files(it) or {}
  return #files == 0 and { ok = false, error = "no touch files" } or open_view(it, idx, #items, ((S.touch_idx - 1 + d) % #files) + 1, true)
end
M.next_subcommit, M.prev_subcommit, M.next_touch_file, M.prev_touch_file = function() return step_sc(1) end, function() return step_sc(-1) end, function() return step_tf(1) end, function() return step_tf(-1) end
function M.close()
  if S.picker and not S.picker.closed then pcall(function() S.picker:close() end) end
  restore_checkout()
  local tab = S.tab; close_prev_tab(nil); vim.schedule(restore_ro)
  if tab and vim.api.nvim_tabpage_is_valid(tab) then vim.t[tab].agent_track_tab, vim.t[tab].agent_track_header, vim.t[tab].tabname = nil, nil, nil end
  S.picker, S.tab, S.in_place = nil, nil, false; return { ok = true, closed = true }
end
function M.panel(opts)
  opts = opts or {}; ensure_setup()
  local session = opts.session or require("agent-track.config").resolve_session(); local init_res = fetch_list(session)
  local ok, items, prompt = init_res.ok ~= false, init_res.items or {}, summary_title(init_res)
  if type(_G.Snacks) == "table" and _G.Snacks.picker then
    local act_map = { a = "approve", C = "approve_comment", A = "approve_prefix", x = "reject", c = "clear", s = "sync", S = "sync_prefix", u = "undo", r = "fetch" }
    local actions, keys = {}, {}
    for k, op in pairs(act_map) do
      actions["sc_" .. op] = function(p, item)
        run_op(op, item and item._sc and item._sc.sha, op == "fetch" and opts.session or (opts.session or S.session), function() if p and not p.closed then p:find() end end)
      end
      keys[k] = { "sc_" .. op, mode = "n" }
    end
    local function to_qf(p, all, loc) -- overrides Snacks' qflist/qflist_all/loclist for this picker (<c-q>)
      local sel = all and {} or p:selected(); local list, win = #sel > 0 and sel or p:items(), loc and p.main or nil
      p:close(); M.qflist(vim.tbl_map(function(x) return x._sc end, list), { session = opts.session or S.session, win = win })
    end
    actions.qflist, actions.qflist_all, actions.loclist = function(p) to_qf(p) end, function(p) to_qf(p, true) end, function(p) to_qf(p, false, true) end
    S.picker = (type(_G.Snacks.picker.pick) == "function" and _G.Snacks.picker.pick or _G.Snacks.picker)({
      title = prompt, focus = "list", on_close = function() S.picker = nil end, actions = actions, win = { input = { keys = keys }, list = { keys = keys } },
      confirm = function(p, item) p:close(); if item and item._sc then M.open(item._sc.sha, { session = opts.session or S.session }) end end,
      finder = function(_, ctx)
        local res, p, out = init_res or fetch_list(opts.session or S.session), (ctx and ctx.picker) or S.picker, {}; init_res = nil
        if p then p.title = summary_title(res); pcall(function() p:update_titles() end) end
        for i, it in ipairs(res.items or {}) do out[i] = { idx = i, text = format_row(it), _sc = it } end; return out
      end,
      format = function(item) local it = item._sc; return {
        { rev_badge(it) .. " ", HL[it.review_status] or "AgentTrackPending" }, { tostring(it.index or item.idx) .. ". ", "Number" },
        { (it.short_sha or it.sha:sub(1, 7)) .. " ", "Identifier" }, { it.subject or "" }, { touch_str(ordered_files(it)), "Directory" } }
      end,
      preview = function(ctx)
        local it = ctx.item and ctx.item._sc; if not it then return ctx.preview:set_lines({ "No subcommits" }) end
        local out = { string.format("Subcommit #%d  %s  [%s]", it.index or 0, it.sha, it.review_status or "pending"), "Keys: <CR> diff  a/A approve  C approve+comment  x reject  c clear  s/S sync  u undo  r fetch  <c-q> quickfix" }
        for _, c in ipairs(it.comments or {}) do
          out[#out + 1] = "💬 " .. (c.path and (c.path .. ":" .. tostring(c.line) .. (c.end_line and ("-" .. c.end_line) or "") .. (c.side == "old" and " (old)" or "")) or "(subcommit)") .. ": " .. (c.body or "")
        end
        if vim.trim(it.body or "") ~= "" then out[#out + 1] = "\n" .. vim.trim(it.body) end
        out[#out + 1] = "\nTouch-Order:"; for i, f in ipairs(ordered_files(it)) do out[#out + 1] = string.format("  %d. %s", i, f) end
        local d = git_diff((it.parent or "") ~= "" and it.parent or EMPTY_TREE, it.sha); if d ~= "" then out[#out + 1] = "\n" .. d end
        ctx.preview:set_lines(vim.split(table.concat(out, "\n"), "\n")); pcall(function() ctx.preview:highlight({ ft = "diff" }) end)
      end,
    })
    return { ok = ok, backend = "snacks", prompt = prompt, count = #items, lines = vim.tbl_map(format_row, items) }
  end
  if #vim.api.nvim_list_uis() > 0 or vim.ui.select ~= BUILTIN_SELECT then vim.ui.select(items, { prompt = prompt, format_item = format_row }, function(c) if c then M.open(c.sha, { session = session }) end end) end
  return { ok = ok, backend = "select", prompt = prompt, items = items, lines = vim.tbl_map(format_row, items) }
end
function M.status()
  local open = S.tab ~= nil and vim.api.nvim_tabpage_is_valid(S.tab)
  return { open = open, session = S.session, sha = S.sha, index = S.index, touch_idx = S.touch_idx, tab = open and S.tab or nil }
end
return M
