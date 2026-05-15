#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdint.h>
#include "tokenizer.h"

#define MAX_TOKENS       (1024 * 1024)
#define BENCH_DURATION_S 2.0

static tok_token_t *tokens;

static uint8_t *load_file(const char *path, size_t *out_len)
{
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    if (sz <= 0) { fclose(f); return NULL; }
    rewind(f);
    uint8_t *buf = malloc((size_t)sz);
    if (!buf) { fclose(f); return NULL; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static double time_now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void bench(const char *label, const uint8_t *input, size_t len)
{
    /* warm up — 3 iterations before measurement */
    for (int i = 0; i < 3; i++)
        tok_html_tokenize(input, len, tokens, MAX_TOKENS);

    uint64_t iterations = 0;
    double start    = time_now();
    double deadline = start + BENCH_DURATION_S;

    while (time_now() < deadline) {
        tok_html_tokenize(input, len, tokens, MAX_TOKENS);
        iterations++;
    }

    double elapsed    = time_now() - start;
    double total_mb   = ((double)len * (double)iterations) / (1024.0 * 1024.0);
    double mb_per_sec = total_mb / elapsed;

    printf("  %-38s  %7.1f MB/s  (%zu KB, %llu iters)\n",
           label, mb_per_sec,
           len / 1024,
           (unsigned long long)iterations);
}

int main(void)
{
    tok_html_init();

    tokens = malloc((size_t)MAX_TOKENS * sizeof(tok_token_t));
    if (!tokens) { fprintf(stderr, "malloc failed\n"); return 1; }

    printf("asm-tokenizer benchmark  (%.0fs per input)\n\n", BENCH_DURATION_S);

    /* corpus files (downloaded with: make corpus) */
    static const char *corpus[] = {
        "tests/corpus/wikipedia.html",
        "tests/corpus/mdn.html",
        "tests/corpus/whatwg.html",
        NULL,
    };

    int ran_corpus = 0;
    for (int i = 0; corpus[i]; i++) {
        size_t len = 0;
        uint8_t *buf = load_file(corpus[i], &len);
        if (!buf) continue;
        bench(corpus[i], buf, len);
        free(buf);
        ran_corpus = 1;
    }

    if (!ran_corpus)
        printf("  (no corpus files — run 'make corpus' for real-page benchmarks)\n\n");

    /* synthetic 100 KB workload — mix of tags, text, comments */
    static const char FRAG[] =
        "<div class=\"container\" id=\"main\">"
        "<h1>Title</h1>"
        "<p>Some paragraph text with <strong>bold</strong> and <em>italic</em>.</p>"
        "<!-- navigation -->"
        "<ul><li><a href=\"/one\">One</a></li><li><a href=\"/two\">Two</a></li></ul>"
        "<img src=\"photo.jpg\" alt=\"photo\" width=\"800\" height=\"600\" />"
        "<style>body { margin: 0; padding: 0; }</style>"
        "<script>var x = 1; console.log(x);</script>"
        "</div>\n";

    size_t frag_len = strlen(FRAG);
    size_t reps     = (100 * 1024 + frag_len - 1) / frag_len;
    size_t syn_len  = reps * frag_len;
    uint8_t *syn    = malloc(syn_len + 1);
    if (syn) {
        for (size_t r = 0; r < reps; r++)
            memcpy(syn + r * frag_len, FRAG, frag_len);
        syn[syn_len] = '\0';
        bench("synthetic-100KB", syn, syn_len);
        free(syn);
    }

    free(tokens);
    return 0;
}
