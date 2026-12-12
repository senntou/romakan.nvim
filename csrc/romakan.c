/* romakan の変換サーバー。文字単位 BERT の推論を C だけで行う。
 *
 *   ビルド: cc -O3 -march=native -ffast-math -o romakan romakan.c -lm
 *   起動:   romakan <model.bin> [<dict.txt>]
 *           (model.bin は tools/export.py、dict.txt は tools/export_dict.py で作る)
 *   起動完了: "ready\n"
 *   要求:     "<id>\t<text>\n"
 *   応答:     "<id>\t<変換結果>\n"
 *   <id> の後ろに印の文字を付けられる ("12pg\t<text>\n")。
 *     p  入力の 1 バイトごとに出力を返す。各バイトの出力の後ろに \x1f を付けてつなげる（空文字の出力もある）。
 *        nvim 側は前の行を文脈に含めて送り、入力の位置と出力の対応を取るのに使う
 *     g  (p と) 編集の単位 (かたまり) が始まるバイトの出力の前に \x1d を付ける。かたまりは
 *        かな1単位、漢字の連なりは読みを割り振った1字ずつ (漢字 kanji -> 漢 kan / 字 ji)、ほかは1打鍵
 *     c  ASCII 以外の部分をローマ字に戻して文脈としてつなげる (その部分の出力は入力のまま)。辞書が要る
 *     r  変換せず、ASCII 以外の部分をローマ字に戻した文字列を返す
 *
 * ASCII 以外の文字は (c でなければ) モデルに渡さずそのまま残す。長い ASCII 部分は文末で区切って変換する。
 * 辞書を渡すと、各打鍵の 1 番を並べる代わりに、辞書の語で区切った候補をモデルの確率で採点して
 * 一番よい道を選ぶ (nvimjap の scripts/decode.py と同じ)。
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

/* ASCII の s[0..L) を変換して、各位置の各文字の logit を logit[L][V] に入れる */
static void predict(const char *s, int L, float *logit) {
  size_t n = (size_t)L * D * sizeof(float);
  float *x = alloc(n), *h = alloc(n), *att = alloc(n), *big = alloc(4 * n);
  float *co = alloc(n), *si = alloc(n), *w = alloc(L * sizeof(float));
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
  free(x); free(h); free(att); free(big); free(co); free(si); free(w);
}

/* ---- 辞書で縛った変換 (nvimjap の scripts/decode.py と同じ) ----
 * 各位置から出る「辺」(終わりの位置と、その間の各打鍵に置く文字) を作り、
 * 辺の点数 = 各打鍵に置く文字の log 確率の和 - 罰則 で一番よい道を選ぶ。辺は:
 *   辞書の語     読みの前方一致で絞りながら、ローマ字をかな1単位ずつ読む。表記の置き方は学習時と同じ
 *   かな1単位    ひらがな / カタカナ
 *   1 打鍵       記号 (. -> 。 など)、英字はそのまま (罰則 0.5)、空白は消してもよい
 *   逃げ道       モデルの 1 番をそのまま (罰則 FALLBACK)
 */

#ifndef FALLBACK
#define FALLBACK 0.25 /* 逃げ道の罰則。0 なら辞書なしと同じ。大きいと誤字のある入力で字が抜けやすい */
#endif
#ifndef PRIOR
#define PRIOR 0.0 /* 辞書の語の回数 n に対する加点 PRIOR * log(n) */
#endif
#define MAXK (2 * MAXLEN) /* 読みの最大の字数 (1 打鍵でかな 2 字まで) */

typedef struct { char ro[5], kana[16]; int n, hira[4], kata[4]; } Unit; /* ローマ字 -> かな1単位 */
typedef struct { const char *s; int len, first, nw; } Reading;  /* 読みと、その語 words[first..first+nw) */
typedef struct { int count, off; } Word; /* pool[off..]: 断片の数, (漢字か, 読みの字数, 表記の字数, 表記の文字...)... */

static int has_dict;
static int *cp_ids, ncp; /* (コードポイント, 文字の番号) の組を並べたもの */
static Unit *units;
static int nunits, unit_n, unit_tu; /* unit_n: ん, unit_tu: っ */
static int sym[128];                /* 記号の全角の文字の番号 */
static Reading *readings;
static int nreadings;
static Word *words;
static int *pool;

/* UTF-8 を 1 字読んで、そのバイト数を返す */
static int utf8(const char *s, int *cp) {
  const unsigned char *u = (const unsigned char *)s;
  if (u[0] < 0x80) { *cp = u[0]; return 1; }
  if (u[0] < 0xe0) { *cp = (u[0] & 31) << 6 | (u[1] & 63); return 2; }
  if (u[0] < 0xf0) { *cp = (u[0] & 15) << 12 | (u[1] & 63) << 6 | (u[2] & 63); return 3; }
  *cp = (u[0] & 7) << 18 | (u[1] & 63) << 12 | (u[2] & 63) << 6 | (u[3] & 63);
  return 4;
}

static int cmp_int2(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

/* コードポイントの文字の番号。モデルが出せない字なら -1 */
static int char_id(int cp) {
  int key[2] = { cp, 0 };
  const int *r = bsearch(key, cp_ids, ncp, 2 * sizeof(int), cmp_int2);
  return r ? r[1] : -1;
}

static int add_unit(const char *ro, const char *kana) {
  Unit *u = units + nunits;
  if (strlen(ro) > 4 || strlen(kana) > 15) die("辞書の形式が違う");
  strcpy(u->ro, ro); strcpy(u->kana, kana);
  u->n = 0;
  for (const char *k = kana; *k;) {
    int cp;
    if (u->n == 4) die("辞書の形式が違う");
    k += utf8(k, &cp);
    u->hira[u->n] = char_id(cp);
    u->kata[u->n++] = char_id(cp >= 0x3041 && cp <= 0x3096 ? cp + 96 : cp); /* ぁ-ゖ -> ァ-ヶ */
  }
  return nunits++;
}

static void surf_add(const char *s, const char *reading, int count);

static void load_dict(const char *path) {
  FILE *f = fopen(path, "r");
  char *line = NULL;
  size_t cap = 0, npool = 0, cpool = 1 << 20;
  int nwords = 0, cwords = 1 << 16, cunits = 64, creadings = 1 << 16;
  ssize_t len;
  if (!f) die("辞書が開けない");
  if (getline(&line, &cap, f) <= 0 || strcmp(line, "RMD1\n")) die("辞書の形式が違う");
  cp_ids = alloc((size_t)V * 2 * sizeof(int));
  for (int i = 1; i < V; i++) { /* 1 字の文字だけ */
    int cp, n = utf8(chars[i], &cp);
    if (!chars[i][n]) { cp_ids[2 * ncp] = cp; cp_ids[2 * ncp++ + 1] = i; }
  }
  qsort(cp_ids, ncp, 2 * sizeof(int), cmp_int2);
  for (int i = 0; i < 128; i++) sym[i] = -1;
  units = malloc(cunits * sizeof(Unit));
  words = malloc(cwords * sizeof(Word));
  readings = malloc(creadings * sizeof(Reading));
  pool = malloc(cpool * sizeof(int));
  while ((len = getline(&line, &cap, f)) > 0) {
    char *fld[1024];
    int nf = 0;
    if (line[len - 1] == '\n') line[--len] = 0;
    if (line[0] == '#') continue; /* 出典などの注記 */
    for (char *p = line; nf < 1024;) {
      fld[nf++] = p;
      if (!(p = strchr(p, '\t'))) break;
      *p++ = 0;
    }
    if (!strcmp(fld[0], "U") && nf == 3) {
      if (nunits + 2 >= cunits) units = realloc(units, (cunits *= 2) * sizeof(Unit));
      add_unit(fld[1], fld[2]);
    } else if (!strcmp(fld[0], "S") && nf == 3) {
      int cp;
      utf8(fld[2], &cp);
      if (strlen(fld[1]) != 1 || fld[1][0] & 0x80) die("辞書の形式が違う");
      sym[(int)fld[1][0]] = char_id(cp);
    } else if (!strcmp(fld[0], "W") && nf >= 6 && (nf - 3) % 3 == 0) {
      if (nwords == cwords) words = realloc(words, (cwords *= 2) * sizeof(Word));
      if (npool + len + 4 > cpool) pool = realloc(pool, (cpool = 2 * (npool + len + 4)) * sizeof(int));
      if (!readings || !nreadings || strcmp(readings[nreadings - 1].s, fld[1])) {
        if (nreadings && strcmp(readings[nreadings - 1].s, fld[1]) > 0) die("辞書が読みの順に並んでいない");
        if (nreadings == creadings) readings = realloc(readings, (creadings *= 2) * sizeof(Reading));
        readings[nreadings++] = (Reading){ strdup(fld[1]), (int)strlen(fld[1]), nwords, 0 };
      }
      readings[nreadings - 1].nw++;
      words[nwords] = (Word){ atoi(fld[2]), (int)npool };
      pool[npool++] = (nf - 3) / 3;
      for (int i = 3; i < nf; i += 3) {
        size_t at = npool;
        pool[npool++] = atoi(fld[i + 2]); pool[npool++] = atoi(fld[i + 1]); pool[npool++] = 0;
        for (const char *p = fld[i]; *p; pool[at + 2]++) {
          int cp;
          p += utf8(p, &cp);
          pool[npool++] = char_id(cp);
        }
      }
      {
        char surf[4096];
        size_t sl = 0;
        for (int i = 3; i < nf; i += 3) {
          size_t l = strlen(fld[i]);
          if (sl + l >= sizeof surf) break;
          memcpy(surf + sl, fld[i], l); sl += l;
        }
        surf[sl] = 0;
        surf_add(surf, readings[nreadings - 1].s, words[nwords].count);
      }
      nwords++;
    } else die("辞書の形式が違う");
  }
  if (!units || !nreadings) die("辞書の形式が違う");
  unit_n = add_unit("", "ん");
  unit_tu = add_unit("", "っ");
  free(line);
  fclose(f);
  has_dict = 1;
}

/* 読みの並びで k[0..kl) 以上の最初のもの */
static int lower_bound(const char *k, int kl) {
  int lo = 0, hi = nreadings;
  while (lo < hi) {
    int mid = (lo + hi) / 2, c = strncmp(readings[mid].s, k, kl);
    if (c < 0 || (c == 0 && readings[mid].len < kl)) lo = mid + 1; else hi = mid;
  }
  return lo;
}

/* ---- 1 つの塊の変換 ---- */

typedef struct { int u, end; } Step; /* 位置からかな1単位 u を打つと end まで進む */
typedef struct { int u, a, b; } PathStep;

static const char *X; /* 変換する ASCII 文字列 */
static int N;
static const float *LP; /* log 確率 [N][V] */
static double best[MAXLEN + 1];
static int back[MAXLEN + 1], lab[MAXLEN + 1][MAXLEN]; /* lab[q][i]: q に入る最良の辺が位置 i に見せる文字 */
static unsigned char grp[MAXLEN + 1][MAXLEN]; /* grp[q][i]: 位置 i で編集の単位 (かたまり) が始まるか */
static Step steps[MAXLEN][32];
static int nsteps[MAXLEN];

/* 辺 p -> q。ids[0..q-p) は各打鍵に置く文字 (0 は何も出さない、-1 は出せない字) で、点数はこれで付ける。
 * 見せるときは disp に置き直し、st[i] が 1 の打鍵からかたまりを始める (NULL なら ids のまま、p だけで始める) */
static void relax_as(int p, int q, const int *ids, const int *disp, const unsigned char *st, double pen) {
  double sc = -pen;
  for (int i = p; i < q; i++) {
    if (ids[i - p] < 0) return;
    sc += LP[(size_t)i * V + ids[i - p]];
  }
  if (best[p] + sc > best[q]) {
    best[q] = best[p] + sc; back[q] = p;
    memcpy(lab[q] + p, disp ? disp : ids, (q - p) * sizeof(int));
    if (st) memcpy(grp[q] + p, st, q - p);
    else { memset(grp[q] + p, 0, q - p); grp[q][p] = 1; }
  }
}

static void relax(int p, int q, const int *ids, double pen) { relax_as(p, q, ids, NULL, NULL, pen); }

static void add_step(int p, int u, int end) {
  if (nsteps[p] < 32) steps[p][nsteps[p]++] = (Step){ u, end };
}

/* 位置 p から打てるかな1単位 (decode.py の units) */
static void find_steps(int p) {
  char y[5];
  nsteps[p] = 0;
  for (int L = 1; L <= 4 && p + L <= N; L++) {
    int alpha = 1;
    for (int j = 0; j < L; j++) {
      y[j] = X[p + j];
      if (!((y[j] | 32) >= 'a' && (y[j] | 32) <= 'z')) alpha = 0;
    }
    y[L] = 0;
    if (alpha) for (int j = 0; j < L; j++) y[j] |= 32;
    for (int u = 0; u < nunits; u++) if (units[u].ro[0] && !strcmp(units[u].ro, y)) add_step(p, u, p + L);
  }
  if (X[p] == 'n') {
    if (p + 1 < N && (X[p + 1] == 'n' || X[p + 1] == '\'')) add_step(p, unit_n, p + 2);
    if (p + 1 == N || !strchr("aiueoyn", X[p + 1])) add_step(p, unit_n, p + 1);
  }
  if (p + 1 < N && X[p] == X[p + 1] && ((X[p] | 32) >= 'a' && (X[p] | 32) <= 'z') && !strchr("aiueon", X[p]))
    add_step(p, unit_tu, p + 1);
}

/* 辞書の語 w を、読みを打った道 path に置く (decode.py の labels)。置けたら辺を足す。
 * 点数は学習時の置き方 (漢字の連なりは先頭の打鍵から 1 字ずつ) で付ける。見せるときは、漢字の連なりの
 * 読みのかな1単位を字数で割り振り、各字をその最初の打鍵に置いて、そこからかたまりを始める
 * (漢字 kanji なら 漢 = kan, 字 = ji。BS で 1 字消すと、その読みの分だけローマ字が消える) */
static void place(int p, int q, const PathStep *path, int depth, const Word *w) {
  static int sa[MAXK], sb[MAXK], head[MAXK], ids[MAXLEN], disp[MAXLEN], us[MAXK];
  static unsigned char st[MAXLEN];
  int K = 0, i = 0, u = 0;
  const int *x = pool + w->off;
  for (int d = 0; d < depth; d++)
    for (int j = 0; j < units[path[d].u].n; j++) { sa[K] = path[d].a; sb[K] = path[d].b; head[K++] = j == 0; }
  for (int j = p; j < q; j++) ids[j - p] = disp[j - p] = st[j - p] = 0;
  for (int np = *x++; np--;) {
    int run = x[0], pk = x[1], ns = x[2], e;
    const int *s = x + 3;
    x += 3 + ns;
    if (!pk || i >= K || !head[i]) return;
    e = i + pk;
    if (e > K || (e < K && !head[e])) return;
    if (run) {
      int k = 0, at = -1, ok = 1;
      if (ns > sb[e - 1] - sa[i]) return;
      for (int j = 0; j < ns; j++) ids[sa[i] + j - p] = s[j];
      for (int t = i; t < e; t++) if (head[t]) us[k++] = t;
      for (int j = 0; j < ns && ok; j++) { /* 字 j に読みの単位 [lo, hi) を割り振る */
        int lo = (j * k + ns - 1) / ns, hi = ((j + 1) * k + ns - 1) / ns, b = lo < hi ? sa[us[lo]] : -1;
        if (b > at) st[b - p] = 1; else b = at + 1; /* 割り振る単位がなければ前の字のかたまりに入れる */
        if (b >= sb[e - 1]) ok = 0; else disp[(at = b) - p] = s[j];
      }
      if (!ok) { /* 置けなければ学習時の置き方で、連なり全体を 1 つのかたまりにする */
        for (int t = sa[i]; t < sb[e - 1]; t++) disp[t - p] = st[t - p] = 0;
        for (int j = 0; j < ns; j++) disp[sa[i] + j - p] = s[j];
        st[sa[i] - p] = 1;
      }
    } else {
      if (ns != pk) return;
      for (int j = 0; j < ns; j++) {
        u = head[i + j] ? 0 : u + 1;
        if (sa[i + j] + u >= sb[i + j]) return;
        ids[sa[i + j] + u - p] = disp[sa[i + j] + u - p] = s[j];
        if (head[i + j]) st[sa[i + j] - p] = 1;
      }
    }
    i = e;
  }
  if (i != K) return;
  relax_as(p, q, ids, disp, st, -PRIOR * log(w->count));
}

/* 位置 p から辞書の読みをたどる。k[0..kl) はここまでの読み */
static void search(int p, int q, char *k, int kl, PathStep *path, int depth) {
  if (kl) {
    int r = lower_bound(k, kl);
    if (r < nreadings && readings[r].len == kl && !strncmp(readings[r].s, k, kl))
      for (int j = 0; j < readings[r].nw; j++) place(p, q, path, depth, words + readings[r].first + j);
  }
  if (q >= N || depth >= MAXK) return;
  for (int j = 0; j < nsteps[q]; j++) {
    const Unit *u = units + steps[q][j].u;
    int ul = (int)strlen(u->kana), r;
    if (kl + ul >= 4 * MAXK) continue;
    memcpy(k + kl, u->kana, ul);
    r = lower_bound(k, kl + ul);
    if (r < nreadings && !strncmp(readings[r].s, k, kl + ul)) {
      path[depth] = (PathStep){ steps[q][j].u, q, steps[q][j].end };
      search(p, steps[q][j].end, k, kl + ul, path, depth + 1);
    }
  }
}

/* s[0..n) を辞書で縛って変換し、各打鍵に置く文字を ids に、かたまりの始まりを st に入れる。
 * logit は log 確率に書き換える */
static void decode(const char *s, int n, float *logit, int *ids, unsigned char *st) {
  static char k[4 * MAXK];
  static PathStep path[MAXK];
  X = s; N = n; LP = logit;
  for (int i = 0; i < n; i++) { /* log_softmax */
    float *l = logit + (size_t)i * V, max = l[0];
    double sum = 0;
    for (int c = 1; c < V; c++) if (l[c] > max) max = l[c];
    for (int c = 0; c < V; c++) sum += exp(l[c] - max);
    float z = max + (float)log(sum);
    for (int c = 0; c < V; c++) l[c] -= z;
  }
  for (int p = 0; p < n; p++) find_steps(p);
  best[0] = 0;
  for (int q = 1; q <= n; q++) best[q] = -1e300;
  for (int p = 0; p < n; p++) {
    const float *l = logit + (size_t)p * V;
    int c = (unsigned char)s[p], one, a = 0;
    if (best[p] < -1e299) continue;
    search(p, p, k, 0, path, 0);
    for (int j = 0; j < nsteps[p]; j++) { /* かな1単位 */
      const Unit *u = units + steps[p][j].u;
      int ids[MAXLEN] = { 0 }, r = steps[p][j].end;
      if (u->n > r - p) continue;
      memcpy(ids, u->hira, u->n * sizeof(int)); relax(p, r, ids, 0);
      memcpy(ids, u->kata, u->n * sizeof(int)); relax(p, r, ids, 0);
    }
    if (c == ' ') relax(p, p + 1, (int[]){ 0 }, 0);
    one = char_id(c);
    if ((c | 32) >= 'a' && (c | 32) <= 'z') relax(p, p + 1, &one, 0.5);
    else {
      relax(p, p + 1, &one, 0);
      if (sym[c] >= 0) relax(p, p + 1, &sym[c], 0);
    }
    for (int v = 1; v < V; v++) if (l[v] > l[a]) a = v; /* 逃げ道 */
    relax(p, p + 1, &a, FALLBACK);
  }
  for (int q = n; q > 0; q = back[q])
    for (int i = back[q]; i < q; i++) { ids[i] = lab[q][i]; st[i] = grp[q][i]; }
}

/* ---- 逆変換 (日本語 -> ローマ字) ----
 * 手前の日本語を文脈としてモデルに渡すため。辞書の語の表記で区切り (回数の多い語の並びほどよい)、
 * 読みを学習時の素直な打ち方 (nvimjap の align.PLAIN) でローマ字にする。読めない字は落とす
 */

/* かな -> ローマ字 (nvimjap の make_pairs.BASE) */
static const char *KANA_ROMA =
  "あ a い i う u え e お o か ka き ki く ku け ke こ ko さ sa し si す su せ se そ so た ta ち ti つ tu て te と to "
  "な na に ni ぬ nu ね ne の no は ha ひ hi ふ hu へ he ほ ho ま ma み mi む mu め me も mo ら ra り ri る ru れ re ろ ro "
  "が ga ぎ gi ぐ gu げ ge ご go ざ za じ zi ず zu ぜ ze ぞ zo だ da ぢ di づ du で de ど do ば ba び bi ぶ bu べ be ぼ bo "
  "ぱ pa ぴ pi ぷ pu ぺ pe ぽ po や ya ゆ yu よ yo わ wa を wo ゐ wyi ゑ wye ゔ vu ぁ xa ぃ xi ぅ xu ぇ xe ぉ xo "
  "ゃ xya ゅ xyu ょ xyo ゎ xwa ゕ xka ゖ xke "
  "きゃ kya きゅ kyu きょ kyo きぇ kye しゃ sya しゅ syu しょ syo しぇ sye ちゃ tya ちゅ tyu ちょ tyo ちぇ tye "
  "にゃ nya にゅ nyu にょ nyo にぇ nye ひゃ hya ひゅ hyu ひょ hyo ひぇ hye みゃ mya みゅ myu みょ myo みぇ mye "
  "りゃ rya りゅ ryu りょ ryo りぇ rye ぎゃ gya ぎゅ gyu ぎょ gyo ぎぇ gye じゃ zya じゅ zyu じょ zyo じぇ zye "
  "ぢゃ dya ぢゅ dyu ぢょ dyo ぢぇ dye びゃ bya びゅ byu びょ byo びぇ bye ぴゃ pya ぴゅ pyu ぴょ pyo ぴぇ pye "
  "ふぁ fa ふぃ fi ふぇ fe ふぉ fo てぃ thi でぃ dhi でゅ dhu とぅ twu どぅ dwu うぃ wi うぇ we うぉ uxo "
  "ゔぁ va ゔぃ vi ゔぇ ve ゔぉ vo つぁ tsa つぇ tse つぉ tso くぉ qo";
static const char *PUNCT_ROMA = "、 , 。 . 「 [ 」 ] ・ / ー - 〜 ~";

typedef struct { int a, b; char ro[5]; } Kana; /* かな 1 字か 2 字 (b) -> ローマ字 */
static Kana kanas[256];
static int nkanas;

typedef struct { const char *s, *reading; int len, count; } Surf; /* 表記 -> 一番多い読み */
static Surf *surfs;
static size_t surf_cap = 1 << 19;
static int surf_maxw = 1;
static double surf_total = 1;

static int hira(int cp) { return cp >= 0x30a1 && cp <= 0x30f6 ? cp - 0x60 : cp; }

static void load_kana(void) {
  char buf[4096], *tok, *save;
  for (int t = 0; t < 2; t++) {
    snprintf(buf, sizeof buf, "%s", t ? PUNCT_ROMA : KANA_ROMA);
    for (tok = strtok_r(buf, " ", &save); tok; tok = strtok_r(NULL, " ", &save)) {
      Kana *k = kanas + nkanas++;
      int n = utf8(tok, &k->a);
      k->b = 0;
      if (tok[n]) utf8(tok + n, &k->b);
      snprintf(k->ro, sizeof k->ro, "%s", strtok_r(NULL, " ", &save));
    }
  }
}

static const char *kana_ro(int a, int b) {
  for (int i = 0; i < nkanas; i++)
    if (kanas[i].a == a && kanas[i].b == b) return kanas[i].ro;
  return NULL;
}

static uint32_t fnv(const char *s, int n) {
  uint32_t h = 2166136261u;
  for (int i = 0; i < n; i++) h = (h ^ (unsigned char)s[i]) * 16777619u;
  return h;
}

static Surf *surf_slot(const char *s, int n) {
  size_t i = fnv(s, n) & (surf_cap - 1);
  while (surfs[i].s && !(surfs[i].len == n && !memcmp(surfs[i].s, s, n))) i = (i + 1) & (surf_cap - 1);
  return surfs + i;
}

static size_t nsurf;
static void surf_add(const char *s, const char *reading, int count) {
  Surf *x;
  int n = (int)strlen(s), w = 0;
  if (!surfs) surfs = calloc(surf_cap, sizeof(Surf));
  if (2 * nsurf >= surf_cap) die("辞書の語が多すぎる");
  x = surf_slot(s, n);
  surf_total += count;
  if (!x->s) { x->s = strdup(s); x->len = n; nsurf++; }
  else if (x->count >= count) return;
  x->reading = reading; x->count = count;
  for (const char *p = s; *p; w++) { int cp; p += utf8(p, &cp); }
  if (w > surf_maxw) surf_maxw = w < 24 ? w : 24;
}

/* かな (カタカナ・ASCII・記号まじり) をローマ字にして out に足す。足したバイト数を返す */
static int romanize(const int *cp, int n, char *out) {
  int m = 0;
  for (int i = 0; i < n; i++) {
    int c = hira(cp[i]), d = i + 1 < n ? hira(cp[i + 1]) : 0;
    const char *r;
    if (c < 0x80) { out[m++] = (char)c; continue; }
    if (c >= 0xff01 && c <= 0xff5e) { out[m++] = (char)(c - 0xfee0); continue; } /* 全角英数 */
    if (c == 0x3000) { out[m++] = ' '; continue; }
    if (c == 0x3063) { /* っ: 次の子音を重ねる */
      const char *nx = i + 2 < n ? kana_ro(d, hira(cp[i + 2])) : NULL;
      if (!nx) nx = kana_ro(d, 0);
      if (nx && !strchr("aiueonx", nx[0])) out[m++] = nx[0];
      else { memcpy(out + m, "xtu", 3); m += 3; }
      continue;
    }
    if (c == 0x3093) { /* ん */
      const char *q = d >= 0x3041 && d <= 0x3096 ? kana_ro(d, 0) : NULL; /* 記号の前も nn */
      int nn = !q || strchr("aiueoy", q[0]) || (d >= 0x306a && d <= 0x306e); /* な行の前も nn */
      memcpy(out + m, "nn", 1 + nn); m += 1 + nn;
      continue;
    }
    if (d && (r = kana_ro(c, d))) i++;
    else if (!(r = kana_ro(c, 0))) continue;
    memcpy(out + m, r, strlen(r)); m += (int)strlen(r);
  }
  return m;
}

static int is_kana(int c) {
  c = hira(c);
  return (c >= 0x3041 && c <= 0x3096) || c == 0x30fc;
}

/* ASCII 以外の s[0..n) をローマ字にして out に入れる (out は 4n + 16 バイト)。バイト数を返す */
static int reverse(const char *s, int n, char *out) {
  int L = 0, m = 0, nk = 0, *off = alloc((n + 1) * sizeof(int)), *cps = alloc((n + 1) * sizeof(int));
  int *back_ = alloc((n + 1) * sizeof(int)), *kind = alloc((n + 1) * sizeof(int)), *kana = alloc((4 * n + 16) * sizeof(int));
  const char **rd = alloc((n + 1) * sizeof(char *));
  double *bst = alloc((n + 1) * sizeof(double)), lt = log(surf_total);
  for (int i = 0; i < n; L++) { off[L] = i; i += utf8(s + i, &cps[L]); }
  off[L] = n;
  bst[0] = 0;
  for (int i = 1; i <= L; i++) bst[i] = 1e300;
  for (int i = 0; i < L; i++) {
    int c = hira(cps[i]);
    double one;
    if (bst[i] >= 1e300) continue;
    for (int w = 1; surfs && w <= surf_maxw && i + w <= L; w++) {
      Surf *x = surf_slot(s + off[i], off[i + w] - off[i]);
      if (x->s && bst[i] + lt - log(x->count) < bst[i + w]) {
        bst[i + w] = bst[i] + lt - log(x->count); back_[i + w] = i; kind[i + w] = 1; rd[i + w] = x->reading;
      }
    }
    /* 1 字: かなはそのまま、記号は 0、読めない字は落とす */
    if (is_kana(c)) one = lt + 3;
    else if (c < 0x80 || (c >= 0xff01 && c <= 0xff5e) || c == 0x3000 || kana_ro(c, 0)) one = 0;
    else one = lt + 10;
    if (bst[i] + one < bst[i + 1]) {
      bst[i + 1] = bst[i] + one; back_[i + 1] = i;
      kind[i + 1] = one == lt + 10 ? 0 : 2;
    }
  }
  /* 後ろからたどった語を前から並べ、読みのかなをつなげてローマ字にする */
  {
    int *path = alloc((L + 1) * sizeof(int)), np = 0;
    for (int q = L; q > 0; q = back_[q]) path[np++] = q;
    while (np--) {
      int q = path[np], p = back_[q];
      if (kind[q] == 1)
        for (const char *r = rd[q]; *r;) r += utf8(r, &kana[nk++]);
      else if (kind[q] == 2) kana[nk++] = cps[p];
    }
    free(path);
  }
  m = romanize(kana, nk, out);
  free(off); free(cps); free(back_); free(kind); free(kana); free(rd); free(bst);
  return m;
}

/* ---- 文字列の処理 ---- */

static int out_groups, use_ctx, out_rev; /* 要求の印 g, c, r */

/* ASCII だけの s[0..n) を変換して、各打鍵の文字を ids に、かたまりの始まりを st に入れる */
static void convert_chunk(const char *s, int n, int *ids, unsigned char *st) {
  float *logit;
  if (n <= 0) return;
  logit = alloc((size_t)n * V * sizeof(float));
  predict(s, n, logit);
  if (has_dict) decode(s, n, logit, ids, st);
  else
    for (int i = 0; i < n; i++) { /* 各打鍵の 1 番 */
      const float *l = logit + (size_t)i * V;
      ids[i] = 0; st[i] = 1;
      for (int c = 1; c < V; c++) if (l[c] > l[ids[i]]) ids[i] = c;
    }
  free(logit);
}

/* ASCII だけの s[0..n) を MAXLEN 以下に区切って変換する。なるべく . ! ? の後で切る */
static void convert_ascii(const char *s, int n, int *ids, unsigned char *st) {
  int cur = 0, i = 0; /* s[cur..i) がまだ変換していない部分 */
  while (i < n) {
    int e = i;
    while (e < n && !strchr(".!?", s[e])) e++;
    if (e < n) e++;
    if (e - i > MAXLEN) { /* 1文が長すぎる */
      convert_chunk(s + cur, i - cur, ids + cur, st + cur);
      convert_chunk(s + i, MAXLEN, ids + i, st + i);
      cur = i = i + MAXLEN;
      continue;
    }
    if (e - cur > MAXLEN) { convert_chunk(s + cur, i - cur, ids + cur, st + cur); cur = i; }
    i = e;
  }
  convert_chunk(s + cur, n - cur, ids + cur, st + cur);
}

/* s を変換して書き出す。ASCII 以外の字はモデルに渡さずそのまま残し、そこで文脈を切る。
 * c の要求では、ASCII 以外の字をローマ字に戻して文脈としてつなげる (その字の出力はその字のまま)。
 * r の要求では、ローマ字に戻した文字列を返す */
static void convert(const char *s) {
  int n = (int)strlen(s), m = 0, *pos = alloc((n + 1) * sizeof(int)), *ids;
  char *R = alloc(4 * (size_t)n + 16);
  unsigned char *st;
  for (int i = 0; i < n;) {
    int j = i;
    if (!(s[i] & 0x80)) { pos[i] = m; R[m++] = s[i++]; continue; }
    while (j < n && s[j] & 0x80) pos[j++] = -1;
    if (use_ctx && has_dict) m += reverse(s + i, j - i, R + m);
    else if (out_rev) m += reverse(s + i, j - i, R + m);
    else R[m++] = (char)0x80; /* 文脈を切る印 */
    i = j;
  }
  if (out_rev) {
    fwrite(R, 1, m, stdout);
    free(pos); free(R);
    return;
  }
  ids = alloc((m + 1) * sizeof(int));
  st = alloc(m + 1);
  for (int i = 0; i < m;) { /* 空白だけの部分と印は変換せずそのまま (ids = -1) */
    int j = i, blank = 1;
    for (; j < m && !(R[j] & 0x80); j++) if (!strchr(" \t\r\v\f", R[j])) blank = 0;
    if (j == i) j++;
    if (blank || R[i] & 0x80) for (int k = i; k < j; k++) { ids[k] = -1; st[k] = 1; }
    else convert_ascii(R + i, j - i, ids + i, st + i);
    i = j;
  }
  for (int i = 0; i < n; i++) {
    int k = pos[i];
    if (per_pos && out_groups && (k < 0 || st[k])) putchar(0x1d);
    if (k >= 0 && ids[k] >= 0) fputs(chars[ids[k]], stdout); else putchar(s[i]);
    if (per_pos) putchar(0x1f);
  }
  free(pos); free(R); free(ids); free(st);
}

int main(int argc, char **argv) {
  char *line = NULL;
  size_t cap = 0;
  ssize_t n;
  if (argc < 2 || argc > 3) die("使い方: romakan <model.bin> [<dict.txt>]");
  load(argv[1]);
  load_kana();
  if (argc == 3) load_dict(argv[2]);
  puts("ready"); fflush(stdout);
  while ((n = getline(&line, &cap, stdin)) > 0) { /* nvim が終了すると EOF になる */
    if (line[n - 1] == '\n') line[n - 1] = 0;
    char *text = strchr(line, '\t'), *f = line;
    if (!text) continue;
    while (f < text && *f >= '0' && *f <= '9') f++;
    *text = 0;
    per_pos = !!strchr(f, 'p'); out_groups = !!strchr(f, 'g'); use_ctx = !!strchr(f, 'c'); out_rev = !!strchr(f, 'r');
    *text = '\t';
    fwrite(line, 1, ++text - line, stdout);
    convert(text);
    putchar('\n'); fflush(stdout);
  }
  free(line);
  return 0;
}
