NASM     = nasm
CC       = gcc
AR       = ar

NASM_DBG = -f elf64 -g -F dwarf -DDEBUG -I include/ -I asm-base/include/
NASM_REL = -f elf64 -O3 -I include/ -I asm-base/include/
CFLAGS   = -O2 -g -Wall -Wextra -I include/

SRC_ASM  = $(wildcard src/*.asm)
OBJ      = $(SRC_ASM:.asm=.o)

.PHONY: all debug release test bench mca corpus clean

all: debug

# --- build ---

debug: NASM_FLAGS = $(NASM_DBG)
debug: libtok.a

release: NASM_FLAGS = $(NASM_REL)
release: libtok.a

%.o: %.asm
	$(NASM) $(NASM_FLAGS) -o $@ $<

libtok.a: $(OBJ)
	$(AR) rcs $@ $^

# --- test ---

test: debug
	$(CC) $(CFLAGS) -o run_tests tests/test_main.c libtok.a
	valgrind --leak-check=full --error-exitcode=1 --quiet ./run_tests

# --- bench ---

bench: release
	$(CC) $(CFLAGS) -O2 -o bench tests/bench.c libtok.a
	./bench

# --- llvm-mca ---
# Usage: make mca SRC=src/html_tok.asm [FN=function_name] [CPU=znver2]
CPU ?= znver2
mca: NASM_FLAGS = $(NASM_REL)
mca: $(SRC:.asm=.o)
	@obj=$(SRC:.asm=.o); \
	if [ -n "$(FN)" ]; then \
		llvm-objdump -d --no-show-raw-insn $$obj \
		| awk '/^[[:xdigit:]]+ <$(FN)>:/{p=1;next} p && /^[[:space:]]*$$/{exit} p' \
		| sed 's/^[[:space:]]*[0-9a-f]*:[[:space:]]*//' \
		| llvm-mca -march=x86-64 -mcpu=$(CPU) -timeline; \
	else \
		llvm-objdump -d --no-show-raw-insn $$obj \
		| grep '^\s' \
		| sed 's/^[[:space:]]*[0-9a-f]*:[[:space:]]*//' \
		| llvm-mca -march=x86-64 -mcpu=$(CPU) -timeline; \
	fi

# --- corpus ---

corpus:
	@mkdir -p tests/corpus
	curl -s -L -o tests/corpus/wikipedia.html \
		"https://en.wikipedia.org/wiki/HTML"
	curl -s -L -o tests/corpus/mdn.html \
		"https://developer.mozilla.org/en-US/docs/Web/HTML"
	curl -s -L -o tests/corpus/whatwg.html \
		"https://html.spec.whatwg.org/"
	@echo "corpus downloaded to tests/corpus/"

# --- clean ---

clean:
	rm -f $(OBJ) libtok.a run_tests bench
