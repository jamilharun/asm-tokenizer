; html_tok.asm — scalar HTML tokenizer, Milestone 1.1
;
; C interface:
;   void    tok_html_init(void)
;   int64_t tok_html_tokenize(const uint8_t *input, uint64_t len,
;                             tok_token_t   *tokens, uint64_t max_tokens)
;
; tok_token_t layout (10 bytes, packed):
;   [+0] u16 type | [+2] u32 offset | [+6] u32 length
;
; -----------------------------------------------------------------------
; Register layout — callee-saved, held across the entire scan:
;
;   rbp = base    input base pointer (const)
;   rbx = cur     current scan position
;   r12 = end     input + len  (one past last byte)
;   r13 = out     next write slot in tokens array
;   r14 = out_end tokens + max_tokens*10  (capacity limit)
;   r15 = tstart  pointer to first byte of the current token
;   r10 = nend    exclusive end pointer of the current tag name;
;                 set in STATE_TAG_NAME on whitespace/slash/close,
;                 read in STATE_BEFORE_ATTR on '>'.
;                 INVARIANT: no state between STATE_TAG_NAME and
;                 STATE_BEFORE_ATTR.close modifies r10.
;   r8  = etag    0 = start tag, 1 = end tag
;   r9  = state   index into state_table
;
; Volatile (scratch within a single handler dispatch):
;   rax, rcx, rdx, rsi, rdi  — general scratch
;   r11  — used in state_rawtext to save/restore rbx without push/pop
;          (must not be used by any other state that can interleave)
;   al   — current input byte (already consumed, rbx advanced past it)
;
; -----------------------------------------------------------------------
; Stack frame (sub rsp, 24 after 6 pushes — 16-byte aligned):
;
;   entry rsp ≡ 8  (mod 16)   [call pushed return addr]
;   after 6 pushes: ≡ 8       [48 ≡ 0 mod 16, so 8−0 = 8]
;   after sub 24:  ≡ 0  ✓
;
;   [rsp +  0]  tok_count    qword  token counter (returned at EOF)
;   [rsp +  8]  rawtext_name 16 B   lowercase end-tag match target

BITS 64

%include "constants.inc"
%include "debug.inc"
%include "dispatch.inc"

; -----------------------------------------------------------------------
; States
; -----------------------------------------------------------------------
%define STATE_DATA              0
%define STATE_TAG_OPEN          1
%define STATE_END_TAG_OPEN      2
%define STATE_TAG_NAME          3
%define STATE_BEFORE_ATTR       4
%define STATE_ATTR_NAME         5
%define STATE_AFTER_ATTR_NAME   6
%define STATE_BEFORE_ATTR_VAL   7
%define STATE_ATTR_VAL_DOUBLE   8
%define STATE_ATTR_VAL_SINGLE   9
%define STATE_ATTR_VAL_UNQUOTED 10
%define STATE_SELF_CLOSE        11
%define STATE_BOGUS_COMMENT     12
%define STATE_MARKUP_DECL       13
%define STATE_COMMENT           14
%define STATE_COMMENT_END_DASH  15
%define STATE_COMMENT_END       16
%define STATE_DOCTYPE           17
%define STATE_RAWTEXT           18
%define STATE_SCRIPT            19

; -----------------------------------------------------------------------
; Token types (must match include/tokenizer.h)
; -----------------------------------------------------------------------
%define TOK_HTML_EOF        0
%define TOK_HTML_DOCTYPE    1
%define TOK_HTML_START_TAG  2
%define TOK_HTML_END_TAG    3
%define TOK_HTML_COMMENT    4
%define TOK_HTML_TEXT       5

; -----------------------------------------------------------------------
; IS_WS dest_label
; Jumps to dest_label if al is ASCII whitespace (space/tab/LF/FF/CR).
; Falls through if not. Does not modify al or any register.
; -----------------------------------------------------------------------
%macro IS_WS 1
    cmp al, ' '
    je  %1
    cmp al, 0x09
    je  %1
    cmp al, 0x0A
    je  %1
    cmp al, 0x0C
    je  %1
    cmp al, 0x0D
    je  %1
%endmacro

; -----------------------------------------------------------------------
; EMIT_TOKEN type_imm
;
; Writes one tok_token_t at [r13] and advances r13 by 10.
; Increments tok_count at [rsp].
; Token span: [r15 .. rbx).
;   offset = r15 − rbp
;   length = rbx  − r15
;
; Jumps to tok_overflow on capacity exhaustion.
; Clobbers rax.
;
; REQUIREMENT: rsp must not be modified between the sub rsp, 24 in the
; prologue and any EMIT_TOKEN call. No push/pop may wrap an EMIT_TOKEN.
; -----------------------------------------------------------------------
%macro EMIT_TOKEN 1
    cmp  r13, r14
    jae  tok_overflow
    mov  word  [r13], %1
    mov  rax, r15
    sub  rax, rbp
    mov  dword [r13+2], eax     ; u32 offset
    mov  rax, rbx
    sub  rax, r15
    mov  dword [r13+6], eax     ; u32 length
    add  r13, 10
    inc  qword [rsp]            ; tok_count++
%endmacro

; -----------------------------------------------------------------------
; MATCH_RAWTEXT nstart_reg, nlen_reg
;
; Checks whether the tag name in the input buffer is a rawtext or script tag.
; Compares against "script", "style", "textarea" using multi-byte loads.
; Input bytes are OR'd with 0x20... to fold to lowercase before comparison.
; Comparison literals are already lowercase.
;
; nstart_reg  — pointer to first char of tag name in input
; nlen_reg    — name length (nend − nstart); must be in a 64-bit register
;
; Returns rax: 0 = neither, 1 = rawtext (style/textarea), 2 = script
; Clobbers: rax, rcx
; Does NOT modify nstart_reg or nlen_reg.
;
; Byte-order verification (little-endian loads):
;   "scri" → s=73 c=63 r=72 i=69 → dword 0x69726373
;   "pt"   → p=70 t=74           → word  0x7470
;   "styl" → s=73 t=74 y=79 l=6C → dword 0x6C797473
;   "textarea" → t=74 e=65 x=78 t=74 a=61 r=72 e=65 a=61 → qword 0x6165726174786574
; -----------------------------------------------------------------------
%macro MATCH_RAWTEXT 2

    ; --- "script" (len 6) ---
    cmp  %2, 6
    jne  %%ns
    mov  eax, dword [%1]
    or   eax, 0x20202020
    cmp  eax, 0x69726373
    jne  %%ns
    movzx ecx, word [%1 + 4]
    or   cx, 0x2020
    cmp  cx, 0x7470
    jne  %%ns
    mov  rax, 2
    jmp  %%done
%%ns:

    ; --- "style" (len 5) ---
    cmp  %2, 5
    jne  %%ny
    mov  eax, dword [%1]
    or   eax, 0x20202020
    cmp  eax, 0x6C797473
    jne  %%ny
    movzx ecx, byte [%1 + 4]
    or   cl, 0x20
    cmp  cl, 0x65
    jne  %%ny
    mov  rax, 1
    jmp  %%done
%%ny:

    ; --- "textarea" (len 8) ---
    cmp  %2, 8
    jne  %%nt
    mov  rax, qword [%1]
    mov  rcx, 0x2020202020202020
    or   rax, rcx
    mov  rcx, 0x6165726174786574  ; cmp rax,imm64 not encodable — use register
    cmp  rax, rcx
    jne  %%nt
    mov  rax, 1
    jmp  %%done
%%nt:

    xor  rax, rax
%%done:
%endmacro

; -----------------------------------------------------------------------
; COPY_RAWTEXT_NAME src_reg, end_reg
;
; Copies [src_reg .. end_reg) lowercased into rawtext_name at [rsp+8].
; Used when entering STATE_RAWTEXT or STATE_SCRIPT.
; Clobbers: rsi, rdi, eax
; -----------------------------------------------------------------------
%macro COPY_RAWTEXT_NAME 2
    mov  rsi, %1
    lea  rdi, [rsp + 8]
%%cloop:
    cmp  rsi, %2
    jae  %%cdone
    movzx eax, byte [rsi]
    or   al, 0x20
    mov  [rdi], al
    inc  rsi
    inc  rdi
    jmp  %%cloop
%%cdone:
    mov  byte [rdi], 0
%endmacro

; -----------------------------------------------------------------------
; section .data
; -----------------------------------------------------------------------
section .data

DISPATCH_DECL tok_html_tokenize

state_table:
    dq state_data
    dq state_tag_open
    dq state_end_tag_open
    dq state_tag_name
    dq state_before_attr
    dq state_attr_name
    dq state_after_attr_name
    dq state_before_attr_val
    dq state_attr_val_double
    dq state_attr_val_single
    dq state_attr_val_unquoted
    dq state_self_close
    dq state_bogus_comment
    dq state_markup_decl
    dq state_comment
    dq state_comment_end_dash
    dq state_comment_end
    dq state_doctype
    dq state_rawtext
    dq state_script

; -----------------------------------------------------------------------
; section .text  (no .bss — all state is in registers or the stack frame)
; -----------------------------------------------------------------------
section .text

; -----------------------------------------------------------------------
; tok_html_init
; Milestone 1.1: scalar only — both slots wire to scalar impl.
; -----------------------------------------------------------------------
global tok_html_init
tok_html_init:
    lea  rax, [rel tok_html_tokenize_scalar]
    mov  [rel tok_html_tokenize_fn], rax
    ret

; -----------------------------------------------------------------------
; tok_html_tokenize — dispatched entry point
; rdi=input  rsi=len  rdx=tokens  rcx=max_tokens  → rax=count or -1
; -----------------------------------------------------------------------
global tok_html_tokenize
tok_html_tokenize:
    DISPATCH_CALL tok_html_tokenize
    ret

; -----------------------------------------------------------------------
; tok_html_tokenize_scalar
; -----------------------------------------------------------------------
global tok_html_tokenize_scalar
tok_html_tokenize_scalar:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub  rsp, 24            ; [rsp+0]=tok_count  [rsp+8]=rawtext_name (16B)

    ASSERT_NOT_NULL rdi
    ASSERT_NOT_NULL rdx

    mov  qword [rsp], 0     ; tok_count = 0

    mov  rbp, rdi           ; base = input
    mov  rbx, rdi           ; cur  = input
    mov  r12, rdi
    add  r12, rsi           ; end  = input + len

    mov  r13, rdx           ; out  = tokens
    imul rcx, 10
    lea  r14, [rdx + rcx]   ; out_end = tokens + max_tokens*10

    mov  r15, rbx           ; tstart = input
    mov  r9,  STATE_DATA
    xor  r8,  r8            ; etag = 0
    xor  r10, r10           ; nend = 0 (undefined until set in TAG_NAME)

; -----------------------------------------------------------------------
; Main scan loop
; -----------------------------------------------------------------------
tok_scan:
    cmp  rbx, r12
    jae  tok_eof

    movzx eax, byte [rbx]
    inc  rbx
    lea  rcx, [rel state_table]
    jmp  [rcx + r9*8]

; -----------------------------------------------------------------------
; EOF handler
; -----------------------------------------------------------------------
tok_eof:
    ; Flush trailing text if we're in DATA state and there's content
    cmp  r9, STATE_DATA
    jne  .no_text
    cmp  rbx, r15
    je   .no_text
    EMIT_TOKEN TOK_HTML_TEXT
.no_text:
    ; Emit EOF token
    cmp  r13, r14
    jae  tok_overflow
    mov  word  [r13],   TOK_HTML_EOF
    mov  dword [r13+2], 0
    mov  dword [r13+6], 0
    add  r13, 10
    inc  qword [rsp]        ; count EOF token

    mov  rax, [rsp]         ; return token count
    jmp  tok_done

; -----------------------------------------------------------------------
; Overflow / epilogue
; -----------------------------------------------------------------------
tok_overflow:
    mov  rax, -1

tok_done:
    add  rsp, 24
    pop  r15
    pop  r14
    pop  r13
    pop  r12
    pop  rbx
    pop  rbp
    ret

; -----------------------------------------------------------------------
; STATE HANDLERS
;
; Entry contract:
;   al  = current byte (rbx already advanced past it)
;   r9  = current state
;   r15 = tstart pointer
;   r8  = etag flag
;   r10 = nend (valid after TAG_NAME sets it)
;
; Exit: jmp tok_scan
; -----------------------------------------------------------------------

; -----------------------------------------------------------------------
; STATE_DATA — text content, scanning for '<'
; -----------------------------------------------------------------------
state_data:
    cmp  al, '<'
    jne  tok_scan

    ; Flush text token: span = [r15 .. '<')  i.e. [r15 .. rbx-1)
    ; rbx was advanced past '<', so '<' is at rbx-1
    lea  r11, [rbx - 1]     ; r11 = pointer to '<'
    cmp  r11, r15           ; any text before '<'?
    jle  .no_text
    ; EMIT_TOKEN uses rbx as token end — set it to '<', save original in rdx
    ; rdx is volatile (caller-saved); EMIT_TOKEN does not use rdx
    mov  rdx, rbx
    mov  rbx, r11
    EMIT_TOKEN TOK_HTML_TEXT
    mov  rbx, rdx           ; restore rbx (no push/pop — rsp unchanged)
.no_text:
    mov  r15, r11           ; tstart = pointer to '<'
    mov  r9,  STATE_TAG_OPEN
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_TAG_OPEN — after '<'
; -----------------------------------------------------------------------
state_tag_open:
    cmp  al, '/'
    je   .slash
    cmp  al, '!'
    je   .bang

    mov  cl, al
    or   cl, 0x20
    cmp  cl, 'a'
    jb   .bogus
    cmp  cl, 'z'
    ja   .bogus

    xor  r8, r8             ; etag = 0
    dec  rbx                ; re-read first name char in TAG_NAME
    mov  r9, STATE_TAG_NAME
    jmp  tok_scan

.slash:
    mov  r9, STATE_END_TAG_OPEN
    jmp  tok_scan

.bang:
    mov  r9, STATE_MARKUP_DECL
    jmp  tok_scan

.bogus:
    ; '<' followed by invalid char — treat '<' as text, reprocess char
    dec  rbx
    mov  r9, STATE_DATA
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_END_TAG_OPEN — after '</'
; -----------------------------------------------------------------------
state_end_tag_open:
    mov  cl, al
    or   cl, 0x20
    cmp  cl, 'a'
    jb   .bogus
    cmp  cl, 'z'
    ja   .bogus

    mov  r8, 1              ; etag = 1
    dec  rbx
    mov  r9, STATE_TAG_NAME
    jmp  tok_scan

.bogus:
    mov  r9, STATE_BOGUS_COMMENT
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_TAG_NAME — scanning the tag name character by character
;
; On whitespace: save nend = rbx−1 in r10, go to BEFORE_ATTR
; On '>': inline rawtext check, emit tag token
; On '/': save nend = rbx−1 in r10, go to SELF_CLOSE
; Other: continue (no side-buffer writes)
; -----------------------------------------------------------------------
state_tag_name:
    cmp  al, '>'
    je   .close

    IS_WS .whitespace

    cmp  al, '/'
    je   .self_close

    jmp  tok_scan           ; keep scanning — name char

.whitespace:
    lea  r10, [rbx - 1]     ; nend = pointer to whitespace (exclusive end of name)
    mov  r9, STATE_BEFORE_ATTR
    jmp  tok_scan

.self_close:
    lea  r10, [rbx - 1]     ; nend = pointer to '/'
    mov  r9, STATE_SELF_CLOSE
    jmp  tok_scan

.close:
    ; rbx is past '>' — name = [r15+1 .. rbx-1)
    cmp  r8, 1
    je   .close_end

    ; Start tag: check for rawtext/script
    lea  rsi, [r15 + 1]     ; nstart
    lea  r10, [rbx - 1]     ; nend (reuse r10 consistently)
    mov  rcx, r10
    sub  rcx, rsi           ; nlen

    MATCH_RAWTEXT rsi, rcx  ; rax = 0/1/2
    test rax, rax
    jz   .close_normal

    ; Rawtext or script — copy name to stack frame before emitting
    COPY_RAWTEXT_NAME rsi, r10
    EMIT_TOKEN TOK_HTML_START_TAG
    mov  r15, rbx           ; tstart = start of rawtext content
    cmp  rax, 2
    je   .to_script
    mov  r9, STATE_RAWTEXT
    jmp  tok_scan
.to_script:
    mov  r9, STATE_SCRIPT
    jmp  tok_scan

.close_normal:
    EMIT_TOKEN TOK_HTML_START_TAG
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

.close_end:
    EMIT_TOKEN TOK_HTML_END_TAG
    xor  r8, r8
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_BEFORE_ATTR — whitespace and attributes between tag name and '>'
; Also drains end-tag trailing whitespace.
; r10 = nend (tag name end pointer, set by STATE_TAG_NAME)
; -----------------------------------------------------------------------
state_before_attr:
    cmp  al, '>'
    je   .close
    cmp  al, '/'
    je   .self_close

    IS_WS tok_scan

    dec  rbx
    mov  r9, STATE_ATTR_NAME
    jmp  tok_scan

.close:
    cmp  r8, 1
    je   .close_end

    ; Start tag — rawtext check using saved nend in r10
    lea  rsi, [r15 + 1]     ; nstart
    mov  rcx, r10
    sub  rcx, rsi           ; nlen = nend − nstart

    MATCH_RAWTEXT rsi, rcx
    test rax, rax
    jz   .close_normal

    COPY_RAWTEXT_NAME rsi, r10
    EMIT_TOKEN TOK_HTML_START_TAG
    mov  r15, rbx
    cmp  rax, 2
    je   .to_script
    mov  r9, STATE_RAWTEXT
    jmp  tok_scan
.to_script:
    mov  r9, STATE_SCRIPT
    jmp  tok_scan

.close_normal:
    EMIT_TOKEN TOK_HTML_START_TAG
    xor  r8, r8
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

.close_end:
    EMIT_TOKEN TOK_HTML_END_TAG
    xor  r8, r8
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

.self_close:
    mov  r9, STATE_SELF_CLOSE
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_ATTR_NAME — consuming attribute name (not emitted)
; Does NOT modify r10.
; -----------------------------------------------------------------------
state_attr_name:
    cmp  al, '>'
    je   state_before_attr.close
    cmp  al, '='
    je   .eq
    cmp  al, '/'
    je   state_before_attr.self_close

    IS_WS .ws

    jmp  tok_scan

.ws:
    mov  r9, STATE_AFTER_ATTR_NAME
    jmp  tok_scan

.eq:
    mov  r9, STATE_BEFORE_ATTR_VAL
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_AFTER_ATTR_NAME — after attr name whitespace, looking for '='
; Does NOT modify r10.
; -----------------------------------------------------------------------
state_after_attr_name:
    cmp  al, '='
    je   .eq
    cmp  al, '>'
    je   state_before_attr.close
    cmp  al, '/'
    je   state_before_attr.self_close

    IS_WS tok_scan

    dec  rbx
    mov  r9, STATE_ATTR_NAME
    jmp  tok_scan

.eq:
    mov  r9, STATE_BEFORE_ATTR_VAL
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_BEFORE_ATTR_VAL — after '=', expecting a quoted or unquoted value
; Does NOT modify r10.
; -----------------------------------------------------------------------
state_before_attr_val:
    cmp  al, '"'
    je   .dq
    cmp  al, 0x27
    je   .sq
    cmp  al, '>'
    je   state_before_attr.close

    IS_WS tok_scan

    mov  r9, STATE_ATTR_VAL_UNQUOTED
    jmp  tok_scan

.dq:
    mov  r9, STATE_ATTR_VAL_DOUBLE
    jmp  tok_scan

.sq:
    mov  r9, STATE_ATTR_VAL_SINGLE
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_ATTR_VAL_DOUBLE / _SINGLE / _UNQUOTED
; None modify r10.
; -----------------------------------------------------------------------
state_attr_val_double:
    cmp  al, '"'
    jne  tok_scan
    mov  r9, STATE_BEFORE_ATTR
    jmp  tok_scan

state_attr_val_single:
    cmp  al, 0x27
    jne  tok_scan
    mov  r9, STATE_BEFORE_ATTR
    jmp  tok_scan

state_attr_val_unquoted:
    cmp  al, '>'
    je   state_before_attr.close

    IS_WS .ws

    jmp  tok_scan
.ws:
    mov  r9, STATE_BEFORE_ATTR
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_SELF_CLOSE — after '/' in a tag, expecting '>'
; -----------------------------------------------------------------------
state_self_close:
    cmp  al, '>'
    jne  .not_close
    cmp  r8, 1
    je   .end
    EMIT_TOKEN TOK_HTML_START_TAG
    xor  r8, r8
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan
.end:
    EMIT_TOKEN TOK_HTML_END_TAG
    xor  r8, r8
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan
.not_close:
    mov  r9, STATE_BEFORE_ATTR
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_MARKUP_DECL — after '<!'
; '--' → STATE_COMMENT (directly, no intermediate state)
; 'D'  → STATE_DOCTYPE
; else → STATE_BOGUS_COMMENT
; -----------------------------------------------------------------------
state_markup_decl:
    cmp  al, '-'
    je   .dash

    mov  cl, al
    or   cl, 0x20
    cmp  cl, 'd'
    je   .doctype

    mov  r9, STATE_BOGUS_COMMENT
    jmp  tok_scan

.dash:
    cmp  rbx, r12
    jae  .bogus
    movzx ecx, byte [rbx]
    cmp  cl, '-'
    jne  .bogus
    inc  rbx                ; consume second '-'
    mov  r9, STATE_COMMENT  ; jump directly — no STATE_COMMENT_START needed
    jmp  tok_scan

.doctype:
    mov  r9, STATE_DOCTYPE
    jmp  tok_scan

.bogus:
    mov  r9, STATE_BOGUS_COMMENT
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_COMMENT — inside comment body, scanning for '-'
; -----------------------------------------------------------------------
state_comment:
    cmp  al, '-'
    jne  tok_scan
    mov  r9, STATE_COMMENT_END_DASH
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_COMMENT_END_DASH — after first '-' in comment
; -----------------------------------------------------------------------
state_comment_end_dash:
    cmp  al, '-'
    jne  .back
    mov  r9, STATE_COMMENT_END
    jmp  tok_scan
.back:
    mov  r9, STATE_COMMENT
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_COMMENT_END — after '--', expecting '>'
; -----------------------------------------------------------------------
state_comment_end:
    cmp  al, '>'
    jne  .not_gt
    EMIT_TOKEN TOK_HTML_COMMENT
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan
.not_gt:
    cmp  al, '-'
    je   tok_scan           ; '--->' stays in COMMENT_END
    mov  r9, STATE_COMMENT  ; '--x' → back to body
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_DOCTYPE — inside <!DOCTYPE ...>, scan to '>'
; -----------------------------------------------------------------------
state_doctype:
    cmp  al, '>'
    jne  tok_scan
    EMIT_TOKEN TOK_HTML_DOCTYPE
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_BOGUS_COMMENT — malformed markup, scan to '>', emit as COMMENT
; -----------------------------------------------------------------------
state_bogus_comment:
    cmp  al, '>'
    jne  tok_scan
    EMIT_TOKEN TOK_HTML_COMMENT
    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_RAWTEXT — inside <style> or <textarea>
; Scans for </tagname> against rawtext_name at [rsp+8].
; Emits TEXT + END_TAG on match.
;
; Uses r11 as scratch (rbx save) — no push/pop, so [rsp] is always
; tok_count and EMIT_TOKEN's inc [rsp] is always correct.
; -----------------------------------------------------------------------
state_rawtext:
    cmp  al, '<'
    jne  tok_scan

    lea  r10, [rbx - 1]     ; r10 = pointer to '<'

    ; Expect '/'
    cmp  rbx, r12
    jae  tok_scan
    movzx ecx, byte [rbx]
    cmp  cl, '/'
    jne  tok_scan
    inc  rbx

    ; Match [rsp+8] (rawtext_name) against input, case-insensitive
    lea  rsi, [rsp + 8]
.name_loop:
    movzx eax, byte [rsi]
    test al, al
    jz   .name_matched
    cmp  rbx, r12
    jae  .rewind
    movzx edx, byte [rbx]
    or   dl, 0x20
    cmp  al, dl
    jne  .rewind
    inc  rbx
    inc  rsi
    jmp  .name_loop

.name_matched:
    ; Skip optional whitespace then require '>'
.ws_loop:
    cmp  rbx, r12
    jae  .rewind
    movzx eax, byte [rbx]
    IS_WS .skip_ws
    jmp  .check_gt
.skip_ws:
    inc  rbx
    jmp  .ws_loop

.check_gt:
    cmp  al, '>'
    jne  .rewind
    inc  rbx                ; consume '>'

    ; Emit TEXT [r15 .. r10) then END_TAG [r10 .. rbx)
    ; Use r11 to save rbx — no push/pop (EMIT_TOKEN must see unmodified rsp)
    mov  r11, rbx
    mov  rbx, r10           ; end of text = '<'
    EMIT_TOKEN TOK_HTML_TEXT

    mov  r15, r10           ; tstart = '<' of end tag
    mov  rbx, r11
    EMIT_TOKEN TOK_HTML_END_TAG

    mov  r9,  STATE_DATA
    mov  r15, rbx
    jmp  tok_scan

.rewind:
    ; Not a real end tag — treat '<' as part of rawtext content
    lea  rbx, [r10 + 1]
    jmp  tok_scan

; -----------------------------------------------------------------------
; STATE_SCRIPT — same as RAWTEXT for Milestone 1.1
; (No script escape states — <script> treated as opaque rawtext)
; -----------------------------------------------------------------------
state_script:
    jmp  state_rawtext
