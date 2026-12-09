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
  cmd = { "RomakanInstall", "RomakanConvert", "RomakanRestart" },
  keys = {
    { "<C-k>", "<C-g>u<Cmd>lua require('romakan').convert_before_cursor()<CR>", mode = "i" },
  },
  opts = {},
}
```

`build` で C のサーバーをビルドし、モデル (64MB) を Releases から `build/` にダウンロードする。
モデルの URL が変わったときだけダウンロードし直す。

## 使い方

- insert モードの `<C-k>`: カーソル直前のローマ字を変換する。`u` で元に戻る
- `:RomakanConvert {ローマ字}`: 変換結果を表示する
- `:RomakanInstall[!]`: ビルドとモデルのダウンロード (`!` で同じモデルも落とし直す)
- `:RomakanRestart`: 変換サーバーを再起動する

## モデルの更新

学習済みの `model.pt` を変換して Releases に上げ、`lua/romakan/init.lua` の `model_url` を書き換える。

```sh
python tools/export.py model.pt build/model.bin   # torch が要るのはここだけ
```
