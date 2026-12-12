-- romakan: ローマ字 -> 漢字かな交じり文の変換 (文字単位 BERT を C で推論する。csrc/romakan.c)
--   convert_before_cursor(): カーソル直前のローマ字（直前の日本語の後ろ、なければ行頭からカーソルまで）を
--     変換する。キーは設定側で insert モードに割り当てる（README の例では <C-k>）
--   :RomakanAuto: 打つそばから変換して本文を書き換え、insert モードを抜けたら確定する (auto.lua)
--   英字はそのまま残るので koregitdepushsiteoite. のように混ぜて打てる
--   u で変換前のローマ字に戻せる
local auto = require("romakan.auto")
local install = require("romakan.install")
local server = require("romakan.server")

local M = {}

M.opts = {
  cc = "cc",
  model_url = "https://github.com/senntou/romakan.nvim/releases/download/v1/model.bin",
  -- 辞書で語の区切りと表記を縛る (csrc/romakan.c)。false なら使わず、各打鍵の 1 番を並べる
  dict_url = "https://github.com/senntou/romakan.nvim/releases/download/v1/dict.txt",
  startup_timeout = 60000, -- ms
  timeout = 5000, -- ms
  auto = {
    enabled = false, -- 起動したときから :RomakanAuto をオンにするか
    filetypes = nil, -- 自動変換するファイルタイプ。nil なら全部 (例: { "markdown", "text", "gitcommit" })
    delay = 300, -- ms。入力が止まってこれだけたったら変換する
    max_delay = 1500, -- ms。打ち続けていても、この間隔では変換する (nil で無効)
    raw_tail = 5, -- 打っているところの、カーソルの手前この字数はローマ字のまま見せる
    sentence_break = true, -- 前の行が . ! ? で終わっていたら、その行を文脈に入れない (context_lines が 0 のとき)
    -- 前のこの行数までは、日本語で書いてある行もローマ字に戻して文脈に入れる。0 なら入れない
    -- (未確定部分と、確定したときのローマ字を覚えている行は、行数によらず文脈に入れる)
    context_lines = 0,
    max_pending = 448, -- 未確定部分の合計がこれを超えたら、古い方から確定する
    commit_distance = 3, -- カーソルの行からこれより多く離れた行の未確定部分は確定する
    hl = "RomakanPending", -- 未確定部分の表示（既定は下線）
  },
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

--- 自動変換の未確定部分をすぐ確定する（insert モードのまま確定したいとき用）
function M.commit() auto.commit() end

function M.setup(opts)
  M.opts = vim.tbl_deep_extend("force", M.opts, opts or {})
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
  -- ! を付けると、同じモデル・辞書でもダウンロードし直す
  vim.api.nvim_create_user_command("RomakanInstall", function(a)
    local ok, err = install.build(M.opts)
    if not ok then return notify_err(err) end
    if not a.bang and install.downloaded(M.opts) then
      server.stop()
      return vim.notify("romakan: ビルドした。モデルと辞書は最新")
    end
    vim.notify("romakan: モデルと辞書をダウンロード中… (64MB + 9MB)")
    install.download(M.opts, a.bang, function(e)
      if e then return notify_err(e) end
      server.stop()
      vim.notify("romakan: インストール完了")
    end)
  end, { bang = true, desc = "romakan: ビルドとモデルのダウンロード" })
  -- 引数なしで切り替え。on / off も指定できる
  vim.api.nvim_create_user_command("RomakanAuto", function(a)
    local on = ({ on = true, off = false })[a.args]
    if on == nil then on = not auto.enabled end
    if on then auto.enable() else auto.disable() end
    vim.notify("romakan: 自動変換 " .. (on and "オン" or "オフ"))
  end, { nargs = "?", complete = function() return { "on", "off" } end, desc = "romakan: 自動変換のオンオフ" })
  auto.setup(M.opts)
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("romakan", { clear = true }),
    callback = server.stop,
  })
end

return M
