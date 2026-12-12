-- 自動変換: insert モードで打ったローマ字を、入力が止まるたびに裏で変換して本文を日本語に書き換える
--
-- * 打ったところ（未確定部分）は extmark の範囲で覚え、中身を「かたまり」の列で持つ。
--   かたまり = {ro = 打ったローマ字, out = 本文に見せている文字列}。本文は out をつないだもの。
--   変換結果のかたまりは、サーバーが返す編集の単位 (かな1単位、漢字は読みを割り振った1字、英字は1字)
-- * 本文が変わったら、覚えている out の列と比べ、消えたかたまりはローマ字ごと消し、増えた文字は
--   新しいかたまりにする (ASCII は1字ずつ変換前のまま)。BS で日本語を1字消すとその字の読みのローマ字が
--   消え、残りはそのまま未確定で、後から打つものに合わせて変換し直される
-- * 変換結果が返ったら本文を書き換える。カーソルの手前 raw_tail 字 (打っているところ) だけは今の見え方のまま
-- * 確定（未確定部分を忘れる）のは insert モードを抜けたとき。ほかに、未確定部分が多すぎるときは
--   古い方から、カーソルから遠く離れた行はその行を確定する
-- * モデルに送るのは、カーソル行の末尾から前へさかのぼって最大 MAXLEN 字。前の行はスペースでつなぐ。
--   未確定部分は打ったローマ字、確定した行は元のローマ字で送る。context_lines が 1 以上なら、
--   前の行や行の中の日本語もそのまま送り、サーバーがローマ字に戻して文脈にする ("c" の要求)
local server = require("romakan.server")

local M = {}

local MAXLEN = 224 -- csrc/romakan.c の MAXLEN
local ns_pend = vim.api.nvim_create_namespace("romakan_pending") -- 未確定部分（範囲の extmark）
local ns_done = vim.api.nvim_create_namespace("romakan_done") -- 確定した行（行頭の extmark）

local cfg -- init.lua の opts
M.enabled = false

-- buf -> { regs = {未確定部分の mark id -> R}, done = {確定した行の mark id -> {text=確定後の行, romaji=そのローマ字}} }
-- R = { segs = かたまりの列, tail = 最後に打ったところ (ローマ字の位置),
--       res = 変換結果 {src = 送ったローマ字, outs = 1バイトごとの出力, starts = かたまりの始まりか} }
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
  bufs[buf] = bufs[buf] or { regs = {}, done = {} }
  return bufs[buf]
end

local function line_of(buf, row)
  return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

local function in_insert()
  return vim.api.nvim_get_mode().mode:find("^[iR]") ~= nil
end

local function fail(err)
  if not failed then
    failed = true
    vim.notify("romakan: " .. err, vim.log.levels.ERROR)
  end
end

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

---------------------------------------------------------------------------
-- かたまりの列

local function ro_of(segs)
  local t = {}
  for i, s in ipairs(segs) do t[i] = s.ro end
  return table.concat(t)
end

local function out_of(segs)
  local t = {}
  for i, s in ipairs(segs) do t[i] = s.out end
  return table.concat(t)
end

--- 本文の先頭 off バイトに収まるかたまりのローマ字の長さ
local function ro_at(segs, off)
  local o, r = 0, 0
  for _, s in ipairs(segs) do
    if o + #s.out > off then break end
    o, r = o + #s.out, r + #s.ro
  end
  return r
end

--- ローマ字の先頭 roff バイトに収まるかたまりの本文の長さ
local function out_at(segs, roff)
  local o, r = 0, 0
  for _, s in ipairs(segs) do
    if r + #s.ro > roff then break end
    o, r = o + #s.out, r + #s.ro
  end
  return o
end

--- 日本語をローマ字に戻す（サーバーの "r"）。読めなければ ""
local function to_romaji(text)
  if failed then return "" end
  return server.request(cfg, text, "r") or ""
end

--- 本文に増えた文字列をかたまりにする。ASCII は1字ずつ変換前のまま、ほかはローマ字に戻す
local function new_segs(text)
  local segs, i = {}, 1
  while i <= #text do
    if text:byte(i) < 128 then
      table.insert(segs, { ro = text:sub(i, i), out = text:sub(i, i) })
      i = i + 1
    else
      local j = i
      while j <= #text and text:byte(j) >= 128 do j = j + 1 end
      local s = text:sub(i, j - 1)
      table.insert(segs, { ro = to_romaji(s), out = s })
      i = j
    end
  end
  return segs
end

--- 覚えているかたまりの列と今の本文を比べる。前から一致するかたまりの数、後ろから一致する数、間の本文、
--- 前から一致した本文のバイト数。no_prefix なら後ろからだけ比べる
local function diff(segs, text, no_prefix)
  local i, np = 0, 0
  while np < #segs and not no_prefix do
    local o = segs[np + 1].out
    if text:sub(i + 1, i + #o) ~= o then break end
    i, np = i + #o, np + 1
  end
  local j, ns = #text, 0
  while np + ns < #segs do
    local o = segs[#segs - ns].out
    if j - #o < i or text:sub(j - #o + 1, j) ~= o then break end
    j, ns = j - #o, ns + 1
  end
  return np, ns, text:sub(i + 1, j), i
end

local function splice(segs, np, ns, mid)
  local t = {}
  for k = 1, np do table.insert(t, segs[k]) end
  for _, s in ipairs(mid) do table.insert(t, s) end
  for k = #segs - ns + 1, #segs do table.insert(t, segs[k]) end
  return t
end

--- 変換結果のかたまり {a, b, out} (ローマ字の a..b バイト)。見せる文字のないかたまり (消した空白など) は
--- 前のかたまりに入れる
local function groups(res)
  local gs = {}
  for i = 1, #res.src do
    local g = gs[#gs]
    if i == 1 or res.starts[i] then
      table.insert(gs, { a = i - 1, b = i, out = res.outs[i] })
    else
      g.b, g.out = i, g.out .. res.outs[i]
    end
  end
  local merged = {}
  for _, g in ipairs(gs) do
    local m = merged[#merged]
    if m and g.out == "" then
      m.b = g.b
    elseif m and m.out == "" then -- 先頭が空なら次のかたまりと合わせる
      m.b, m.out = g.b, g.out
    else
      table.insert(merged, g)
    end
  end
  return merged
end

--- 変換結果を当てはめたかたまりの列。ローマ字の zs..ze (打っているところ) は今のまま残す。
--- 結果が今のローマ字の途中までのものなら、そこまでだけ当てはめる
local function apply_res(R, zs, ze)
  local res, segs = R.res, R.segs
  if not res then return segs end
  local ro = ro_of(segs)
  local valid = 0
  while valid < #ro and valid < #res.src and ro:byte(valid + 1) == res.src:byte(valid + 1) do valid = valid + 1 end
  local gs = groups(res)
  -- 結果と今の列の両方でかたまりの境目になっているところで切り替える
  local rb, cb = { [0] = true }, { [0] = true }
  for _, g in ipairs(gs) do rb[g.b] = true end
  local o = 0
  for _, s in ipairs(segs) do
    o = o + #s.ro
    cb[o] = true
  end
  -- 送ってから打ち足したり消したりしたなら、送ったものの末尾 raw_tail 字は当てはめない
  -- (打ちかけの "d" が「で」になっているなど、後ろが続く前提で変換されていない)
  if res.src ~= ro then valid = math.min(valid, #res.src - (cfg.auto.raw_tail or 0)) end
  local A = math.max(0, math.min(zs or #ro, valid))
  while not (rb[A] and cb[A]) do A = A - 1 end
  local B -- 結果が今のローマ字全体のものなら、打っているところより後ろにも当てはめる
  if valid == #ro and #res.src == #ro then
    B = math.max(ze or #ro, A)
    while not (rb[B] and cb[B]) do B = B + 1 end
  end
  local new = {}
  for _, g in ipairs(gs) do
    if g.b <= A then table.insert(new, { ro = res.src:sub(g.a + 1, g.b), out = g.out }) end
  end
  o = 0
  for _, s in ipairs(segs) do
    if o >= A and o + #s.ro <= (B or #ro) then table.insert(new, s) end
    o = o + #s.ro
  end
  if B then
    for _, g in ipairs(gs) do
      if g.a >= B then table.insert(new, { ro = res.src:sub(g.a + 1, g.b), out = g.out }) end
    end
  end
  return new
end

local function stale(R)
  local ro = ro_of(R.segs)
  return #ro > 0 and not (R.res and R.res.src == ro)
end

---------------------------------------------------------------------------
-- 未確定部分

local function set_mark(buf, row, col, end_col, id)
  return vim.api.nvim_buf_set_extmark(buf, ns_pend, row, col, {
    id = id, end_row = row, end_col = end_col, hl_group = cfg.auto.hl,
    -- 範囲の先頭と末尾で打った文字も範囲に入るように gravity を付ける
    right_gravity = false, end_right_gravity = true,
  })
end

local function new_region(buf, row, col, segs, tail)
  local id = set_mark(buf, row, col, col + #out_of(segs))
  state(buf).regs[id] = { segs = segs, tail = tail }
  return id
end

--- 未確定部分の一覧。行・列の順
local function regions(buf)
  local st = state(buf)
  local list = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, 0, -1, { details = true })) do
    st.regs[m[1]] = st.regs[m[1]] or { segs = {} }
    table.insert(list, {
      id = m[1], row = m[2], col = m[3], end_row = m[4].end_row or m[2], end_col = m[4].end_col or m[3],
      R = st.regs[m[1]],
    })
  end
  return list
end

local function del_region(buf, id)
  vim.api.nvim_buf_del_extmark(buf, ns_pend, id)
  state(buf).regs[id] = nil
end

local function touches(r, cur)
  return cur and r.row == cur[1] and r.end_row == cur[1] and r.col <= cur[2] and cur[2] <= r.end_col
end

--- 本文の変化を未確定部分のかたまりに映す。cursor があり、そこに触れる未確定部分がなければ空の範囲を
--- 置く（そこから打つ文字が範囲に入る）
local function sync(buf, cur)
  local st = state(buf)
  -- 重なった範囲（隣り合った範囲の境目で打った）は、前の範囲のものにする
  local prev
  for _, r in ipairs(regions(buf)) do
    if prev and prev.end_row == r.row and r.col < prev.end_col then
      r.col = math.min(prev.end_col, r.end_col)
      r.end_row = math.max(r.end_row, r.row)
      vim.api.nvim_buf_set_extmark(buf, ns_pend, r.row, r.col, {
        id = r.id, end_row = r.end_row, end_col = r.end_col, hl_group = cfg.auto.hl,
        right_gravity = false, end_right_gravity = true,
      })
    end
    prev = r
  end

  for _, r in ipairs(regions(buf)) do
    local R = r.R
    if r.end_row > r.row then
      -- 範囲の中で改行した。最初の行の分と最後の行の分に分ける（間の行は普通の文字列）
      local lines = vim.api.nvim_buf_get_text(buf, r.row, r.col, r.end_row, r.end_col, {})
      local first, last = lines[1], lines[#lines]
      local np, _, _, i = diff(R.segs, first)
      local a = splice(R.segs, np, 0, new_segs(first:sub(i + 1)))
      local rest = {}
      for k = np + 1, #R.segs do table.insert(rest, R.segs[k]) end
      local _, ns, mid = diff(rest, last, true)
      local ind = #mid:match("^%s*") -- 自動インデントは範囲に入れない
      local b = splice(rest, 0, ns, new_segs(mid:sub(ind + 1)))
      set_mark(buf, r.row, r.col, r.col + #first, r.id)
      R.segs, R.tail = a, nil
      local tail = cur and cur[1] == r.end_row and ro_at(b, cur[2] - ind) or nil
      new_region(buf, r.end_row, ind, b, tail)
    else
      local text = line_of(buf, r.row):sub(r.col + 1, r.end_col)
      if text ~= out_of(R.segs) then
        local np, ns, mid = diff(R.segs, text)
        R.segs = splice(R.segs, np, ns, new_segs(mid))
        if touches(r, cur) then R.tail = ro_at(R.segs, cur[2] - r.col) end
      end
    end
  end

  -- ローマ字に戻せなかった文字列 (絵文字など) のところで範囲を分ける。その文字列は範囲の外にする
  for _, r in ipairs(regions(buf)) do
    local R = r.R
    if r.end_row == r.row then
      local parts, cur_part, col, c = {}, {}, r.col, r.col
      for _, s in ipairs(R.segs) do
        if s.ro == "" and s.out ~= "" then
          table.insert(parts, { col = col, segs = cur_part })
          c = c + #s.out
          cur_part, col = {}, c
        else
          table.insert(cur_part, s)
          c = c + #s.out
        end
      end
      if #parts > 0 then
        table.insert(parts, { col = col, segs = cur_part })
        del_region(buf, r.id)
        for _, p in ipairs(parts) do
          if #p.segs > 0 then new_region(buf, r.row, p.col, p.segs) end
        end
      end
    end
  end

  -- 本文が空になった範囲は、カーソルのところ以外は消す
  local here = false
  for _, r in ipairs(regions(buf)) do
    if touches(r, cur) then
      here = true
    elseif r.end_row == r.row and r.col == r.end_col then
      del_region(buf, r.id)
    end
  end
  if cur and not here then new_region(buf, cur[1], cur[2], {}) end

  local live = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, 0, -1, {})) do live[m[1]] = true end
  for id in pairs(st.regs) do
    if not live[id] then st.regs[id] = nil end
  end
end

--- 範囲 r の本文をかたまりの列 segs に書き換える。cur (カーソル) はずらす
local function replace(buf, r, segs, cur)
  local old, new = out_of(r.R.segs), out_of(segs)
  local inside = cur and cur[1] == r.row and r.col < cur[2] and cur[2] < r.end_col
  local cur_ro = inside and ro_at(r.R.segs, cur[2] - r.col)
  r.R.segs = segs
  if old == new then return false end
  -- 隣り合う範囲の印が書き換えた文字列の側にずれないよう、後で置き直す
  local near = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_pend, { r.row, 0 }, { r.row, -1 }, { details = true })) do
    local d = m[4]
    if m[1] ~= r.id and (d.end_row or m[2]) == r.row and (d.end_col == r.col or m[3] == r.end_col) then
      table.insert(near, { id = m[1], col = m[3], end_col = d.end_col })
    end
  end
  vim.api.nvim_buf_set_text(buf, r.row, r.col, r.row, r.end_col, { new })
  set_mark(buf, r.row, r.col, r.col + #new, r.id)
  for _, m in ipairs(near) do
    local shift = m.col >= r.end_col and #new - (r.end_col - r.col) or 0
    set_mark(buf, r.row, m.col + shift, m.end_col + (m.end_col > r.col and shift or 0), m.id)
  end
  if cur and cur[1] == r.row then
    if cur[2] >= r.end_col then
      cur[2] = cur[2] + #new - (r.end_col - r.col)
    elseif inside then
      cur[2] = r.col + out_at(segs, cur_ro)
    end
  end
  r.end_col = r.col + #new
  return true
end

--- 変換結果を本文に映す。カーソルのある範囲は、最後に打ったところの手前 raw_tail 字を今のまま残す
local function render(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local current = buf == vim.api.nvim_get_current_buf()
  local cur = current and in_insert() and cursor()
  local list = regions(buf)
  local changed = false
  for i = #list, 1, -1 do -- 後ろから書き換える（同じ行の前の範囲の位置が変わらないように）
    local r = list[i]
    if r.end_row == r.row then
      local R, zs, ze = r.R, nil, nil
      -- カーソルが最後に打ったところにあるときだけ（矢印キーなどで離れたら全部変換結果にする）
      if touches(r, cur) and R.tail and ro_at(R.segs, cur[2] - r.col) == R.tail then
        local t = R.tail
        zs, ze = math.max(t - (cfg.auto.raw_tail or 0), 0), t
      end
      changed = replace(buf, r, apply_res(R, zs, ze), cur) or changed
    end
  end
  if cur and changed then pcall(vim.api.nvim_win_set_cursor, 0, { cur[1] + 1, cur[2] }) end
end

---------------------------------------------------------------------------
-- モデルに送る文脈

--- markdown のリスト・見出し・引用で始まる行。前の行とつなぐと記号が文の途中に来る ("- " が「ー」になる)
local function block_start(text)
  return text:find("^%s*[-*+>]%s") or text:find("^%s*%d+[.)]%s") or text:find("^%s*#+%s")
end

local function by_row(buf)
  local t = {}
  for _, r in ipairs(regions(buf)) do
    if r.end_row == r.row then
      t[r.row] = t[r.row] or {}
      table.insert(t[r.row], r)
    end
  end
  return t
end

--- 行 row を文脈の断片に分ける。{kind, text = 送る文字列, col, end_col, r = 未確定部分}
--- kind: "reg" 未確定部分 (打ったローマ字), "mem" 確定した行 (元のローマ字), "ascii", "jp" (ASCII 以外)
local function pieces(buf, row, regs)
  local line = line_of(buf, row)
  local st = state(buf)
  local rs = regs[row] or {}
  local ps, pos = {}, 0
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_done, { row, 0 }, { row, 0 }, {})) do
    local d = st.done[m[1]]
    if d and pos == 0 and line:sub(1, #d.text) == d.text and not (rs[1] and rs[1].col < #d.text) then
      table.insert(ps, { kind = "mem", text = d.romaji, col = 0, end_col = #d.text })
      pos = #d.text
    end
  end
  local function plain(s, e)
    local i = s
    while i < e do
      local ascii, j = line:byte(i + 1) < 128, i
      while j < e and (line:byte(j + 1) < 128) == ascii do j = j + 1 end
      table.insert(ps, { kind = ascii and "ascii" or "jp", text = line:sub(i + 1, j), col = i, end_col = j })
      i = j
    end
  end
  for _, r in ipairs(rs) do
    if r.col >= pos then
      plain(pos, r.col)
      table.insert(ps, { kind = "reg", text = ro_of(r.R.segs), col = r.col, end_col = r.end_col, r = r })
      pos = r.end_col
    end
  end
  plain(pos, #line)
  return ps
end

local function total_len(list)
  local n = 0
  for _, p in ipairs(list) do n = n + #p.text end
  return n
end

--- 断片の後ろ n バイトだけ残す。なるべく空白の後ろで切る（space_only なら空白でしか切らない）。
--- 日本語は字の途中で切らない
local function cut_front(p, n, space_only)
  local s = #p.text - n
  if p.kind == "jp" then
    while s < #p.text and p.text:byte(s + 1) >= 0x80 and p.text:byte(s + 1) < 0xc0 do s = s + 1 end
  else
    local sp = p.text:find("%s", s + 1)
    if sp and sp - s <= n / 2 then s = sp elseif space_only then return false end
  end
  p.text = p.text:sub(s + 1)
  return p.text ~= ""
end

local function trim(list)
  local f, l = list[1], list[#list]
  if f and f.kind ~= "reg" then f.text = f.text:gsub("^%s+", "") end
  if l and l.kind ~= "reg" then l.text = l.text:gsub("%s+$", "") end
  while list[1] and list[1].kind ~= "reg" and list[1].text == "" do table.remove(list, 1) end
  while list[#list] and list[#list].kind ~= "reg" and list[#list].text == "" do table.remove(list) end
end

--- 行 row の col を含む文脈を作る。送る文字列と、それに含まれる未確定部分
---@return table {text, entries = {{id, off = text での位置, src = ローマ字}}, ctx = 日本語を含む, cut = 分ける未確定部分}
local function window(buf, row, col, id)
  local ctx_lines = cfg.auto.context_lines or 0
  local ctx = ctx_lines > 0
  local function brk(p) return p.kind == "jp" and not ctx end
  local regs = by_row(buf)
  local ps = pieces(buf, row, regs)
  local w = { text = "", entries = {}, ctx = false }
  local k
  for i, p in ipairs(ps) do -- col を含む断片。未確定部分を優先 (id があればその未確定部分)
    if id then
      if p.r and p.r.id == id then k = i end
    elseif p.col <= col and col <= p.end_col and (not k or p.kind == "reg") then
      k = i
    end
  end
  if not k or brk(ps[k]) then return w end
  local s, e = k, k
  while s > 1 and not brk(ps[s - 1]) do s = s - 1 end
  while e < #ps and not brk(ps[e + 1]) do e = e + 1 end
  local at_bol = s == 1 and not block_start(line_of(buf, row))
  local list = {}
  for i = s, e do list[#list + 1] = ps[i] end
  local target = list[k - s + 1]
  trim(list)
  -- 長すぎるなら、後ろの断片、前の断片の順に落とす
  while total_len(list) > MAXLEN and list[#list] ~= target do
    local p, over = list[#list], total_len(list) - MAXLEN
    if p.kind ~= "reg" and #p.text > over then
      p.text = p.text:sub(1, #p.text - over)
    else
      table.remove(list)
    end
  end
  while total_len(list) > MAXLEN and list[1] ~= target do
    local p, over = list[1], total_len(list) - MAXLEN
    if p.kind ~= "reg" and #p.text > over then
      cut_front(p, #p.text - over)
      at_bol = false
      break
    end
    table.remove(list, 1)
    at_bol = false
  end
  if total_len(list) > MAXLEN then -- 打っている未確定部分だけで長すぎる。分けてからやり直す
    if target.kind == "reg" then w.cut = { id = target.r.id, keep = MAXLEN } end
    return w
  end
  local rows, total = { list }, total_len(list)

  -- 前の行をさかのぼる。未確定部分か確定した行のローマ字があるか、context_lines 行以内の行
  local r = row - 1
  while at_bol and r >= 0 and total < MAXLEN - 1 do
    local pl = pieces(buf, r, regs)
    local known = regs[r] ~= nil or (pl[1] and pl[1].kind == "mem")
    if not known and not (ctx and row - r <= ctx_lines) then break end
    trim(pl)
    if #pl == 0 or brk(pl[#pl]) then break end
    local s2 = #pl
    while s2 > 1 and not brk(pl[s2 - 1]) do s2 = s2 - 1 end
    at_bol = s2 == 1 and not block_start(line_of(buf, r))
    local l2 = { unpack(pl, s2) }
    trim(l2)
    if #l2 == 0 then break end
    if not ctx and cfg.auto.sentence_break and l2[#l2].text:find("[.!?]$") then break end
    if total + 1 + total_len(l2) > MAXLEN then -- 入るところだけ。単語の途中や未確定部分の途中は入れない
      while #l2 > 0 and total + 1 + total_len(l2) > MAXLEN do
        local p, over = l2[1], total + 1 + total_len(l2) - MAXLEN
        if p.kind ~= "reg" and #p.text > over and cut_front(p, #p.text - over, p.kind ~= "jp") then break end
        table.remove(l2, 1)
      end
      if #l2 > 0 then table.insert(rows, 1, l2) end
      break
    end
    table.insert(rows, 1, l2)
    total = total + 1 + total_len(l2)
    r = r - 1
  end

  local texts, o = {}, 0
  for i, l in ipairs(rows) do
    if i > 1 then o = o + 1 end
    local t = {}
    for _, p in ipairs(l) do
      if p.kind == "reg" then table.insert(w.entries, { id = p.r.id, off = o, src = p.text }) end
      if p.kind == "jp" then w.ctx = true end
      table.insert(t, p.text)
      o = o + #p.text
    end
    texts[i] = table.concat(t)
  end
  w.text = table.concat(texts, " ")
  return w
end

--- サーバーへの要求の印。p: 1バイトごと、g: かたまりの始まり、c: 日本語を文脈にする
local function flags(w) return w.ctx and "pgc" or "pg" end

--- サーバーの応答を未確定部分ごとの結果にする
local function apply_out(buf, w, out)
  local outs, starts = {}, {}
  for rec in out:gmatch("([^\31]*)\31") do
    local s = rec:byte(1) == 29
    table.insert(starts, s)
    table.insert(outs, s and rec:sub(2) or rec)
  end
  if #outs ~= #w.text then
    return fail("変換サーバーが古い。:RomakanRestart で起動し直してください")
  end
  local st = state(buf)
  for _, en in ipairs(w.entries) do
    local R = st.regs[en.id]
    if R and vim.api.nvim_buf_get_extmark_by_id(buf, ns_pend, en.id, {})[1] then
      R.res = {
        src = en.src,
        outs = { unpack(outs, en.off + 1, en.off + #en.src) },
        starts = { unpack(starts, en.off + 1, en.off + #en.src) },
      }
    end
  end
end

--- 長すぎる未確定部分を、後ろが keep バイト以下になるように二つに分ける。なるべく文末か空白の後ろで分ける。
--- 前の部分は別に（後ろを文脈にせず）変換する
local function split(buf, cut)
  local R = state(buf).regs[cut.id]
  local m = vim.api.nvim_buf_get_extmark_by_id(buf, ns_pend, cut.id, { details = true })
  if not R or not m[1] then return end
  local ro, o, k, best = ro_of(R.segs), 0, nil, nil
  for i, s in ipairs(R.segs) do
    o = o + #s.ro
    if #ro - o <= cut.keep and i < #R.segs then
      k = k or i -- 後ろが keep 以下になる最初の境目
      if #ro - o >= cut.keep / 2 and s.ro:find("[.!?%s]$") then best = i end
    end
  end
  k = best or k
  if not k then return end
  local a, b = {}, {}
  o = 0
  for i, s in ipairs(R.segs) do
    table.insert(i <= k and a or b, s)
    if i <= k then o = o + #s.ro end
  end
  local col = m[2]
  set_mark(buf, m[1], col, col + #out_of(a), cut.id)
  R.segs, R.res = a, nil
  local tail = R.tail and R.tail - o
  R.tail = nil
  return new_region(buf, m[1], col + #out_of(a), b, tail and tail >= 0 and tail or nil)
end

---------------------------------------------------------------------------
-- 確定

--- 未確定部分を確定する（変換結果を本文に書いて忘れる）。pick(range) で選んだものだけ（なければ全部）
function M.commit(buf, pick)
  buf = buf or vim.api.nvim_get_current_buf()
  if not bufs[buf] or not vim.api.nvim_buf_is_valid(buf) then return end
  sync(buf)
  gen = gen + 1
  local st = state(buf)
  local picked = {}
  for _, r in ipairs(regions(buf)) do
    if r.end_row == r.row and (not pick or pick(r)) then picked[r.id] = true end
  end
  -- 結果が古いものを変換し直す。前の行を文脈にし、長すぎれば分ける（分けたものも確定する）
  local tried = {}
  for _ = 1, 100 do
    local r
    for _, x in ipairs(regions(buf)) do
      if picked[x.id] and not tried[x.id] and x.end_row == x.row and stale(x.R) then r = x; break end
    end
    if not r or failed then break end
    tried[r.id] = true
    local w = window(buf, r.row, r.end_col, r.id)
    for _ = 1, 20 do
      if not w.cut then break end
      local id = split(buf, w.cut)
      if not id then break end
      picked[id] = true
      local m = vim.api.nvim_buf_get_extmark_by_id(buf, ns_pend, r.id, { details = true })
      w = window(buf, m[1], m[3].end_col, r.id)
    end
    if #w.entries > 0 and not w.cut then
      local out, err = server.request(cfg, w.text, flags(w))
      if out then apply_out(buf, w, out) else fail(err) end
    end
    if stale(r.R) and not failed then -- 文脈に入れられなかった。これだけで変換する
      local ro = ro_of(r.R.segs)
      local out, err = server.request(cfg, ro, "pg")
      if out then
        apply_out(buf, { text = ro, entries = { { id = r.id, off = 0, src = ro } } }, out)
      else
        fail(err)
      end
    end
  end
  local list = vim.tbl_filter(function(r) return picked[r.id] and r.end_row == r.row end, regions(buf))

  local win = vim.fn.bufwinid(buf)
  local cur
  if win ~= -1 then
    local c = vim.api.nvim_win_get_cursor(win)
    cur = { c[1] - 1, c[2] }
  end
  local rows = {}
  for i = #list, 1, -1 do -- 後ろから書き換える
    local r = list[i]
    replace(buf, r, apply_res(r.R), cur)
    rows[r.row] = true
  end
  -- 行のローマ字を覚えておく（次の行を打つときの文脈にする）。日本語の部分がある行は覚えない
  local regs = by_row(buf)
  for row in pairs(rows) do
    local parts, ok = {}, true
    for _, p in ipairs(pieces(buf, row, regs)) do
      if p.kind == "jp" then ok = false end
      table.insert(parts, p.text)
    end
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns_done, { row, 0 }, { row, 0 }, {})) do
      vim.api.nvim_buf_del_extmark(buf, ns_done, m[1])
      st.done[m[1]] = nil
    end
    if ok then
      st.done[vim.api.nvim_buf_set_extmark(buf, ns_done, row, 0, {})] = { text = line_of(buf, row), romaji = table.concat(parts) }
    end
  end
  for _, r in ipairs(list) do del_region(buf, r.id) end
  if cur then pcall(vim.api.nvim_win_set_cursor, win, { cur[1] + 1, cur[2] }) end
  if not pick then
    vim.api.nvim_buf_clear_namespace(buf, ns_pend, 0, -1)
    st.regs = {}
  end
end

---------------------------------------------------------------------------
-- 変換の要求

--- 文脈 w に、結果が今の文字列のものでない未確定部分があるか
local function has_stale(buf, w)
  local st = state(buf)
  for _, en in ipairs(w.entries) do
    local R = st.regs[en.id]
    if R and stale(R) then return true end
  end
  return false
end

--- 結果が今の文字列のものでない未確定部分を一つ選び、それを含む文脈を返す（なければ nil）。
--- 文脈に入れられないものは選ばない。選ぶと何度も送り直すことになる
local function stale_window(buf)
  for _, r in ipairs(regions(buf)) do
    if r.end_row == r.row and stale(r.R) then
      local w = window(buf, r.row, r.end_col, r.id)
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
  if not in_insert() then return end
  local cur = cursor()
  local w = window(buf, cur[1], cur[2])
  if w.cut then -- 打っている未確定部分が長すぎる。分ける
    split(buf, w.cut)
    w = window(buf, cur[1], cur[2])
  end
  -- カーソルのところに変換し直すものがなければ、カーソルの文脈に入らない未確定部分
  -- (Enter で次の行に移った . で終わる行など) を変換する
  if not has_stale(buf, w) then w = stale_window(buf) end
  if not w or not has_stale(buf, w) then return end
  local g = gen
  local req = { buf = buf, time = vim.uv.now() }
  inflight, last_send = req, req.time
  M._last_sent = w.text
  server.request_async(cfg, w.text, flags(w), function(out, err)
    if inflight == req then inflight = nil end
    if not out then return fail(err) end
    if g == gen and vim.api.nvim_buf_is_valid(buf) then
      apply_out(buf, w, out)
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
  local list = regions(buf)
  local far, total = {}, 0
  for _, r in ipairs(list) do
    local n = #ro_of(r.R.segs)
    if math.abs(r.row - row) > cfg.auto.commit_distance then far[r.id] = true end
    total = total + n
  end
  if total > cfg.auto.max_pending then
    for _, r in ipairs(list) do -- 上から MAXLEN 字以下になるまで。カーソルのところからは残す
      if total <= MAXLEN or r.row > row or r.row == row and r.end_col >= col then break end
      far[r.id] = true
      total = total - #ro_of(r.R.segs)
    end
  end
  if next(far) then M.commit(buf, function(r) return far[r.id] end) end
end

local function on_change(buf)
  sync(buf, cursor())
  overflow(buf)
  render(buf)
  M.schedule(buf)
end

function M.setup(opts)
  cfg = opts
  vim.api.nvim_set_hl(0, "RomakanPending", { default = true, underline = true })
  local group = vim.api.nvim_create_augroup("romakan_auto", { clear = true })
  vim.api.nvim_create_autocmd("InsertEnter", { group = group, callback = function(a)
    if M.active(a.buf) then sync(a.buf, cursor()) end
  end })
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP" }, { group = group, callback = function(a)
    if M.active(a.buf) then on_change(a.buf) end
  end })
  vim.api.nvim_create_autocmd("CursorMovedI", { group = group, callback = function(a)
    if not M.active(a.buf) then return end
    sync(a.buf, cursor())
    overflow(a.buf)
    render(a.buf) -- カーソルが離れた未確定部分は、打っているところも変換結果にする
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
    end
  end })
  vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(a) bufs[a.buf] = nil end })
  if opts.auto.enabled then M.enable() end
end

function M.enable()
  M.enabled, failed = true, false
  local buf = vim.api.nvim_get_current_buf()
  if in_insert() and M.active(buf) then sync(buf, cursor()) end
end

--- オフにする。未確定部分は確定する
function M.disable()
  M.enabled = false
  if timer then timer:stop() end
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_valid(buf) then
      M.commit(buf)
      vim.api.nvim_buf_clear_namespace(buf, ns_pend, 0, -1)
    end
  end
end

-- テスト用
M._ns = { pend = ns_pend, done = ns_done }
M._window = function(buf, row, col) return window(buf == 0 and vim.api.nvim_get_current_buf() or buf, row, col) end
M._bufs = bufs
M._sync = function(buf) sync(buf == 0 and vim.api.nvim_get_current_buf() or buf, cursor()) end

return M
