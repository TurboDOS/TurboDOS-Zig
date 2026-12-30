#ifndef _SETJMP_H
#define _SETJMP_H

#include <stdint.h>

#if defined(__x86_64__)
/* 8 x 8B: rbx, rbp, r12, r13, r14, r15, rsp, rip */
typedef uint64_t jmp_buf[8];
#elif __riscv_xlen == 64
/* 14 x 8B integer regs (ra, sp, s0..s11) + 12 x 8B FP regs (fs0..fs11) */
typedef uint64_t jmp_buf[26];
#else
/* 14 x 4B integer regs (56B) + 12 x 8B FP regs (96B) = 152B */
typedef uint64_t jmp_buf[19];
#endif

int  setjmp(jmp_buf env);
void longjmp(jmp_buf env, int val) __attribute__((noreturn));

#endif /* _SETJMP_H */
