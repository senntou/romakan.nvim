-- 変換サーバー (csrc/romakan.c) を常駐させ、"<id>\t<text>" を1行ずつやりとりする
-- request は結果が返るまで待つ。request_async は返ったら callback を呼ぶ
local install = require("romakan.install")

local M = {}

local job        -- vim.SystemObj
local ready = false
local exited     -- 終了したときの vim.SystemCompleted
local pending = "" -- stdout の改行待ちの断片
local results = {} -- id -> 応答
local callbacks = {} -- id -> request_async の callback
local stderr = {}
local next_id = 0
local gen = 0      -- 再起動のたびに増やす。古いサーバーからの通知を無視するため

local function on_stdout(data)
  pending = pending .. data
  while true do
    local nl = pending:find("\n", 1, true)
    if not nl then break end
    local line = pending:sub(1, nl - 1)
    pending = pending:sub(nl + 1)
    local id, out = line:match("^(%d+)%a*\t(.*)$")
    if line == "ready" then
      ready = true
    elseif id then
      id = tonumber(id)
      local cb = callbacks[id]
      callbacks[id] = nil
      if cb then vim.schedule(function() cb(out) end) else results[id] = out end
    end
  end
end

local function stderr_tail()
  local s = table.concat(stderr)
  return s:sub(-1500)
end

function M.running()
  return job ~= nil and exited == nil
end

function M.start(opts)
  if M.running() then return true end
  local p = install.paths(opts)
  if not vim.uv.fs_stat(p.model) then
    return false, "モデルがない。:RomakanInstall を実行してください"
  end
  if not install.built(opts) then
    local ok, err = install.build(opts)
    if not ok then return false, err end
  end
  ready, exited, pending, results, callbacks, stderr = false, nil, "", {}, {}, {}
  gen = gen + 1
  local g = gen
  local ok, obj = pcall(vim.system, { p.bin, p.model, install.dict(opts) }, {
    stdin = true,
    stdout = function(_, d) if d and g == gen then on_stdout(d) end end,
    stderr = function(_, d) if d and g == gen then table.insert(stderr, d) end end,
  }, function(res)
    if g ~= gen then return end
    exited = res
    local cbs = callbacks
    callbacks = {}
    vim.schedule(function()
      for _, cb in pairs(cbs) do cb(nil, "サーバーが終了した (code " .. res.code .. ")\n" .. stderr_tail()) end
    end)
  end)
  if not ok then return false, tostring(obj) end
  job = obj
  return true
end

function M.stop()
  if M.running() then job:kill("sigterm") end
  job = nil
  local cbs = callbacks
  callbacks = {}
  for _, cb in pairs(cbs) do vim.schedule(function() cb(nil, "サーバーを止めた") end) end
end

local function send(text, flags)
  next_id = next_id + 1
  job:write(next_id .. (flags or "") .. "\t" .. text:gsub("[%z\n]", " ") .. "\n")
  return next_id
end

--- text を変換して、返ったら cb(out) か cb(nil, err) を呼ぶ。待たない
--- flags = "p" なら 1 バイトごとの出力を \x1f で区切って返す (csrc/romakan.c)
function M.request_async(opts, text, flags, cb)
  local ok, err = M.start(opts)
  if not ok then return vim.schedule(function() cb(nil, err) end) end
  callbacks[send(text, flags)] = cb -- 読み込み中でも書いておけば、読み込み後に変換される
end

--- text を変換する。終わるまで待つ（打鍵はその間 typeahead に溜まる）
---@return string|nil out, string|nil err
function M.request(opts, text, flags)
  local ok, err = M.start(opts)
  if not ok then return nil, err end
  if not ready then
    vim.api.nvim_echo({ { "romakan: モデルを読み込み中…", "Comment" } }, false, {})
    vim.cmd.redraw()
    local _, why = vim.wait(opts.startup_timeout, function() return ready or exited ~= nil end, 20)
    vim.api.nvim_echo({ { "" } }, false, {})
    if not ready and why == -2 and exited == nil then
      return nil, "モデルを読み込み中（もう一度 <C-k> を押してください）"
    end
    if not ready then
      local msg = exited and ("サーバーが終了した (code " .. exited.code .. ")\n" .. stderr_tail())
        or "サーバーの起動がタイムアウトした"
      M.stop()
      return nil, msg
    end
  end
  local id = send(text, flags)
  vim.wait(opts.timeout, function() return results[id] ~= nil or exited ~= nil end, 5)
  local res = results[id]
  results[id] = nil
  if not res then
    return nil, exited and ("サーバーが終了した\n" .. stderr_tail()) or "変換がタイムアウトした"
  end
  return res
end

return M
