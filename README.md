# romakan.nvim

ローマ字を漢字かな交じり文に変換する Neovim プラグイン。

文字単位の小さな BERT (約3200万パラメータ) を C で書いた推論サーバーで CPU 実行する。
Python も GPU も要らない。英語はそのまま残るので `koregitdepushsiteoite.` → `これgitでpushしておいて。` のように混ぜて打てる。

## 必要なもの

- Neovim 0.10 以上
- C コンパイラ (`cc`) と `curl`
- Linux / macOS (WSL 含む)

## インストール (lazy.nvim)

```lua
{
  "senntou/romakan.nvim",
  build = ":RomakanInstall",
  cmd = { "RomakanInstall", "RomakanConvert", "RomakanRestart", "RomakanAuto" },
  keys = {
    { "<C-k>", "<C-g>u<Cmd>lua require('romakan').convert_before_cursor()<CR>", mode = "i" },
  },
  opts = {},
}
```

`build` で C のサーバーをビルドし、モデル (64MB) を Releases から `build/` にダウンロードする。
モデルの URL が変わったときだけダウンロードし直す。

## 使い方

- `require("romakan").convert_before_cursor()`: カーソル直前のローマ字を変換する。`u` で元に戻る。
  プラグインはキーを割り当てないので、上の例のように insert モードのキー (`<C-k>` など) に割り当てる
- `:RomakanAuto [on|off]`: 自動変換のオンオフ (引数なしで切り替え)
- `:RomakanConvert {ローマ字}`: 変換結果を表示する
- `:RomakanInstall[!]`: ビルドとモデルのダウンロード (`!` で同じモデルも落とし直す)
- `:RomakanRestart`: 変換サーバーを再起動する

## 自動変換 (`:RomakanAuto`)

insert モードで打つそばから変換する。

- 入力が止まって少したつと (既定 0.3 秒) 裏で変換し、打ったローマ字の上に変換結果を重ねて表示する。
  本文はローマ字のまま。カーソルの手前 5 字 (`raw_tail`) はローマ字のまま見せる。
  未確定の部分には下線が付く (`RomakanPending` ハイライト)
- insert モードを抜けると本文を変換結果に置き換える (確定)。`u` でローマ字に戻る。
  insert モードのまま確定したいときは `require("romakan").commit()` を呼ぶ
- 前の行もスペースでつないで文脈にする (変換に送るのはカーソル行の末尾から前へ最大 224 字)。
  確定した行は元のローマ字を覚えていて、続きを次の行に打つときの文脈に使う。
  空行、`. ! ?` で終わる行 (`sentence_break`)、markdown のリスト・見出し・引用 (`- ` `1. ` `# ` `> `) で始まる行では文脈を切る
- 未確定部分が多すぎる (`max_pending` 字を超えた) ときは古い方から、
  カーソルから `commit_distance` 行より離れた行はその行を、insert モードのまま確定する

```lua
opts = {
  auto = {
    enabled = false,          -- 起動したときからオンにするか
    filetypes = nil,          -- 自動変換するファイルタイプ。nil なら全部 (例: { "markdown", "text", "gitcommit" })
    delay = 300,              -- ms。入力が止まってこれだけたったら変換する
    max_delay = 1500,         -- ms。打ち続けていても、この間隔では変換する (nil で無効)
    raw_tail = 5,             -- 打っているところの、カーソルの手前この字数はローマ字のまま見せる
    sentence_break = true,    -- 前の行が . ! ? で終わっていたら、その行を文脈に入れない
    max_pending = 448,        -- 未確定部分の合計がこれを超えたら、古い方から確定する
    commit_distance = 3,      -- カーソルの行からこれより多く離れた行の未確定部分は確定する
    hl = "RomakanPending",    -- 未確定部分のハイライト (既定は下線)
  },
},
```

`vim.b.romakan_auto = true / false` でバッファごとに強制的にオン・オフできる (`:RomakanAuto` がオンのとき)。
`enabled = true` にするなら、lazy.nvim では `cmd` で遅延読み込みせず `event = "InsertEnter"` などで読み込む。

## モデルの更新

学習済みの `model.pt` を変換して Releases に上げ、`lua/romakan/init.lua` の `model_url` を書き換える。

```sh
python tools/export.py model.pt build/model.bin   # torch が要るのはここだけ
```
