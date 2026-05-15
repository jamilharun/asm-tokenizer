# asm-tokenizer — Session Log

Rule: append an entry every session. Numbers required. No undocumented changes.

---

## 2026-05-14 — Session 1 — Milestone 1.1: State machine + tests

**State before this session:** `src/html_tok.asm` assembled clean (text=2548B, data=8B, bss=0B,
zero warnings). No tests, no benchmark. Architecture redesign complete (8 pre-assembly bugs fixed).

**Changes this session:**
- Created `tests/test_main.c` — 17 unit tests covering all plan-required cases
- Created `tests/bench.c` — throughput benchmark with corpus + synthetic-100KB fallback
- Created `log.md` (this file)

**Baseline benchmark:** See test run output below (first measurement).

**test results:** TBD — run `make test`
**bench results:** TBD — run `make bench`

---
