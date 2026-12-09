-- C の変換サーバーのビルドと、モデル・辞書のダウンロード。どれも build/ (git 管理外) に置く
local M = {}

function M.paths(opts)
  local dir = vim.fs.joinpath(opts.plugin_dir, "build")
  return {
    dir = dir,
    src = vim.fs.joinpath(opts.plugin_dir, "csrc", "romakan.c"),
    bin = vim.fs.joinpath(dir, "romakan"),
    model = vim.fs.joinpath(dir, "model.bin"),
    url = vim.fs.joinpath(dir, "model.url"), -- どの URL から落としたか
    dict = vim.fs.joinpath(dir, "dict.txt"),
    dict_url = vim.fs.joinpath(dir, "dict.url"),
  }
end

--- ダウンロードするもの: { url, 置き場所, URL を覚えておくファイル, 名前 }
local function files(opts)
  local p = M.paths(opts)
  local fs = { { opts.model_url, p.model, p.url, "モデル" } }
  if opts.dict_url then table.insert(fs, { opts.dict_url, p.dict, p.dict_url, "辞書" }) end
  return fs
end

local function fresh(f)
  local ok, lines = pcall(vim.fn.readfile, f[3])
  return vim.uv.fs_stat(f[2]) ~= nil and ok and lines[1] == f[1]
end

--- ビルド済みで、C のソースより新しいか
function M.built(opts)
  local p = M.paths(opts)
  local bin, src = vim.uv.fs_stat(p.bin), vim.uv.fs_stat(p.src)
  return bin ~= nil and src ~= nil and bin.mtime.sec >= src.mtime.sec
end

--- ビルドする（1秒もかからないので待つ）
---@return boolean ok, string|nil err
function M.build(opts)
  local p = M.paths(opts)
  if vim.fn.executable(opts.cc) ~= 1 then return false, "C コンパイラが見つからない: " .. opts.cc end
  vim.fn.mkdir(p.dir, "p")
  local tmp = p.bin .. ".tmp"
  local res
  -- -march=native が使えないコンパイラでは外してやり直す
  for _, flags in ipairs({ { "-march=native" }, {} }) do
    local cmd = vim.list_extend({ opts.cc, "-O3", "-ffast-math" }, flags)
    res = vim.system(vim.list_extend(cmd, { "-o", tmp, p.src, "-lm" }), { text = true }):wait()
    if res.code == 0 then
      local ok, err = vim.uv.fs_rename(tmp, p.bin)
      return ok ~= nil, err
    end
  end
  return false, "ビルドに失敗した\n" .. (res.stderr or "")
end

--- 辞書を使うなら、そのパス (ダウンロード済みのときだけ)
function M.dict(opts)
  local p = M.paths(opts)
  return opts.dict_url and vim.uv.fs_stat(p.dict) and p.dict or nil
end

--- opts.model_url のモデルと opts.dict_url の辞書が入っているか
function M.downloaded(opts)
  return vim.iter(files(opts)):all(fresh)
end

--- モデルと辞書のうち、入っていないか URL が変わったものをダウンロードする（裏で動く）。
--- all なら全部落とし直す。終わったら cb(err) を呼ぶ
function M.download(opts, all, cb)
  local p = M.paths(opts)
  if vim.fn.executable("curl") ~= 1 then return cb("curl が見つからない") end
  vim.fn.mkdir(p.dir, "p")
  local todo = vim.tbl_filter(function(f) return all or not fresh(f) end, files(opts))
  local function step(i)
    local f = todo[i]
    if not f then return cb(nil) end
    local tmp = f[2] .. ".tmp"
    vim.system({ "curl", "-fsSL", "-o", tmp, f[1] }, { text = true }, vim.schedule_wrap(function(res)
      if res.code ~= 0 then
        vim.uv.fs_unlink(tmp)
        return cb(f[4] .. "をダウンロードできない: " .. f[1] .. "\n" .. (res.stderr or ""))
      end
      local ok, err = vim.uv.fs_rename(tmp, f[2])
      if not ok then return cb(err) end
      vim.fn.writefile({ f[1] }, f[3])
      step(i + 1)
    end))
  end
  step(1)
end

return M
