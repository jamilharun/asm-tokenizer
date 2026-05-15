# asm-tokenizer — Full Implementation Plan

## Project Goal

Standalone SIMD HTML + CSS tokenizer in pure x86-64 assembly. C-compatible interface. No heap allocation per token. Target: >500 MB/s throughput on real HTML.

**Done when:** passes Lexbor/Gumbo token stream diff on a real HTML corpus and hits >500 MB/s.

---

## Milestones

| # | Goal | Done When |
|---|------|-----------|
| **1.1** | Scalar HTML tokenizer — correct on real pages | Unit tests pass; token stream matches Lexbor on 3+ real HTML files |
| **1.2** | LLVM-MCA analysis — identify bottlenecks | MCA report on hot loops; bottlenecks documented in log |
| **1.3** | SIMD-accelerate hot paths | >500 MB/s on 100 KB HTML; scalar vs SIMD benchmark logged |
| **1.4** | CSS tokenizer | Passes CSS unit tests; throughput benchmarked vs libcss |
| **1.5** | Fuzz | Zero crashes on 24h AFL/libFuzzer run |
| **1.6** | Freeze C interface | `tokenizer.h` tagged v1.0; `libtok.a` linked from asm-dom |

---

## Project Structure

```
asm-tokenizer/
  asm-base/          ← symlink → ../asm-base (build system + macro library)
  include/
    tokenizer.h      ← C-compatible types and function declarations
  src/
    html_tok.asm     ← HTML tokenizer state machine
  tests/
    test_main.c      ← correctness tests
    bench.c          ← throughput benchmark
    corpus/          ← real HTML files (make corpus)
  doc/
    plan.md          ← this file
    session-2026-05-14.md  ← bugs found + architectural changes
  Makefile
  README.md
```

---

## C Interface (`include/tokenizer.h`)

```c
// 10 bytes per token, packed. Caller provides the array.
typedef struct __attribute__((packed)) {
    uint16_t type;    // tok_html_type_t
    uint32_t offset;  // byte offset from input start
    uint32_t length;  // byte length
} tok_token_t;

typedef enum {
    TOK_HTML_EOF       = 0,
    TOK_HTML_DOCTYPE   = 1,
    TOK_HTML_START_TAG = 2,  // spans full <tag attr="val">
    TOK_HTML_END_TAG   = 3,
    TOK_HTML_COMMENT   = 4,
    TOK_HTML_TEXT      = 5,
    TOK_HTML_CDATA     = 6,
    // TOK_HTML_ATTR_NAME  = 7  (reserved, Milestone 1.3+)
    // TOK_HTML_ATTR_VALUE = 8  (reserved, Milestone 1.3+)
} tok_html_type_t;

void    tok_html_init(void);
int64_t tok_html_tokenize(const uint8_t *input, uint64_t len,
                          tok_token_t   *tokens, uint64_t max_tokens);
```

`tok_html_init` wires the CPUID dispatch table (scalar only in 1.1). `tok_html_tokenize` returns token count or -1 on overflow.

---

## State Machine Design

### States (20 total — STATE_COMMENT_START removed)

```
STATE_DATA              0   text content, scanning for '<'
STATE_TAG_OPEN          1   after '<'
STATE_END_TAG_OPEN      2   after '</'
STATE_TAG_NAME          3   reading tag name character by character
STATE_BEFORE_ATTR       4   whitespace / attributes after tag name
STATE_ATTR_NAME         5   reading attribute name
STATE_AFTER_ATTR_NAME   6   after attr name, looking for '='
STATE_BEFORE_ATTR_VAL   7   after '='
STATE_ATTR_VAL_DOUBLE   8   inside "..." value
STATE_ATTR_VAL_SINGLE   9   inside '...' value
STATE_ATTR_VAL_UNQUOTED 10  unquoted value until whitespace or '>'
STATE_SELF_CLOSE        11  after '/' in tag, expecting '>'
STATE_BOGUS_COMMENT     12  malformed '<!', scan to '>'
STATE_MARKUP_DECL       13  after '<!': routes to comment/doctype/bogus
STATE_COMMENT           14  inside comment body
STATE_COMMENT_END_DASH  15  after first '-' in comment
STATE_COMMENT_END       16  after '--', expecting '>'
STATE_DOCTYPE           17  inside <!DOCTYPE ...>, scan to '>'
STATE_RAWTEXT           18  inside <style>/<textarea>, scan for </tagname>
STATE_SCRIPT            19  inside <script>, same as RAWTEXT for 1.1
```

### Outer scan loop

```nasm
tok_scan:
    cmp   rbx, r12
    jae   tok_eof
    movzx eax, byte [rbx]      ; load byte into al
    inc   rbx                  ; advance (handlers see pre-advanced rbx)
    lea   rcx, [rel state_table]
    jmp   [rcx + r9*8]         ; dispatch to current state handler
```

Each state handler ends with `jmp tok_scan`. The `lea + jmp` pattern is required because `jmp [rel state_table + r9*8]` is not encodable — RIP-relative addressing cannot combine with a scaled index.

---

## Register Layout

| Register | Role | Scope |
|----------|------|-------|
| `rbp` | `base` — input base pointer | entire scan |
| `rbx` | `cur` — current scan position | entire scan |
| `r12` | `end` — input + len | entire scan |
| `r13` | `out` — token write pointer | entire scan |
| `r14` | `out_end` — capacity limit | entire scan |
| `r15` | `tstart` — pointer to first byte of current token | entire scan |
| `r10` | `nend` — exclusive end of tag name in input | TAG_NAME → BEFORE_ATTR |
| `r8`  | `etag` — 0=start tag, 1=end tag | TAG_OPEN → tag close |
| `r9`  | `state` — state table index | entire scan |
| `r11` | scratch — temp rbx save in `state_rawtext` | state_rawtext only |
| `al`  | current input byte (rbx already advanced past it) | per dispatch |

**r10 invariant:** set in STATE_TAG_NAME on whitespace/slash/close; read in STATE_BEFORE_ATTR on `>`. All states between (ATTR_NAME, AFTER_ATTR_NAME, BEFORE_ATTR_VAL, ATTR_VAL_*) must not modify r10.

**r11 contract:** truly volatile — no implicit contract. Used only in state_rawtext as a scratch register to avoid push/pop around EMIT_TOKEN.

---

## Stack Frame

```
; On function entry: rsp ≡ 8 (mod 16)   [call pushed return addr]
; After 6 pushes:    rsp ≡ 8 (mod 16)   [48 bytes ≡ 0 mod 16]
; After sub 24:      rsp ≡ 0 (mod 16) ✓

sub rsp, 24

[rsp +  0]  tok_count     qword   token counter, returned at EOF
[rsp +  8]  rawtext_name  16 B    lowercase end-tag match target
                                  (written on RAWTEXT/SCRIPT entry,
                                   read on every '<' in state_rawtext)
```

No `.bss` section. Zero global mutable state. Re-entrant.

---

## Key Macros

### EMIT_TOKEN type_imm

Writes a `tok_token_t` at `[r13]`, advances `r13` by 10, increments `[rsp]` (tok_count).

```
Token span: [r15 .. rbx)
  offset = r15 − rbp
  length = rbx  − r15
```

**Hard requirement:** `rsp` must not change between the prologue's `sub rsp, 24` and any `EMIT_TOKEN` invocation. No `push`/`pop` may wrap a call site. Use volatile registers (`rdx`, `r11`) as scratch saves instead.

### IS_WS dest_label

Inline whitespace test on `al`. Jumps to `dest_label` on space/tab/LF/FF/CR. Falls through otherwise. Does not clobber any register.

### MATCH_RAWTEXT nstart_reg, nlen_reg

Inline rawtext/script detection against "style", "script", "textarea". Returns `rax`: 0 = neither, 1 = rawtext, 2 = script.

Uses multi-byte loads + OR-with-0x20-mask + immediate compare. No function calls, no memory writes.

```
"script"   len 6: dword [ptr]   | 0x20202020 == 0x69726373 ("scri")
                  word  [ptr+4] | 0x2020     == 0x7470     ("pt")

"style"    len 5: dword [ptr]   | 0x20202020 == 0x6C797473 ("styl")
                  byte  [ptr+4] | 0x20       == 0x65       ('e')

"textarea" len 8: qword [ptr]   | 0x2020202020202020
                  mov rcx, 0x6165726174786574   ; register required —
                  cmp rax, rcx                   ; cmp rax,imm64 not encodable
```

Byte-order (little-endian load, low byte = first char):
- `"scri"` → s=73 c=63 r=72 i=69 → `0x69726373`
- `"styl"` → s=73 t=74 y=79 l=6C → `0x6C797473`
- `"pt"`   → p=70 t=74           → `0x7470`
- `"textarea"` → 74 65 78 74 61 72 65 61 → `0x6165726174786574`

### COPY_RAWTEXT_NAME src_reg, end_reg

Copies `[src..end)` lowercased into `[rsp+8]`, null-terminated. Run once on RAWTEXT/SCRIPT entry.

---

## Architectural Decisions

### Why no .bss

The first draft wrote every tag name character into a `cur_tagname` buffer in `.bss`. That's:
- One extra store per character in STATE_TAG_NAME
- Global mutable state — not re-entrant
- Fragile: required `r11` to hold the write pointer across loop iterations

The fix: the tag name is already in the input buffer at `[r15+1 .. nend)`. MATCH_RAWTEXT reads it directly there. Nothing is written to a side buffer during scanning.

### Why r10 = nend

When a tag has attributes (`<style type="text/css">`), STATE_TAG_NAME transitions to STATE_BEFORE_ATTR on whitespace — before we know the tag will close. By saving the name-end pointer in `r10` at that transition, STATE_BEFORE_ATTR can still run the rawtext check when `>` arrives, regardless of how many attributes were parsed in between.

### Why tok_count on stack instead of div

`div` is a slow multi-cycle instruction. Token count is just an increment per emit — `inc qword [rsp]` is one cycle. At EOF, `mov rax, [rsp]` returns it directly.

The tradeoff: `[rsp]` must not shift while the scan runs. This rules out `push`/`pop` inside or around state handlers. Uses `rdx` (in state_data) and `r11` (in state_rawtext) as scratch saves instead.

### Why STATE_COMMENT_START was removed

STATE_COMMENT_START existed only to decrement `rbx` and jump to STATE_COMMENT — two full tok_scan iterations wasted per comment. STATE_MARKUP_DECL now sets `r9 = STATE_COMMENT` directly after consuming both `-` characters. The first comment body byte is consumed naturally on the next iteration.

---

## What Was Eliminated

| Removed | Replaced By |
|---------|-------------|
| `section .bss` (`cur_tagname`, `rawtext_tagname`) | `[rsp+8]` on stack; input buffer as source of truth |
| `tok_check_rawtext` (function) | `MATCH_RAWTEXT` macro |
| `tok_strcmp` (function) | immediate comparisons in `MATCH_RAWTEXT` |
| `tok_copy_tagname` (function) | `COPY_RAWTEXT_NAME` macro |
| `str_script`, `str_style`, `str_textarea` in `.data` | immediate literals in macro |
| `STATE_COMMENT_START` | folded into `STATE_MARKUP_DECL` |
| `div rcx` at EOF | `inc qword [rsp]` per emit |
| `push rbx` / `pop rbx` around `EMIT_TOKEN` | `r11` / `rdx` as scratch saves |
| `jmp [rel state_table + r9*8]` (unencodable) | `lea rcx, [rel state_table]; jmp [rcx + r9*8]` |

Final binary: **text=2548B, data=8B, bss=0B**. Assembles with zero warnings.

---

## Milestone 1.1 — Implementation Order

Current state: `html_tok.asm` assembles clean. Tests not yet written.

1. **`tests/test_main.c`** — unit tests against known HTML strings
2. **`tests/bench.c`** — throughput benchmark (MB/s)
3. `make test` — green under valgrind
4. `make bench` — record baseline MB/s in `log.md`
5. `make corpus && make bench` — test on real HTML (Wikipedia, MDN, WHATWG)
6. Token stream diff vs Lexbor on corpus — milestone 1.1 sign-off

### Unit test cases required

| Input | Expected tokens |
|-------|----------------|
| `<p>hello</p>` | START_TAG, TEXT, END_TAG, EOF |
| `<br/>` | START_TAG, EOF |
| `<img src="x.png" />` | START_TAG, EOF |
| `<!-- comment -->` | COMMENT, EOF |
| `<!DOCTYPE html>` | DOCTYPE, EOF |
| `<div class="a"><span>text</span></div>` | 4 tags + TEXT + EOF |
| `<style>body{}</style>` | START_TAG, TEXT, END_TAG, EOF |
| `<style type="text/css">body{}</style>` | START_TAG, TEXT, END_TAG, EOF |
| `<script>var x=1;</script>` | START_TAG, TEXT, END_TAG, EOF |
| `<textarea name="t">hello</textarea>` | START_TAG, TEXT, END_TAG, EOF |
| `<p>not rawtext</p>` | START_TAG, TEXT, END_TAG, EOF |
| `<>` | TEXT (`<` treated as text), EOF |
| `<!->` | COMMENT, EOF (bogus comment) |
| bare `<` at EOF | TEXT, EOF |

---

## Milestone 1.2 — LLVM-MCA Analysis

```bash
make mca SRC=src/html_tok.asm FN=state_data CPU=znver2
make mca SRC=src/html_tok.asm FN=state_rawtext CPU=znver2
```

Hot paths expected:
- `state_data` — one branch per byte, hot for large text runs
- `state_rawtext` — one branch per byte inside rawtext blocks
- `tok_scan` outer loop — `cmp/jae/movzx/inc/lea/jmp` = 6 instructions per byte

Target for 1.3: replace inner loops with SIMD scanning using `vpcmpeqb` + `vpmovmskb` to process 32 bytes per iteration.

---

## Milestone 1.3 — SIMD Hot Paths

Add AVX2 paths for:
- `state_data` inner loop: scan 32 bytes for `<` using `vpcmpeqb ymm, ymm, [rbx]` + `vpmovmskb eax, ymm` + `tzcnt` for first match position
- `state_rawtext` inner loop: same scan for `<`

Dispatch via `tok_html_init` using `DISPATCH_INIT` macro from `asm-base/include/dispatch.inc`. CPUID check runs once at init; hot path has zero branch cost.

Expected improvement: ~32× fewer iterations in DATA state for large text runs.

---

## Milestone 1.4 — CSS Tokenizer

New file: `src/css_tok.asm`. Same architecture as HTML tokenizer.

CSS token types (initial):
- `TOK_CSS_IDENT`, `TOK_CSS_HASH`, `TOK_CSS_STRING`, `TOK_CSS_NUMBER`
- `TOK_CSS_DELIM`, `TOK_CSS_WHITESPACE`, `TOK_CSS_COMMENT`
- `TOK_CSS_LBRACE`, `TOK_CSS_RBRACE`, `TOK_CSS_COLON`, `TOK_CSS_SEMI`
- `TOK_CSS_EOF`

Reference: CSS Syntax Level 3 spec tokenization algorithm.

---

## Known Limitations (deferred)

| # | Description | Target |
|---|-------------|--------|
| L1 | No attribute-level tokens (ATTR_NAME/VALUE). START_TAG spans full `<tag attr="val">` | 1.3+ |
| L2 | `<script>` treated as opaque rawtext — no script escape states | Post-1.1 |
| L3 | Missing rawtext tags: `<title>`, `<xmp>`, `<plaintext>` | Post-1.1 |
| L4 | No `<![CDATA[...]]>` — falls through as bogus comment | Post-1.1 |
| L5 | No character reference (`&amp;`, `&#x...;`) handling | Post-1.1 |
| L6 | Not thread-safe (rawtext_name on stack — re-entrant per call, but not concurrent on same token buffer) | Pre-1.6 |

---

## Rules (from assembly-rules)

Every session must:
1. Read `log.md` before touching code — know the current state
2. **Measure before changing** — record baseline with `make bench`
3. **Measure after changing** — record result, compute delta
4. Append to `log.md` — what changed, why, result (numbers required)
5. No "I think this is faster" — prove it with `perf stat -r 5` or LLVM-MCA

No undocumented changes. No unmeasured changes.
