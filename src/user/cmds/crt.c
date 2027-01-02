/* Start and system calls for the commands that are one C source for all TurboDOS systems. They need no
   C library: see README.md. */
#include "sys.h"
#include "tdos_rv.h"
extern u8 drv, usr_dh, hour, minute;
extern u16 free, blocks, days;
int main(void);

__attribute__((section(".text.init"), used, noreturn)) void _start(void)
{
#ifdef __x86_64__
    __asm__ volatile ("andq $-16, %rsp");
#endif
#ifndef LONGDIR
    /* These commands see 127 characters, as on the other systems. */
    if (*(volatile u16 *)TDOS_LONG_TAIL > 125) {
        tdos_bdos(BDOS_C_WRITESTR, (uintptr_t)"Command line too long\r\n$");
        tdos_bdos(BDOS_P_CODE, 1);
    } else
#endif
        tdos_bdos(BDOS_P_CODE, main());
    for (;;) tdos_bdos(BDOS_EXIT, 0);
}
u8 bdos(u16 fn, uptr arg) { return tdos_bdos(fn, arg); }
u8 usrfn(u16 fn, u16 d)
{
    static tdos_usrfn_t f;
    f.route_ch = TDOS_ROUTE_DRV(drv);
    f.func_bl = fn;
    f.dx = d << 8 | drv;
    f.buf_ptr = (uintptr_t)REC;
    if ((u16)tdos_ecall(TDOS_USER_FUNC, (uintptr_t)&f, 0, 0) == 0xFFFF) return 0xFF;
    usr_dh = f.dx_out >> 8;
    return f.ax_out;
}
u8 localfn(u16 bx)
{
    static tdos_usrfn_t f;
    f.route_ch = TDOS_ROUTE_LOCAL;
    f.func_bl = bx;
    f.arg_bh = bx >> 8;
    f.buf_ptr = (uintptr_t)REC;
    if ((u16)tdos_ecall(TDOS_USER_FUNC, (uintptr_t)&f, 0, 0) == 0xFFFF) return 0xFF;
    return f.ax_out;
}
u8 alloc(void)
{
    static tdos_alloc_info_t a;
    a.drv = drv;
    u16 r = tdos_ecall(TDOS_ALLOC_INFO, (uintptr_t)&a, 0, 0);
    if (r) return r;                    /* 0xFFFF or 0xFFFE */
    free = a.free_blks;
    blocks = a.total_blks;
    return a.blksiz;
}
/* no T-function 21 for programs yet: a drive that the other machine does not have looks empty */
u8 ready(void) { return alloc() < 0xFE; }
u8 priv(void)
{
    static tdos_node_info_t n;
    return tdos_ecall(TDOS_NODE_INFO, (uintptr_t)&n, 0, 0) == 0 && n.priv;
}
u8 clock(void)
{
    static tdos_time_t t;
    if ((u16)tdos_bdos(BDOS_T_GET, (uintptr_t)&t) == 0xFFFF) return 1;
    days = t.days + 10958;              /* counted from 31 December 1977, not 1947 */
    hour = t.hour;
    minute = t.min;
    return 0;
}
void tick(void) { tdos_bdos(BDOS_P_DELAY, 1); }
/* Up to 1.5 MB, less 64 KB for the stack */
u8 *heapend(void)
{
    u8 *end = (u8 *)__builtin_frame_address(0) - 0x10000, *most = HEAP + 0x180000;
    return end < most ? end : most;
}
void *memcpy(void *to, const void *from, __SIZE_TYPE__ n)
{
    u8 *t = to; const u8 *f = from;
    while (n--) *t++ = *f++;
    return to;
}
void *memset(void *to, int c, __SIZE_TYPE__ n)
{
    u8 *t = to;
    while (n--) *t++ = c;
    return to;
}
