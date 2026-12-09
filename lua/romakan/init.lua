-- romakan: ローマ字 -> 漢字かな交じり文の変換 (文字単位 BERT を C で推論する。csrc/romakan.c)
--   insert モードの <C-k>: カーソル直前のローマ字（直前の日本語の後ろ、なければ行頭からカーソルまで）を変換する
--   英字はそのまま残るので koregitdepushsiteoite. のように混ぜて打てる
--   u で変換前のローマ字に戻せる
local install = require("romakan.install")
local server = require("romakan.server")

local M = {}

M.opts = {
  cc = "cc",
  model_url = "https://github.com/senntou/romakan.nvim/releases/download/v1/model.bin",
  startup_timeout = 60000, -- ms
  timeout = 5000, -- ms
}

local function notify_err(err)
  vim.notify("romakan: " .. err, vim.log.levels.ERROR)
end

--- 変換する文字列。サーバーを使う
---@return string|nil
function M.convert_text(text)
  local out, err = server.request(M.opts, text)
  if not out then notify_err(err) end
  return out
end

--- カーソル直前のローマ字を変換して置き換える（insert モード用）
function M.convert_before_cursor()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local before = vim.api.nvim_get_current_line():sub(1, col)
  -- 直前の日本語の後ろ（なければ行頭）からカーソルまで。先頭の空白は含めない。
  -- 間の空白・英語・markdown の記号 (- 1. # >) はモデルがそのまま残す
  local s = before:find("[\1-\127]*$")
  s = before:find("%S", s) or #before + 1
  local src = before:sub(s)
  if src == "" or not src:find("%a") then return end
  local out = M.convert_text(src)
  if not out or out == src then return end
  vim.api.nvim_buf_set_text(0, row - 1, s - 1, row - 1, col, { out })
  vim.api.nvim_win_set_cursor(0, { row, s - 1 + #out })
end

function M.setup(opts)
  M.opts = vim.tbl_extend("force", M.opts, opts or {})
  M.opts.plugin_dir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))

  vim.api.nvim_create_user_command("RomakanConvert", function(a)
    local out = M.convert_text(a.args)
    if out then print(out) end
  end, { nargs = "+", desc = "romakan: ローマ字を変換して表示" })
  vim.api.nvim_create_user_command("RomakanRestart", function()
    server.stop()
    local ok, err = server.start(M.opts)
    if not ok then notify_err(err) end
  end, { desc = "romakan: 変換サーバーを再起動" })
  -- ! を付けると、同じモデルでもダウンロードし直す
  vim.api.nvim_create_user_command("RomakanInstall", function(a)
    local ok, err = install.build(M.opts)
    if not ok then return notify_err(err) end
    if not a.bang and install.downloaded(M.opts) then
      server.stop()
      return vim.notify("romakan: ビルドした。モデルは最新")
    end
    vim.notify("romakan: モデルをダウンロード中… (64MB)")
    install.download(M.opts, function(e)
      if e then return notify_err(e) end
      server.stop()
      vim.notify("romakan: インストール完了")
    end)
  end, { bang = true, desc = "romakan: ビルドとモデルのダウンロード" })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("romakan", { clear = true }),
    callback = server.stop,
  })
end

return M
