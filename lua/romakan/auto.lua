-- 自動変換: insert モードで打ったローマ字を、入力が止まるたびに裏で変換して重ねて表示する
--
-- * 打ったところ（未確定部分）は extmark の範囲で覚える。本文はローマ字のままにして、
--   変換結果を仮想テキストで上に重ねる
-- * 確定（本文を日本語に置き換える）のは insert モードを抜けたとき。ほかに、未確定部分が
--   多すぎるときは古い方から、カーソルから遠く離れた行はその行を確定する
-- * モデルに送るのは、カーソル行の末尾から前へさかのぼって最大 MAXLEN 字。前の行は
--   スペースでつないで文脈にする。サーバーは 1 バイトごとの出力を返すので（"p" の要求）、
--   その中から未確定部分に当たる位置だけを表示に使う
-- * 確定した行は元のローマ字を覚えておき、次の行を打つときの文脈に使う
--   （行が書き換えられていたら使わない）
local server = require("romakan.server")

local M = {}

local MAXLEN = 224 -- csrc/romakan.c の MAXLEN
local ns_pend = vim.api.nvim_create_namespace("romakan_pending") -- 未確定部分（範囲の extmark）
local ns_view = vim.api.nvim_create_namespace("romakan_view") -- 変換結果の表示
local ns_done = vim.api.nvim_create_namespace("romakan_done") -- 確定した行（行頭の extmark）

local cfg -- init.lua の opts
M.enabled = false

-- buf -> { res = {未確定部分の mark id -> {src=送ったときの文字列, outs=1バイトごとの出力}},
--          done = {確定した行の mark id -> {text=確定後の行, romaji=確定前の行}} }
local bufs = {}
local timer
local inflight -- 変換中の要求 {buf, time}
local dirty = false -- 変換中にさらに入力があった
local last_send = 0
local gen = 0 -- 確定するたびに増やす。それより前に送った要求の結果は捨てる
local failed = false -- サーバーが使えないことを通知済み

local function cursor()
  local c = vim.api.nvim_win_get_cursor(0)
  return { c[1] - 1, c[2] }
end

local function state(buf)
  bufs[buf] = bufs[buf] or { res = {}, done = {} }
  return bufs[buf]
end

local function line_of(buf, row)
  return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function is_space(b) return b == 32 or b == 9 end

--- このバッファで自動変換するか
function M.active(buf)
  if not M.enabled or not vim.api.nvim_buf_is_valid(buf) then return false end
  local b = vim.b[buf].romakan_auto
  if b ~= nil then return b end
  local bo = vim.bo[buf]
  if bo.buftype ~= "" or not bo.modifiable then return false end
  local fts = cfg.auto.filetypes
  return fts == nil or vim.tbl_contains(fts, bo.filetype)
end

local function mark(buf, row, col, end_col)
  -- 範囲の先頭と末尾で打った文字も範囲に入るように gravity を付ける
  return vim.api.nvim_buf_set_extmark(buf, ns_pend, row, col, {
    end_row = row, end_col = end_col, right_gravity = false, end_right_gravity = true,
  })
end

--- 未確定部分を1行ずつの ASCII だけの範囲に整える。cursor があり、そこに触れる範囲がなければ
--- 空の範囲を置く（そこから打つ文字が範囲に入る）
local function normalize(buf, cursor)
  local st = state(buf)
  local parts = {} -- {row, col, end_col, from = 元の id, at = 元の範囲での位置}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, 0, -1, { details = true })) do
    local id, r1, c1, d = m[1], m[2], m[3], m[4]
    local r2, c2 = d.end_row or r1, d.end_col or c1
    for r = r1, r2 do
      local line = line_of(buf, r)
      local s, e = r == r1 and c1 or 0, math.min(r == r2 and c2 or #line, #line)
      if s >= e then
        table.insert(parts, { row = r, col = s, end_col = s, from = r1 == r2 and id })
      end
      local i = s
      while i < e do -- ASCII の部分ごとに分ける
        local j = i
        while j < e and line:byte(j + 1) < 128 do j = j + 1 end
        -- 結果を引き継げるのは元の範囲の先頭の行だけ（Enter で分かれたとき）
        if j > i then table.insert(parts, { row = r, col = i, end_col = j, from = r == r1 and id, at = r == r1 and i - c1 }) end
        i = j
        while i < e and line:byte(i + 1) >= 128 do i = i + 1 end
      end
    end
  end
  table.sort(parts, function(a, b)
    if a.row ~= b.row then return a.row < b.row end
    return a.col < b.col
  end)
  -- 重なる範囲はまとめる（接しているだけなら別のまま。長すぎて分けたもの）
  local merged = {}
  for _, p in ipairs(parts) do
    local q = merged[#merged]
    if q and q.row == p.row and (p.col < q.end_col or p.col == p.end_col and p.col == q.end_col) then
      q.end_col = math.max(q.end_col, p.end_col)
      q.from = q.from == p.from and q.from or nil
      q.at = nil
    else
      table.insert(merged, p)
    end
  end
  local keep = {}
  for _, p in ipairs(merged) do
    local touches = cursor and p.row == cursor[1] and p.col <= cursor[2] and cursor[2] <= p.end_col
    if p.col == p.end_col and not touches then goto continue end
    if cursor and touches then cursor = nil end
    local old = p.from and vim.api.nvim_buf_get_extmark_by_id(buf, ns_pend, p.from, { details = true })
    if old and old[1] == p.row and old[2] == p.col and (old[3].end_row or p.row) == p.row
      and old[3].end_col == p.end_col and not keep[p.from] then
      keep[p.from] = true -- 元のまま
    else
      local id = mark(buf, p.row, p.col, p.end_col)
      keep[id] = true
      local res = p.from and st.res[p.from]
      -- 元の範囲の結果が今の文字列のものなら、切り出して引き継ぐ
      if res and p.at and #res.src >= p.at + p.end_col - p.col then -- (at が nil ならまとめた範囲)
        local text = line_of(buf, p.row):sub(p.col + 1, p.end_col)
        if res.src:sub(p.at + 1, p.at + #text) == text then
          st.res[id] = { src = text, outs = { unpack(res.outs, p.at + 1, p.at + #text) } }
        end
      end
    end
    ::continue::
  end
  if cursor then keep[mark(buf, cursor[1], cursor[2], cursor[2])] = true end
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, 0, -1, {})) do
    if not keep[m[1]] then vim.api.nvim_buf_del_extmark(buf, ns_pend, m[1]) end
  end
  for id in pairs(st.res) do
    if not keep[id] then st.res[id] = nil end
  end
end

--- 未確定部分の一覧（空のものは除く）。行・列の順
local function ranges(buf)
  local list = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, 0, -1, { details = true })) do
    local r = { id = m[1], row = m[2], col = m[3], end_col = m[4].end_col }
    if r.end_col > r.col and (m[4].end_row or r.row) == r.row then
      r.text = line_of(buf, r.row):sub(r.col + 1, r.end_col)
      table.insert(list, r)
    end
  end
  return list
end

--- 先頭の何バイトを変換結果で見せるか。送ったときから変わっていない先頭で、limit バイト目まで
--- （カーソルの手前はローマ字のまま見せる）。変換結果と、それに当たるバイト数を返す
local function display(text, res, limit)
  if not res then return "", 0 end
  local src, outs, p = res.src, res.outs, 0
  while p < #text and p < #src and text:byte(p + 1) == src:byte(p + 1) do p = p + 1 end
  if limit and limit < p then p = math.max(limit, 0) end
  if p < #src then
    -- 切るのは変換の単位の先頭。出力は読みの最初の文字の位置に出る（"ka" なら k に「か」、a は空）
    while p > 0 and outs[p + 1] == "" do p = p - 1 end
  end
  return table.concat(outs, "", 1, p), p
end

-- 日本語より幅が余ったローマ字は conceal で隠す (render)。そのために insert モードの間だけ
-- 'conceallevel' を 2 以上にし、'concealcursor' に i を足す。win -> 元の値
local saved_wo = {}

local function conceal_on(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if not saved_wo[win] then
      local o = { win = win, scope = "local" }
      local lv, cc = vim.api.nvim_get_option_value("conceallevel", o), vim.api.nvim_get_option_value("concealcursor", o)
      if lv < 2 or not cc:find("i") then
        saved_wo[win] = { lv, cc }
        vim.api.nvim_set_option_value("conceallevel", math.max(lv, 2), o)
        vim.api.nvim_set_option_value("concealcursor", cc:find("i") and cc or cc .. "i", o)
      end
    end
  end
end

local function conceal_off()
  for win, v in pairs(saved_wo) do
    if vim.api.nvim_win_is_valid(win) then
      local o = { win = win, scope = "local" }
      vim.api.nvim_set_option_value("conceallevel", v[1], o)
      vim.api.nvim_set_option_value("concealcursor", v[2], o)
    end
  end
  saved_wo = {}
end

local function render(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local st = state(buf)
  -- 今打っているところ（カーソルのある範囲）は、カーソルの手前 raw_tail 字をローマ字のまま見せる
  local cur = buf == vim.api.nvim_get_current_buf() and vim.api.nvim_get_mode().mode:find("^i") and cursor()
  vim.api.nvim_buf_clear_namespace(buf, ns_view, 0, -1)
  for _, r in ipairs(ranges(buf)) do
    local limit
    if cur and cur[1] == r.row and r.col <= cur[2] and cur[2] <= r.end_col then
      limit = cur[2] - r.col - (cfg.auto.raw_tail or 0)
    end
    local conv, p = display(r.text, st.res[r.id], limit)
    if r.text:find("\t") then p = 0 end -- タブは幅が場所で変わるので重ねない
    -- 変換結果にする先頭 p バイトの上に日本語を重ねる。日本語の方が幅が狭ければ、余ったローマ字を
    -- conceal で隠す（空白で埋めると、カーソルが日本語から離れて見える）。広ければ空白を差し込む。
    -- 日本語は inline で差し込まない。隠した文字も折り返しの幅には数えられるので、早く折り返してしまう
    if p > 0 then
      local w = vim.fn.strdisplaywidth(conv)
      if w < p then
        conceal_on(buf)
        vim.api.nvim_buf_set_extmark(buf, ns_view, r.row, r.col + w, { end_col = r.col + p, conceal = "" })
      elseif w > p then
        vim.api.nvim_buf_set_extmark(buf, ns_view, r.row, r.col + p, {
          virt_text = { { (" "):rep(w - p) } }, virt_text_pos = "inline", right_gravity = false,
        })
      end
      vim.api.nvim_buf_set_extmark(buf, ns_view, r.row, r.col, {
        virt_text = { { conv, cfg.auto.hl } }, virt_text_pos = "overlay", hl_mode = "combine",
      })
    end
    if p < #r.text then -- 残りはローマ字のまま
      vim.api.nvim_buf_set_extmark(buf, ns_view, r.row, r.col + p, { end_col = r.end_col, hl_group = cfg.auto.hl })
    end
  end
end

--- 行 row をモデルに渡す形にする。確定した行で、確定したときから後ろに足しただけなら
--- 確定前のローマ字に戻す。text の k バイト目 (k > fixed) はバッファの k - fixed + base - 1 列
local function ctx_line(buf, row)
  local line = line_of(buf, row)
  local st = state(buf)
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_done, { row, 0 }, { row, 0 }, {})) do
    local d = st.done[m[1]]
    if d and line:sub(1, #d.text) == d.text then
      return { row = row, text = d.romaji .. line:sub(#d.text + 1), fixed = #d.romaji, base = #d.text, mem = true }
    end
  end
  return { row = row, text = line, fixed = 0, base = 0 }
end

--- markdown のリスト・見出し・引用で始まる行。前の行とつなぐと記号が文の途中に来る ("- " が「ー」になる)
local function block_start(text)
  return text:find("^%s*[-*+>]%s") or text:find("^%s*%d+[.)]%s") or text:find("^%s*#+%s")
end

--- 行 l の text の s+1..e バイト目を文脈の一片にする
local function piece(l, s, e)
  return { row = l.row, text = l.text:sub(s + 1, e), off = s, fixed = l.fixed, base = l.base }
end

--- 一片の後ろ n バイトだけ残す。なるべく空白の後ろで切る（space_only なら空白でしか切らない）。
--- 切ったところがバッファにあれば cuts に入れる
local function cut(p, n, cuts, space_only)
  local s = #p.text - n
  local sp = p.text:find("%s", s + 1)
  if sp and sp - s <= n / 2 then s = sp elseif space_only then return false end
  p.text, p.off = p.text:sub(s + 1), p.off + s
  if p.off + 1 > p.fixed then table.insert(cuts, { row = p.row, col = p.off - p.fixed + p.base }) end
  return p.text ~= ""
end

--- 行 row の col を含む ASCII の部分で終わる文脈を作る。送る文字列と、それに含まれる未確定部分
---@return table {text, entries = {{id, src, idx = 範囲の各バイトの text での位置}}, cuts = {{row, col}, ...}}
local function window(buf, row, col)
  local l = ctx_line(buf, row)
  local k = math.min(math.max(col - l.base + l.fixed, l.fixed), #l.text)
  local s, e = k, k
  while s > 0 and l.text:byte(s) < 128 do s = s - 1 end
  while e < #l.text and l.text:byte(e + 1) < 128 do e = e + 1 end
  local at_bol = s == 0 and not block_start(l.text)
  while s < e and is_space(l.text:byte(s + 1)) do s = s + 1 end
  local pieces = { piece(l, s, e) }
  local total, cuts = e - s, {}
  if total > MAXLEN then cut(pieces[1], MAXLEN, cuts); total = #pieces[1].text end

  local by_row = {}
  local all = ranges(buf)
  for _, r in ipairs(all) do
    by_row[r.row] = by_row[r.row] or {}
    table.insert(by_row[r.row], r)
  end
  -- 前の行をさかのぼる。未確定部分があるか、確定した行だけ
  local r = row - 1
  while at_bol and r >= 0 and total < MAXLEN - 1 do
    local pl = ctx_line(buf, r)
    if not by_row[r] and not pl.mem then break end
    e = #pl.text
    while e > 0 and is_space(pl.text:byte(e)) do e = e - 1 end
    s = e
    while s > 0 and pl.text:byte(s) < 128 do s = s - 1 end
    at_bol = s == 0 and not block_start(pl.text)
    while s < e and is_space(pl.text:byte(s + 1)) do s = s + 1 end
    if s == e then break end
    if cfg.auto.sentence_break and pl.text:sub(e, e):find("[.!?]") then break end
    local p = piece(pl, s, e)
    if total + 1 + #p.text > MAXLEN then -- 入るところだけ。単語の途中は文脈にならないので入れない
      if cut(p, MAXLEN - total - 1, cuts, true) then table.insert(pieces, 1, p) end
      break
    end
    table.insert(pieces, 1, p)
    total = total + 1 + #p.text
    r = r - 1
  end

  -- バッファの (行, 列) -> 送る文字列での位置
  local pos, texts, o = {}, {}, 0
  for _, p in ipairs(pieces) do
    pos[p.row] = pos[p.row] or {}
    for j = 1, #p.text do
      local kk = p.off + j
      if kk > p.fixed then pos[p.row][kk - p.fixed + p.base - 1] = o + j end
    end
    table.insert(texts, p.text)
    o = o + #p.text + 1
  end
  local w = { text = table.concat(texts, " "), entries = {}, cuts = cuts }
  for _, rg in ipairs(all) do
    local pr = pos[rg.row]
    if pr then
      local idx, ok = {}, true
      for i = 1, #rg.text do
        idx[i] = pr[rg.col + i - 1] or false
        if not idx[i] and not is_space(rg.text:byte(i)) then ok = false end
      end
      if ok then table.insert(w.entries, { id = rg.id, src = rg.text, idx = idx, row = rg.row }) end
    end
  end
  return w
end

local function fail(err)
  if not failed then
    failed = true
    vim.notify("romakan: " .. err, vim.log.levels.ERROR)
  end
end

--- サーバーの応答を未確定部分ごとの結果にする
local function apply(buf, w, out)
  local outs = {}
  for o in out:gmatch("([^\31]*)\31") do table.insert(outs, o) end
  if #outs ~= #w.text then
    return fail("変換サーバーが古い。:RomakanInstall でビルドし直してください")
  end
  local st = state(buf)
  for _, en in ipairs(w.entries) do
    if vim.api.nvim_buf_get_extmark_by_id(buf, ns_pend, en.id, {})[1] then
      local r = {}
      for i = 1, #en.src do r[i] = en.idx[i] and outs[en.idx[i]] or en.src:sub(i, i) end
      st.res[en.id] = { src = en.src, outs = r }
    end
  end
end

--- 未確定部分を本文に置き換える。pick(range) で選んだものだけ（なければ全部）
function M.commit(buf, pick)
  buf = buf or vim.api.nvim_get_current_buf()
  if not bufs[buf] or not vim.api.nvim_buf_is_valid(buf) then return end
  normalize(buf)
  gen = gen + 1
  local st = state(buf)
  local list = vim.tbl_filter(pick or function() return true end, ranges(buf))
  local final = {}
  for _, r in ipairs(list) do
    local res = st.res[r.id]
    if not (res and res.src == r.text) and not failed then -- 結果が古い。前の行を文脈にして変換し直す
      local w = window(buf, r.row, r.col)
      local out, err = server.request(cfg, w.text, "p")
      if out then apply(buf, w, out) else fail(err) end
      res = st.res[r.id]
    end
    if res and res.src == r.text then
      final[r.id] = table.concat(res.outs)
    elseif not failed then -- 文脈に入れられなかった（長すぎる単語など）
      local out, err = server.request(cfg, r.text)
      if out then final[r.id] = out else fail(err) end
    end
  end

  local win = vim.fn.bufwinid(buf)
  local cur = win ~= -1 and vim.api.nvim_win_get_cursor(win)
  if next(final) and buf == vim.api.nvim_get_current_buf() then
    -- 打った分と別の undo にする。u でローマ字に戻せるように
    vim.cmd("let &l:undolevels = &l:undolevels")
  end
  local rows = {}
  for _, r in ipairs(list) do
    rows[r.row] = rows[r.row] or {}
    table.insert(rows[r.row], r)
  end
  for row, rs in pairs(rows) do
    local romaji = ctx_line(buf, row).text
    local changed = false
    for i = #rs, 1, -1 do -- 後ろから置き換える
      local r, new = rs[i], final[rs[i].id]
      if new and new ~= r.text then
        vim.api.nvim_buf_set_text(buf, row, r.col, row, r.end_col, { new })
        changed = true
        if cur and cur[1] - 1 == row then
          if cur[2] >= r.end_col then
            cur[2] = cur[2] + #new - #r.text
          elseif cur[2] >= r.col then -- 範囲の中にいたら、置き換えた文字列の最後の文字へ
            local line = line_of(buf, row)
            local c = r.col + #new - 1
            cur[2] = c - vim.str_utf_start(line, c + 1)
          end
        end
      end
      vim.api.nvim_buf_del_extmark(buf, ns_pend, r.id)
      st.res[r.id] = nil
    end
    if changed then -- 元のローマ字を覚えておく（次の行の文脈にする）
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_done, { row, 0 }, { row, 0 }, {})) do
        vim.api.nvim_buf_del_extmark(buf, ns_done, m[1])
        st.done[m[1]] = nil
      end
      st.done[vim.api.nvim_buf_set_extmark(buf, ns_done, row, 0, {})] = { text = line_of(buf, row), romaji = romaji }
    end
  end
  if cur then pcall(vim.api.nvim_win_set_cursor, win, cur) end
  if not pick then vim.api.nvim_buf_clear_namespace(buf, ns_pend, 0, -1) end
  render(buf)
end

--- 文脈 w に、結果が今の文字列のものでない未確定部分があるか
local function has_stale(buf, w)
  local st = state(buf)
  for _, en in ipairs(w.entries) do
    local res = st.res[en.id]
    if not (res and res.src == en.src) then return true end
  end
  return false
end

--- 結果が今の文字列のものでない未確定部分を一つ選び、それを含む文脈を返す（なければ nil）。
--- 文脈に入れられないもの（長すぎる単語など）は選ばない。選ぶと何度も送り直すことになる
local function stale_window(buf)
  local st = state(buf)
  for _, r in ipairs(ranges(buf)) do
    local res = st.res[r.id]
    if not (res and res.src == r.text) then
      local w = window(buf, r.row, r.end_col)
      for _, en in ipairs(w.entries) do
        if en.id == r.id then return w end
      end
    end
  end
end

local function send(buf)
  if inflight then
    -- 応答がなくなった要求は待たない
    if vim.uv.now() - inflight.time < cfg.timeout then dirty = true; return end
    inflight = nil
  end
  if failed or buf ~= vim.api.nvim_get_current_buf() or not M.active(buf) then return end
  if not vim.api.nvim_get_mode().mode:find("^i") then return end
  local cur = vim.api.nvim_win_get_cursor(0)
  local w = window(buf, cur[1] - 1, cur[2])
  -- 長すぎて途中で切った未確定部分は、切ったところで分ける（前の部分は前の表示のまま）
  local split = false
  for _, c in ipairs(w.cuts) do
    for _, r in ipairs(ranges(buf)) do
      if r.row == c.row and r.col < c.col and c.col < r.end_col then
        vim.api.nvim_buf_del_extmark(buf, ns_pend, r.id)
        local st, a, b = state(buf), mark(buf, r.row, r.col, c.col), mark(buf, r.row, c.col, r.end_col)
        local res = st.res[r.id]
        st.res[r.id] = nil
        if res and res.src == r.text then
          local n = c.col - r.col
          st.res[a] = { src = r.text:sub(1, n), outs = { unpack(res.outs, 1, n) } }
          st.res[b] = { src = r.text:sub(n + 1), outs = { unpack(res.outs, n + 1) } }
        end
        split = true
      end
    end
  end
  if split then w = window(buf, cur[1] - 1, cur[2]) end
  -- カーソルのところに変換し直すものがなければ、文脈が切れていてカーソルの文脈に入らない
  -- 未確定部分 (Enter で次の行に移った . で終わる行など) を変換する
  if not has_stale(buf, w) then w = stale_window(buf) or w end
  if #w.entries == 0 then return end
  local g = gen
  local req = { buf = buf, time = vim.uv.now() }
  inflight, last_send = req, req.time
  M._last_sent = w.text
  server.request_async(cfg, w.text, "p", function(out, err)
    if inflight == req then inflight = nil end
    if not out then return fail(err) end
    if g == gen and vim.api.nvim_buf_is_valid(buf) then
      apply(buf, w, out)
      render(buf)
    end
    if dirty then
      dirty = false
      M.schedule(buf)
    elseif g == gen and stale_window(buf) then -- まだ変換し直すものが残っている
      M.schedule(buf)
    end
  end)
end

--- 入力が止まって cfg.auto.delay ms たったら変換する。打ち続けていても max_delay ms ごとには変換する
function M.schedule(buf)
  timer = timer or vim.uv.new_timer()
  timer:stop()
  if inflight then dirty = true; return end
  local wait = cfg.auto.delay
  if cfg.auto.max_delay then wait = math.max(0, math.min(wait, last_send + cfg.auto.max_delay - vim.uv.now())) end
  timer:start(wait, 0, vim.schedule_wrap(function() send(buf) end))
end

--- 安全弁: カーソルから遠い行と、多すぎる未確定部分（古い方から）を確定する
local function overflow(buf)
  local row, col = unpack(cursor())
  local list = ranges(buf)
  local far, total = {}, 0
  for _, r in ipairs(list) do
    if math.abs(r.row - row) > cfg.auto.commit_distance then far[r.id] = true end
    total = total + #r.text
  end
  if total > cfg.auto.max_pending then
    for _, r in ipairs(list) do -- 上から MAXLEN 字以下になるまで。カーソルのところからは残す
      if total <= MAXLEN or r.row > row or r.row == row and r.end_col >= col then break end
      far[r.id] = true
      total = total - #r.text
    end
  end
  if next(far) then M.commit(buf, function(r) return far[r.id] end) end
end

local function on_change(buf)
  normalize(buf, cursor())
  overflow(buf)
  render(buf)
  M.schedule(buf)
end

function M.setup(opts)
  cfg = opts
  vim.api.nvim_set_hl(0, "RomakanPending", { default = true, underline = true })
  local group = vim.api.nvim_create_augroup("romakan_auto", { clear = true })
  vim.api.nvim_create_autocmd("InsertEnter", { group = group, callback = function(a)
    if M.active(a.buf) then normalize(a.buf, cursor()) end
  end })
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, { group = group, callback = function(a)
    if M.active(a.buf) then on_change(a.buf) end
  end })
  vim.api.nvim_create_autocmd("CursorMovedI", { group = group, callback = function(a)
    if not M.active(a.buf) then return end
    normalize(a.buf, cursor())
    overflow(a.buf)
    render(a.buf)
  end })
  -- insert モードを抜けて normal / visual / select モードになったら確定する。
  -- InsertLeave は <C-c> では来ず、<C-o> でも来るので ModeChanged で見る。
  -- コマンドラインモードへは確定しない。<C-r>= を使うマッピング (auto-pairs のスペースや <CR> など) は
  -- 打つたびに一瞬コマンドラインモードに入って insert に戻る
  local function ins(m) return m:find("^[iR]") or m:find("^ni") end
  vim.api.nvim_create_autocmd("ModeChanged", { group = group, callback = function(a)
    local e = vim.v.event
    if ins(e.old_mode) and e.new_mode:find("^[nvVsS\22\19]") and not ins(e.new_mode) then
      if bufs[a.buf] then M.commit(a.buf) end
      conceal_off()
    end
  end })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(a) bufs[a.buf] = nil end })
  if opts.auto.enabled then M.enable() end
end

function M.enable()
  M.enabled, failed = true, false
  local buf = vim.api.nvim_get_current_buf()
  if vim.api.nvim_get_mode().mode:find("^i") and M.active(buf) then
    normalize(buf, cursor())
  end
end

--- オフにする。未確定部分は確定する
function M.disable()
  M.enabled = false
  if timer then timer:stop() end
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_valid(buf) then
      M.commit(buf)
      vim.api.nvim_buf_clear_namespace(buf, ns_pend, 0, -1)
      vim.api.nvim_buf_clear_namespace(buf, ns_view, 0, -1)
    end
  end
  conceal_off()
end

-- テスト用
M._ns = { pend = ns_pend, view = ns_view, done = ns_done }
M._window = function(buf, row, col) return window(buf == 0 and vim.api.nvim_get_current_buf() or buf, row, col) end
M._bufs = bufs

return M
