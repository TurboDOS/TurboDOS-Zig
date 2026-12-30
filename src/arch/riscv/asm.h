#ifndef TURBODOS_RISCV_ASM_H
#define TURBODOS_RISCV_ASM_H

#if __riscv_xlen == 64
#define REG_L ld
#define REG_S sd
#define REGBYTES 8
#elif __riscv_xlen == 32
#define REG_L lw
#define REG_S sw
#define REGBYTES 4
#else
#error "Unsupported __riscv_xlen (expected 32 or 64)"
#endif

#endif /* TURBODOS_RISCV_ASM_H */
