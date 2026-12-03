# DeadlineShare-NPU 펌웨어
#   make mb    MicroBlaze ELF (build/fw.elf)
#   make sil   Linux 빌드, pty UART와 NPU C 모델 사용 (build/fw_sil)
#   make test  요청 큐와 정책 단위 시험
# MBFLAGS는 hardware/vivado/bd_system.tcl의 MicroBlaze 설정과 맞춘다
MBGCC ?= /tools/Xilinx/2026.1/gnu/microblaze/lin/bin/mb-gcc
MBSIZE ?= /tools/Xilinx/2026.1/gnu/microblaze/lin/bin/mb-size
MBFLAGS = -mcpu=v11.0 -mlittle-endian -mxl-barrel-shift -mxl-pattern-compare \
          -mno-xl-soft-mul -mno-xl-soft-div -O2 -ffreestanding -Wall -Wextra -Isrc
SRC = src/main.c src/link.c src/crc32.c src/sched.c src/npu.c
HDR = $(wildcard src/*.h)

all: mb sil

mb: build/fw.elf
build/fw.elf: $(SRC) $(HDR) mb/hal_mb.c mb/crt0.S mb/libc_min.c mb/lscript.ld
	@mkdir -p build
	$(MBGCC) $(MBFLAGS) -nostdlib -nostartfiles -Wl,-T,mb/lscript.ld -Wl,--no-relax \
	  -Wl,-Map,build/fw.map -o $@ mb/crt0.S $(SRC) mb/hal_mb.c mb/libc_min.c -lgcc
	$(MBSIZE) $@

sil: build/fw_sil
build/fw_sil: $(SRC) $(HDR) sil/hal_sil.c sil/npu_model.c
	@mkdir -p build
	gcc -O2 -march=native -Wall -Wextra -Isrc -DSIL -pthread -o $@ $(SRC) sil/hal_sil.c sil/npu_model.c

test: build/test_sched
	./build/test_sched
build/test_sched: tests/test_sched.c src/sched.c src/sched.h src/hal.h src/board.h
	@mkdir -p build
	gcc -O2 -Wall -Isrc -o $@ tests/test_sched.c src/sched.c

.PHONY: all mb sil test
