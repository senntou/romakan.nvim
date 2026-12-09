/* romakan の変換サーバー。文字単位 BERT の推論を C だけで行う。
 *
 *   ビルド: cc -O3 -march=native -ffast-math -o romakan romakan.c -lm
 *   起動:   romakan <model.bin>     (model.bin は tools/export.py で作る)
 *   起動完了: "ready\n"
 *   要求:     "<id>\t<text>\n"
 *   応答:     "<id>\t<変換結果>\n"
 *   <id> の末尾に p を付けると ("12p\t<text>\n")、入力の 1 バイトごとに出力を返す。
 *   各バイトの出力の後ろに \x1f を付けてつなげる（空文字の出力もある）。
 *   nvim 側は前の行を文脈に含めて送り、入力の位置と出力の対応を取るのに使う。
 *
 * ASCII 以外の文字はモデルに渡さずそのまま残す。長い ASCII 部分は文末で区切って変換する。
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAXLEN 224 /* 学習時の最大長 */
#define NR 16      /* 行列積: 出力を NR 列ずつ、MR 行ずつ計算する */
#define MR 6

/* CPU のレジスタ幅に合わせる。合わないと極端に遅くなる */
#ifdef __AVX__
#define VL 8
#else
#define VL 4 /* NEON, SSE */
#endif
#define NV (NR / VL)
typedef float vec __attribute__((vector_size(VL * 4), aligned(4), may_alias));

typedef struct { int in, out; float *w, *b; } Linear; /* w は NR 列ごとに詰め直した重み */
typedef struct { float *w, *b; } Norm;
typedef struct { Norm n1, n2; Linear qkv, o, ff0, ff2; } Block;

static int V, D, LAYERS, H, HD;
static char (*chars)[256];
static float *emb;
static Block *blocks;
static Norm norm;
static Linear out;
static int per_pos; /* 1 バイトごとに出力を区切る */

static void die(const char *msg) { fprintf(stderr, "romakan: %s\n", msg); exit(1); }

static void *alloc(size_t n) {
  void *p = NULL;
  if (posix_memalign(&p, 64, n ? n : 64)) die("メモリが足りない");
  return p;
}

/* ---- モデルの読み込み ---- */

static void rd(FILE *f, void *p, size_t n) { if (fread(p, 1, n, f) != n) die("モデルファイルが壊れている"); }

static float half(uint16_t h) {
  int e = h >> 10 & 31, m = h & 1023;
  float v = e ? ldexpf((float)(m + 1024), e - 25) : ldexpf((float)m, -24);
  return h >> 15 ? -v : v;
}

static float *tensor(FILE *f, size_t n) {
  static float table[65536];
  static int init;
  if (!init) { for (int i = 0; i < 65536; i++) table[i] = half((uint16_t)i); init = 1; }
  uint16_t *h = alloc(n * 2);
  float *x = alloc(n * 4);
  rd(f, h, n * 2);
  for (size_t i = 0; i < n; i++) x[i] = table[h[i]];
  free(h);
  return x;
}

static Norm load_norm(FILE *f) {
  Norm n;
  n.w = tensor(f, D); n.b = tensor(f, D);
  return n;
}

static Linear load_linear(FILE *f, int in, int o) {
  Linear l = { in, o, NULL, NULL };
  int panels = (o + NR - 1) / NR;
  size_t size = (size_t)panels * NR * in * sizeof(float);
  float *w = tensor(f, (size_t)in * o);
  l.w = alloc(size);
  memset(l.w, 0, size);
  for (int j = 0; j < o; j++)
    for (int k = 0; k < in; k++) l.w[(size_t)(j / NR) * NR * in + k * NR + j % NR] = w[(size_t)j * in + k];
  free(w);
  l.b = tensor(f, o);
  return l;
}

static void load(const char *path) {
  FILE *f = fopen(path, "rb");
  char magic[4];
  int32_t c[4];
  if (!f) die("モデルファイルが開けない");
  rd(f, magic, 4);
  if (memcmp(magic, "RMK1", 4)) die("モデルファイルの形式が違う");
  rd(f, c, sizeof c);
  V = c[0]; D = c[1]; LAYERS = c[2]; H = c[3];
  if (V < 1 || V > 1000000 || D < 1 || D > 8192 || LAYERS < 1 || LAYERS > 256 || H < 1 || D % H || D / H % 2)
    die("モデルファイルの形式が違う");
  HD = D / H;
  chars = alloc((size_t)V * 256);
  for (int i = 0; i < V; i++) {
    unsigned char n;
    rd(f, &n, 1); rd(f, chars[i], n);
    chars[i][n] = 0;
  }
  emb = tensor(f, (size_t)128 * D);
  blocks = alloc(sizeof(Block) * LAYERS);
  for (int i = 0; i < LAYERS; i++) {
    Block *b = blocks + i;
    b->n1 = load_norm(f); b->n2 = load_norm(f);
    b->qkv = load_linear(f, D, 3 * D); b->o = load_linear(f, D, D);
    b->ff0 = load_linear(f, D, 4 * D); b->ff2 = load_linear(f, 4 * D, D);
  }
  norm = load_norm(f);
  out = load_linear(f, D, V);
  fclose(f);
}

/* ---- 推論 ---- */

/* y[mr][NR] = x[mr][n] * p[n][NR] */
static inline __attribute__((always_inline)) void kernel(int mr, int n, const float *x, const float *p, float *y) {
  vec a[MR][NV];
  for (int r = 0; r < mr; r++)
    for (int v = 0; v < NV; v++) a[r][v] = (vec){ 0 };
  for (int k = 0; k < n; k++, p += NR)
    for (int r = 0; r < mr; r++) {
      float s = x[r * n + k];
      for (int v = 0; v < NV; v++) a[r][v] += *(const vec *)(p + v * VL) * s;
    }
  for (int r = 0; r < mr; r++)
    for (int v = 0; v < NV; v++) *(vec *)(y + r * NR + v * VL) = a[r][v];
}

/* y[L][out] = x[L][in] * w + b */
static void linear(const Linear *l, int L, const float *x, float *y) {
  float t[MR * NR];
  for (int j = 0; j < l->out; j += NR) {
    const float *p = l->w + (size_t)j * l->in;
    int nc = l->out - j < NR ? l->out - j : NR;
    for (int i = 0; i < L; i += MR) {
      const float *xi = x + (size_t)i * l->in;
      int mr = L - i < MR ? L - i : MR;
      switch (mr) {
        case 6: kernel(6, l->in, xi, p, t); break;
        case 5: kernel(5, l->in, xi, p, t); break;
        case 4: kernel(4, l->in, xi, p, t); break;
        case 3: kernel(3, l->in, xi, p, t); break;
        case 2: kernel(2, l->in, xi, p, t); break;
        default: kernel(1, l->in, xi, p, t);
      }
      for (int r = 0; r < mr; r++)
        for (int c = 0; c < nc; c++) y[(size_t)(i + r) * l->out + j + c] = t[r * NR + c] + l->b[j + c];
    }
  }
}

static void layernorm(const Norm *n, int L, const float *x, float *y) {
  for (int i = 0; i < L; i++, x += D, y += D) {
    float mean = 0, var = 0;
    for (int k = 0; k < D; k++) mean += x[k];
    mean /= D;
    for (int k = 0; k < D; k++) var += (x[k] - mean) * (x[k] - mean);
    float s = 1 / sqrtf(var / D + 1e-5f);
    for (int k = 0; k < D; k++) y[k] = (x[k] - mean) * s * n->w[k] + n->b[k];
  }
}

static void rope(float *q, const float *co, const float *si) {
  for (int k = 0; k < HD / 2; k++) {
    float a = q[2 * k], b = q[2 * k + 1];
    q[2 * k] = a * co[k] - b * si[k];
    q[2 * k + 1] = a * si[k] + b * co[k];
  }
}

/* ASCII の s[0..L) を変換して、文字の番号を ids に入れる */
static void predict(const char *s, int L, int *ids) {
  size_t n = (size_t)L * D * sizeof(float);
  float *x = alloc(n), *h = alloc(n), *att = alloc(n), *big = alloc(4 * n);
  float *co = alloc(n), *si = alloc(n), *w = alloc(L * sizeof(float));
  float *logit = alloc((size_t)L * V * sizeof(float));
  for (int i = 0; i < L; i++) {
    memcpy(x + (size_t)i * D, emb + (size_t)(s[i] & 127) * D, D * sizeof(float));
    for (int k = 0; k < HD / 2; k++) {
      float t = i * powf(10000, -2.0f * k / HD);
      co[i * (HD / 2) + k] = cosf(t);
      si[i * (HD / 2) + k] = sinf(t);
    }
  }
  for (int b = 0; b < LAYERS; b++) {
    const Block *B = blocks + b;
    layernorm(&B->n1, L, x, h);
    linear(&B->qkv, L, h, big);
    for (int i = 0; i < L; i++)
      for (int k = 0; k < 2 * H; k++) /* q と k */
        rope(big + (size_t)i * 3 * D + k * HD, co + i * (HD / 2), si + i * (HD / 2));
    memset(att, 0, n);
    for (int e = 0; e < H; e++)
      for (int i = 0; i < L; i++) {
        const float *q = big + (size_t)i * 3 * D + e * HD;
        float *o = att + (size_t)i * D + e * HD, max = -1e30f, sum = 0, scale = 1 / sqrtf((float)HD);
        for (int j = 0; j < L; j++) {
          const float *k = big + (size_t)j * 3 * D + D + e * HD;
          float dot = 0;
          for (int c = 0; c < HD; c++) dot += q[c] * k[c];
          w[j] = dot * scale;
          if (w[j] > max) max = w[j];
        }
        for (int j = 0; j < L; j++) { w[j] = expf(w[j] - max); sum += w[j]; }
        for (int j = 0; j < L; j++) {
          const float *v = big + (size_t)j * 3 * D + 2 * D + e * HD;
          float a = w[j] / sum;
          for (int c = 0; c < HD; c++) o[c] += a * v[c];
        }
      }
    linear(&B->o, L, att, h);
    for (size_t i = 0; i < (size_t)L * D; i++) x[i] += h[i];
    layernorm(&B->n2, L, x, h);
    linear(&B->ff0, L, h, big);
    for (size_t i = 0; i < (size_t)L * 4 * D; i++) big[i] *= 0.5f * (1 + erff(big[i] * 0.70710678f)); /* GELU */
    linear(&B->ff2, L, big, h);
    for (size_t i = 0; i < (size_t)L * D; i++) x[i] += h[i];
  }
  layernorm(&norm, L, x, h);
  linear(&out, L, h, logit);
  for (int i = 0; i < L; i++) {
    const float *l = logit + (size_t)i * V;
    ids[i] = 0;
    for (int c = 1; c < V; c++) if (l[c] > l[ids[i]]) ids[i] = c;
  }
  free(x); free(h); free(att); free(big); free(co); free(si); free(w); free(logit);
}

/* ---- 文字列の処理 ---- */

static void convert_chunk(const char *s, int n) {
  int ids[MAXLEN];
  if (n <= 0) return;
  predict(s, n, ids);
  for (int i = 0; i < n; i++) {
    fputs(chars[ids[i]], stdout);
    if (per_pos) putchar(0x1f);
  }
}

/* ASCII だけの s[0..n) を MAXLEN 以下に区切って変換する。なるべく . ! ? の後で切る */
static void convert_ascii(const char *s, int n) {
  int cur = 0, i = 0; /* s[cur..i) がまだ変換していない部分 */
  while (i < n) {
    int e = i;
    while (e < n && !strchr(".!?", s[e])) e++;
    if (e < n) e++;
    if (e - i > MAXLEN) { /* 1文が長すぎる */
      convert_chunk(s + cur, i - cur);
      convert_chunk(s + i, MAXLEN);
      cur = i = i + MAXLEN;
      continue;
    }
    if (e - cur > MAXLEN) { convert_chunk(s + cur, i - cur); cur = i; }
    i = e;
  }
  convert_chunk(s + cur, n - cur);
}

static void convert(const char *s) {
  while (*s) {
    int n = 0, ascii = !(*s & 0x80), blank = 1;
    for (; s[n] && (!(s[n] & 0x80)) == ascii; n++) if (!strchr(" \t\r\v\f", s[n])) blank = 0;
    if (ascii && !blank) convert_ascii(s, n);
    else if (!per_pos) fwrite(s, 1, n, stdout);
    else for (int i = 0; i < n; i++) { putchar(s[i]); putchar(0x1f); }
    s += n;
  }
}

int main(int argc, char **argv) {
  char *line = NULL;
  size_t cap = 0;
  ssize_t n;
  if (argc != 2) die("使い方: romakan <model.bin>");
  load(argv[1]);
  puts("ready"); fflush(stdout);
  while ((n = getline(&line, &cap, stdin)) > 0) { /* nvim が終了すると EOF になる */
    if (line[n - 1] == '\n') line[n - 1] = 0;
    char *text = strchr(line, '\t');
    if (!text) continue;
    per_pos = text > line && text[-1] == 'p';
    fwrite(line, 1, ++text - line, stdout);
    convert(text);
    putchar('\n'); fflush(stdout);
  }
  free(line);
  return 0;
}
