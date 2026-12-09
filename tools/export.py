"""model.pt を C 版 (csrc/romakan.c) 用のファイルに変換する。torch が要るのはここだけ。

  python tools/export.py <model.pt> build/model.bin
"""
import struct, sys
import torch

s = torch.load(sys.argv[1], map_location='cpu')
c, m, chars = s['cfg'], s['model'], s['chars']
names = ['emb.weight']
for i in range(c['layers']):
    names += [f'blocks.{i}.{n}.{p}' for n in ('n1', 'n2', 'qkv', 'o', 'ff.0', 'ff.2') for p in ('weight', 'bias')]
names += ['norm.weight', 'norm.bias', 'out.weight', 'out.bias']
assert sorted(names) == sorted(m), set(names) ^ set(m)
assert len(chars) == c['vocab']
with open(sys.argv[2], 'wb') as f:
    f.write(b'RMK1' + struct.pack('<4i', c['vocab'], c['d'], c['layers'], c['heads']))
    for ch in chars:
        b = ch.encode()
        f.write(bytes([len(b)]) + b)
    for n in names: f.write(m[n].half().contiguous().numpy().astype('<f2').tobytes())
