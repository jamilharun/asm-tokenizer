# asm-tokenizer

> **Disclaimer:** This project was designed and written with AI assistance (Claude by Anthropic).

Standalone SIMD HTML and CSS tokenizer in pure x86-64 assembly. Takes raw bytes, outputs a flat token stream via a C-compatible interface. No heap allocation per token.

**Status:** Milestone 1.1 in progress — scalar state machine assembles clean, tests not yet written.

---

## Interface

```c
#include "include/tokenizer.h"

// Call once at process start
void tok_html_init(void);

// Tokenize HTML — returns token count, or -1 if tokens array is full
int64_t tok_html_tokenize(const uint8_t *input, uint64_t len,
                          tok_token_t   *tokens, uint64_t max_tokens);
```

```c
// 10 bytes per token, packed. Caller owns the array.
typedef struct __attribute__((packed)) {
    uint16_t type;    // tok_html_type_t
    uint32_t offset;  // byte offset from input start
    uint32_t length;  // byte length
} tok_token_t;

typedef enum {
    TOK_HTML_EOF       = 0,
    TOK_HTML_DOCTYPE   = 1,
    TOK_HTML_START_TAG = 2,
    TOK_HTML_END_TAG   = 3,
    TOK_HTML_COMMENT   = 4,
    TOK_HTML_TEXT      = 5,
    TOK_HTML_CDATA     = 6,
} tok_html_type_t;
```

---

## Build

Requires: `nasm`, `gcc`, `make`, `valgrind`, `llvm-mca` (Arch: `sudo pacman -S nasm llvm valgrind`)

```bash
make            # debug build (assertions on)
make release    # optimized build
make test       # build + run tests under valgrind
make bench      # build + run throughput benchmark
make corpus     # download test HTML files (Wikipedia, MDN, WHATWG)

make mca SRC=src/html_tok.asm           # LLVM-MCA on whole file
make mca SRC=src/html_tok.asm FN=state_data  # single function
make mca SRC=src/html_tok.asm CPU=znver2     # override target CPU (default: znver2)
```

Depends on `asm-base` via symlink (`asm-base → ../asm-base`).

---

## Architecture

### State machine

The tokenizer is a byte-at-a-time state machine. The outer loop loads one byte, then dispatches through a jump table indexed by the current state:

```nasm
tok_scan:
    movzx eax, byte [rbx]   ; load byte
    inc   rbx               ; advance
    lea   rcx, [rel state_table]
    jmp   [rcx + r9*8]      ; dispatch
```

20 states cover the HTML5 tokenizer spec for real-page correctness:

| State | Purpose |
|-------|---------|
| `DATA` | text content, scanning for `<` |
| `TAG_OPEN` | after `<` |
| `END_TAG_OPEN` | after `</` |
| `TAG_NAME` | reading tag name |
| `BEFORE_ATTR` | whitespace between tag name and attributes |
| `ATTR_NAME` | reading attribute name |
| `AFTER_ATTR_NAME` | after attr name, looking for `=` |
| `BEFORE_ATTR_VAL` | after `=` |
| `ATTR_VAL_DOUBLE/SINGLE/UNQUOTED` | reading attribute value |
| `SELF_CLOSE` | after `/` in a tag |
| `MARKUP_DECL` | after `<!` |
| `COMMENT` | inside `<!-- -->` |
| `COMMENT_END_DASH/END` | end-comment detection |
| `DOCTYPE` | inside `<!DOCTYPE ...>` |
| `BOGUS_COMMENT` | malformed markup |
| `RAWTEXT` | inside `<style>`, `<textarea>` |
| `SCRIPT` | inside `<script>` |

Attributes are consumed (walked through) but not emitted as tokens in Milestone 1.1. `START_TAG` spans the full `<tag attr="val">`.

### Register layout

| Register | Role |
|----------|------|
| `rbp` | `base` — input base pointer (const) |
| `rbx` | `cur` — current scan position |
| `r12` | `end` — input + len |
| `r13` | `out` — token write pointer |
| `r14` | `out_end` — capacity limit |
| `r15` | `tstart` — pointer to start of current token |
| `r10` | `nend` — exclusive end of tag name (set in `TAG_NAME`, read in `BEFORE_ATTR`) |
| `r8`  | `etag` — 0 = start tag, 1 = end tag |
| `r9`  | `state` — state table index |
| `r11` | scratch in `state_rawtext` only |

### Stack frame

```
sub rsp, 24     ; after 6 callee-save pushes — 16-byte aligned

[rsp +  0]  tok_count     (8 bytes)  returned at EOF
[rsp +  8]  rawtext_name  (16 bytes) lowercase end-tag match target for rawtext
```

No `.bss` — zero global mutable state. The tokenizer is re-entrant.

### EMIT_TOKEN macro

```nasm
; Writes tok_token_t at [r13], advances r13, increments tok_count at [rsp].
; Token span: [r15 .. rbx).  offset = r15 − rbp.  length = rbx − r15.
; Jumps to tok_overflow on capacity exhaustion.
; Requirement: rsp must not be modified (no push/pop) around any EMIT_TOKEN call.
```

### Rawtext detection (MATCH_RAWTEXT macro)

When a start tag closes, the tag name is compared inline against `"style"`, `"script"`, `"textarea"` using multi-byte loads — no function calls, no BSS reads.

```nasm
; "script" (len 6): 4-byte load + 2-byte load, OR with 0x20... mask, immediate cmp
; "style"  (len 5): 4-byte load + 1-byte load
; "textarea" (len 8): 8-byte load (literal loaded into register — cmp imm64 not encodable)
```

The tag name is read directly from the input buffer at `[r15+1 .. nend)`. Nothing is written to a side buffer during scanning.

When a rawtext/script tag is detected, the name is copied lowercased to `[rsp+8]` once on entry. `state_rawtext` matches against `[rsp+8]` for every `</...>` candidate.

---

## Key Design Decisions

**Input buffer as source of truth.** The tag name is already in memory at `[r15+1 .. nend)`. Writing it again into a side buffer (the original approach) was unnecessary and added one store per character in `TAG_NAME` state.

**r10 = nend across attribute parsing.** `STATE_TAG_NAME` saves the name-end pointer in `r10` when transitioning to `STATE_BEFORE_ATTR`. All attribute states (`ATTR_NAME`, `ATTR_VAL_*`, etc.) preserve `r10`, so `STATE_BEFORE_ATTR` can still do the rawtext check when a tag like `<style type="text/css">` closes.

**Token count via stack counter.** `EMIT_TOKEN` increments `[rsp]` on every emit. EOF returns `[rsp]` directly — no `div` instruction.

**No push/pop around EMIT_TOKEN.** Since EMIT_TOKEN reads/writes `[rsp]` for the count, rsp must not shift. Uses `rdx` (in `state_data`) and `r11` (in `state_rawtext`) as scratch saves instead.

---

## Milestones

| # | Goal | Done when |
|---|------|-----------|
| **1.1** | Scalar HTML tokenizer, correct on real pages | Unit tests pass; token stream matches Lexbor on 3+ real HTML files |
| **1.2** | LLVM-MCA analysis | Hot loops identified; bottlenecks in log |
| **1.3** | SIMD hot paths | >500 MB/s on 100 KB HTML |
| **1.4** | CSS tokenizer | Passes CSS tests; benchmarked vs libcss |
| **1.5** | Fuzz | Zero crashes after 24h AFL run |
| **1.6** | Freeze C interface | `tokenizer.h` v1.0; linked from asm-dom |

---

## See Also

- `doc/session-2026-05-14.md` — design decisions, bugs found pre-assembly, architectural changes
- `asm-base/README.md` — macro library and build system documentation
