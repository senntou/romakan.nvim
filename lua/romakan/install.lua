-- C の変換サーバーのビルドとモデルのダウンロード。どちらも build/ (git 管理外) に置く
local M = {}

function M.paths(opts)
  local dir = vim.fs.joinpath(opts.plugin_dir, "build")
  return {
    dir = dir,
    src = vim.fs.joinpath(opts.plugin_dir, "csrc", "romakan.c"),
    bin = vim.fs.joinpath(dir, "romakan"),
    model = vim.fs.joinpath(dir, "model.bin"),
    url = vim.fs.joinpath(dir, "model.url"), -- どの URL から落としたか
  }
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

--- opts.model_url のモデルが入っているか
function M.downloaded(opts)
  local p = M.paths(opts)
  local ok, lines = pcall(vim.fn.readfile, p.url)
  return vim.uv.fs_stat(p.model) ~= nil and ok and lines[1] == opts.model_url
end

--- モデルをダウンロードする（裏で動く）。終わったら cb(err) を呼ぶ
function M.download(opts, cb)
  local p = M.paths(opts)
  if vim.fn.executable("curl") ~= 1 then return cb("curl が見つからない") end
  vim.fn.mkdir(p.dir, "p")
  local tmp = p.model .. ".tmp"
  vim.system({ "curl", "-fsSL", "-o", tmp, opts.model_url }, { text = true }, vim.schedule_wrap(function(res)
    if res.code ~= 0 then
      vim.uv.fs_unlink(tmp)
      return cb("モデルをダウンロードできない: " .. opts.model_url .. "\n" .. (res.stderr or ""))
    end
    local ok, err = vim.uv.fs_rename(tmp, p.model)
    if ok then vim.fn.writefile({ opts.model_url }, p.url) end
    cb(not ok and err or nil)
  end))
end

return M
