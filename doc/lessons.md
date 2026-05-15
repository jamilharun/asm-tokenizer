# Assembly Reference — Lessons from asm-tokenizer

Checklists and quick-reference. Open this at the start of a new module.

---

## Before Writing Any Instructions

Answer these first. If you can't, stop and think.

```
[ ] Where does every piece of data live?
      register / stack frame / input buffer / .data / .bss
      if .bss: is it actually necessary, or is the data already in memory?

[ ] What is the lifetime of each piece of data?
      one dispatch / one tag / one function call / entire scan

[ ] Which registers are callee-saved in this function?
      mark them — you must push/pop these

[ ] What is the stack frame layout?
      draw [rsp+0], [rsp+8], ... before writing sub rsp, N
      verify alignment (see formula below)

[ ] What are the sticky register contracts?
      which registers hold state across multiple loop iterations?
      document them at the top of the file — every state that must NOT touch them

[ ] What does each macro assume about the machine state?
      write the assumptions as comments on the macro definition
```

---

## Stack Alignment Formula

System V AMD64: rsp must be 16-byte aligned **before** a `call`.

```
On function entry:  rsp ≡ 8  (mod 16)   ← call pushed 8-byte return addr

After N pushes:     rsp ≡ 8 − 8N  (mod 16)
After sub M:        rsp ≡ 8 − 8N − M  (mod 16)
Need:               result ≡ 0  (mod 16)
Solve for M:        M ≡ 8 − 8N  (mod 16)
```

**Common cases:**

| Pushes | sub needed for alignment | usable stack bytes |
|--------|--------------------------|-------------------|
| 0 | 8 | 8 |
| 1 | 0 | 0 (just alignment) |
| 2 | 8 | 8 |
| 3 | 0 | 0 |
| 4 | 8 | 8 |
| 5 | 0 | 0 |
| 6 | 8, 24, 40... | 8, 24, 40... |

Pick the smallest `sub rsp, M` that gives you enough space AND keeps alignment.
If you need more space: add 16 to M (stays aligned).

**This session:** 6 pushes → need M ≡ 8 (mod 16). Needed 24 bytes → `sub rsp, 24` ✓

---

## x86-64 Encoding Constraints

Things the assembler will silently truncate or warn about:

| Instruction | Constraint | Fix |
|-------------|-----------|-----|
| `cmp rax, imm64` | Not encodable. Only sign-extended imm32 allowed. Values > 0x7FFFFFFF are silently truncated. | `mov rcx, imm64 ; cmp rax, rcx` |
| `jmp [rel base + reg*scale]` | RIP-relative cannot combine with scaled index. | `lea rcx, [rel base] ; jmp [rcx + reg*scale]` |
| `or rax, imm64` | Same problem — only sign-extended imm32. | `mov rcx, imm64 ; or rax, rcx` |
| `mov reg, imm64` | **Only** `mov r64, imm64` is valid (10-byte encoding). Works fine. | — |
| `add rax, imm64` | Not encodable. | `mov rcx, imm64 ; add rax, rcx` |

**Rule of thumb:** any 64-bit immediate that isn't in a `mov r64, imm64` must go through a register first.

---

## NASM Local Label Scoping

`.label` is scoped to the most recently defined **global** label.

```nasm
global my_func
my_func:
    jae  .overflow     ; resolves to my_func.overflow — OK

some_state:            ; plain label, NOT global
    jae  .overflow     ; resolves to some_state.overflow — NOT my_func.overflow
                       ; the assembler may silently resolve wrong or error
```

**Fix:** anything that macros or out-of-scope code jumps to must be a global (non-dot) label.

```nasm
tok_overflow:          ; global — reachable from any macro expansion
    mov rax, -1
    jmp tok_done
```

---

## System V AMD64 ABI — Quick Reference

**Argument registers** (in order): `rdi  rsi  rdx  rcx  r8  r9`

**Return value:** `rax` (integer), `xmm0` (float)

**Callee-saved** (you must push/pop if you use these):
```
rbx  rbp  r12  r13  r14  r15
```

**Caller-saved** (free to clobber, caller expects them to be trashed):
```
rax  rcx  rdx  rsi  rdi  r8  r9  r10  r11
```

**Stack:** 16-byte aligned before `call`. `rsp+8` alignment on function entry.

---

## Multi-Byte String Matching Recipe

For fixed strings up to 8 bytes — no loop, no function call.

**Step 1:** check length first. Mismatched length exits immediately.

**Step 2:** load bytes, OR with lowercase mask, compare against immediate.

```nasm
; Match 5-byte string "style" (case-insensitive)
cmp  rcx, 5              ; rcx = input length
jne  .no_match
mov  eax, dword [rsi]    ; load first 4 bytes
or   eax, 0x20202020     ; fold to lowercase
cmp  eax, 0x6C797473     ; "styl" — derive below
jne  .no_match
movzx ecx, byte [rsi+4]
or   cl, 0x20
cmp  cl, 0x65            ; 'e'
jne  .no_match
; matched
```

**Deriving the immediate (little-endian):**
```
String:  s    t    y    l
Hex:     73   74   79   6C
         ↑                ↑
      bits[7:0]      bits[31:24]
Immediate: 0x6C797473
```

Low byte = first character. High byte = last character of the chunk.

**For 8-byte strings:** use `qword` load. **Cannot** use `cmp rax, imm64` — must `mov rcx, imm64 ; cmp rax, rcx`.

**Lowercase mask:** `0x20` per byte. Works for A–Z → a–z. Safe on digits and symbols (0x20 sets bit 5, which is already set in lowercase letters and doesn't affect ASCII digits/punctuation in a way that collides with letter values).

---

## Macro Design Rules

```
[ ] Document what the macro clobbers (list every register)
[ ] Document what the macro assumes about machine state
      (rsp position, register contents, flags)
[ ] If the macro reads/writes [rsp+N]: the assumption is
      "rsp has not moved since frame setup" — document it explicitly
[ ] Use %%label for local labels inside macros (unique per expansion)
[ ] Do NOT use .label inside macros — scoping is unpredictable
[ ] If the macro can jump to an error handler: use a global label,
      not a local one
```

**Red flag:** a macro that contains `push` or `pop` — it shifts rsp,
which invalidates any other macro that uses [rsp+N].

---

## State Machine Design Checklist

Before adding a state:

```
[ ] Is this state doing real work, or just routing to another state?
      If routing: collapse it. One fewer tok_scan iteration per occurrence.

[ ] What is the one reason this state exists?
      If you need two sentences to answer, split or reconsider.

[ ] What registers does this state read that were set by a previous state?
      Document the contract. Which states must NOT modify those registers?

[ ] Can this state be hit from any other path not through the intended transition?
      Check the state table — every entry is reachable.
```

---

## Diagnostic Checklist

When something is wrong and you don't know where:

```
[ ] Wrong token offsets or lengths?
    → Check EMIT_TOKEN: is r15 pointing to the right byte?
    → Did rsp shift before EMIT_TOKEN? (push/pop wrapping it?)
    → Is rbx pointing one past the end of the token?

[ ] Wrong token count?
    → Is tok_count at [rsp]?
    → Did any push/pop happen between prologue sub and EMIT_TOKEN?
    → Is the EOF token being counted?

[ ] Assembler warning "signed dword exceeds bounds"?
    → You have an imm64 in a cmp/or/add — move to register first

[ ] Assembler warning "indirect address displacements cannot be RIP-relative"?
    → jmp/call with [rel base + reg*scale] — use lea + indirect

[ ] State machine jumping to wrong handler?
    → State indices in %defines don't match order in state_table
    → Count entries in state_table, count %defines, verify they match

[ ] Rawtext end-tag not matching?
    → Is rawtext_name at [rsp+8] null-terminated?
    → Was COPY_RAWTEXT_NAME called before entering RAWTEXT/SCRIPT state?
    → Is the comparison case-insensitive (OR with 0x20 on input bytes)?

[ ] Segfault inside the scan loop?
    → Stack misaligned before a call inside a state handler
    → r15 or rbp pointing outside input buffer
    → out_end (r14) calculation wrong: tokens + max_tokens*10, not *sizeof(tok_token_t)
```

---

## Register Layout Template

Fill this in before writing any instructions in a new module:

```nasm
; -----------------------------------------------------------------------
; Register layout — callee-saved, held across the entire loop:
;
;   rXX = name   — description
;   rXX = name   — description
;   ...
;
; Sticky volatile registers (valid only between specific states):
;
;   rXX = name   — valid from STATE_X to STATE_Y
;                  INVARIANT: states [A, B, C] must NOT modify rXX
;
; Scratch (free in every handler):
;
;   rax, rcx, rdx, rsi, rdi, r11
;   al = current input byte on handler entry (rbx already advanced)
;
; Stack frame: sub rsp, N
;   [rsp +  0]  name   (size)   description
;   [rsp +  N]  name   (size)   description
; -----------------------------------------------------------------------
```

---

## The One Rule

> Data layout first. Registers second. Instructions last.
>
> If you know where every byte lives and how long it lives,
> the instructions are obvious. If you don't, no amount of
> clever code fixes a bad layout.
