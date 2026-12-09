"""辞書 (読み/表記/回数) を C 版 (csrc/romakan.c) 用のファイルに変換する。学習側 (nvimjap) の scripts が要る。

  python tools/export_dict.py <nvimjap/scripts> <corpus.tsv> build/dict.txt

1行目は RMD1、続く # の行は出典 (DATA_LICENSE.md と同じ内容の要約)。その後は1行1項目、タブ区切り:
  U <ローマ字> <かな>                  ローマ字 -> かな1単位 (学習時の打ち方の表)
  S <記号> <全角>                      . -> 。 など
  W <読み> <回数> (<表記> <読みの字数> <漢字か>)...
                                       辞書の1語。表記を、読みと対応する断片 (漢字の連なり / 送り仮名) に分けてある
"""
import collections, os, sys

sys.path.insert(0, os.path.abspath(sys.argv[1]))
import align
from align import split

R = collections.defaultdict(set)  # scripts/decode.py と同じ表
for tb in [align.BASE, align.HEP] + list(align.VARIANTS.values()):
    for k, v in tb.items():
        R[v].add(k)
        if v[0] == 'x': R['l' + v[1:]].add(k)
for k, (vs, _) in align.ROMA.items():
    for v in vs: R[v].add(k)
for v in ('xtu', 'ltu', 'xtsu', 'ltsu'): R[v].add('っ')
R['-'].add('ー')
SYM = {v: k for k, v in align.PUNCT.items()}
HEADER = '''\
# romakan.nvim の辞書 (https://github.com/senntou/romakan.nvim)。元データと出典は DATA_LICENSE.md を参照
# - 語と回数: FineWeb2 (https://huggingface.co/datasets/HuggingFaceFW/fineweb-2) から作った。
#   ODC-By 1.0 (https://opendatacommons.org/licenses/by/1-0/)。Common Crawl の利用規約にも従う
# - 読み: SudachiPy と SudachiDict-core (https://github.com/WorksApplications/SudachiDict) の解析結果。
#   SudachiDict: Copyright (c) 2017-2023 Works Applications Co., Ltd. Apache License 2.0
#   (https://www.apache.org/licenses/LICENSE-2.0)。SudachiDict は UniDic の一部
#   (Copyright (c) 2011-2013, The UniDic Consortium。BSD 3 条項ライセンス) と
#   NEologd の一部 (Copyright (C) 2015-2019 Toshinori Sato (@overlast)) を含む
'''

out, n, skip = [], 0, 0
for r in sorted(R):
    if len(r) > 4: continue  # decode.py の units() は 4 字までしか見ない (sixya など)
    assert r and r.isascii() and '\t' not in r, r
    out += [f'U\t{r}\t{k}\n' for k in sorted(R[r])]
out += [f'S\t{a}\t{b}\n' for a, b in sorted(SYM.items())]
D = collections.defaultdict(list)
for l in open(sys.argv[2]):
    k, w, c = l.rstrip('\n').split('\t')
    D[k].append((w, int(c)))
for k in sorted(D):
    for w, c in D[k]:
        ps = split(w, k)
        assert ''.join(p[1] for p in ps) == k and ''.join(p[0] for p in ps) == w, (w, k)
        if any(not pk or (not run and len(s) != len(pk)) for s, pk, run in ps):
            skip += 1; continue  # decode.py の labels() が必ず None にする語
        out.append(f'W\t{k}\t{c}' + ''.join(f'\t{s}\t{len(pk)}\t{int(run)}' for s, pk, run in ps) + '\n')
        n += 1
with open(sys.argv[3], 'w') as f:
    f.write('RMD1\n' + HEADER)
    f.writelines(out)
print(f'単位 {sum(map(len, R.values()))}  記号 {len(SYM)}  語 {n} (使えない語 {skip})', file=sys.stderr)
