# モデルと辞書の元データ

Releases で配っている `model.bin` (モデル) と `dict.txt` (辞書) は、次のデータから作っている。
どちらも、元データそれぞれのライセンスの条件に従って配る。

| データ | 使い方 | ライセンス |
|---|---|---|
| [FineWeb2](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2) (日本語部分) | 学習文。辞書の語 (表記) とその出現回数 | [ODC-By 1.0](https://opendatacommons.org/licenses/by/1-0/)。[Common Crawl の利用規約](https://commoncrawl.org/terms-of-use) にも従う |
| [Sudachi 辞書 (SudachiDict-core)](https://github.com/WorksApplications/SudachiDict) を使った [SudachiPy](https://github.com/WorksApplications/SudachiPy) の解析結果 | 学習文の語の区切りと読み。辞書の語の読み | [Apache License 2.0](licenses/Apache-2.0.txt) |

辞書の語のうち数の読み (「三年」→「さんねん」など) やローマ字の打ち方の表、Sudachi の読みの修正は、自分で作ったもの。

## 出典の表示

- **FineWeb2**: Guilherme Penedo ほか, "FineWeb2: One Pipeline to Scale Them All -- Adapting Pre-Training Data Processing to Every Language", arXiv:2506.20920, 2025.
  Hugging Face の HuggingFaceFW/fineweb-2 として ODC-By 1.0 で公開されている。
- **SudachiDict**: Copyright (c) 2017-2023 Works Applications Co., Ltd. Apache License 2.0。
  SudachiDict は UniDic の一部 (Copyright (c) 2011-2013, The UniDic Consortium。[BSD 3 条項ライセンス](licenses/UniDic-BSD.txt)) と、
  NEologd の一部 (Copyright (C) 2015-2019 Toshinori Sato (@overlast)) を含む。
  詳しくは SudachiDict の [LEGAL](https://github.com/WorksApplications/SudachiDict/blob/develop/LEGAL) を参照。

`model.bin` と `dict.txt` は、これらの著作権者・提供者が推奨や保証をするものではない。
