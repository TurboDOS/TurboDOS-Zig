/* sys.h for TurboDOS-Zig (RV64, RV32, x86-64): the functions are in crt.c */
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned u32;
typedef __UINTPTR_TYPE__ uptr;
#define REC ((u8 *)0x1080)
u8 bdos(u16 fn, uptr arg);
u8 usrfn(u16 fn, u16 d);
u8 localfn(u16 bx);
u8 alloc(void);
u8 priv(void);
u8 ready(void);
u8 clock(void);
void tick(void);
extern u8 __bss_end[];
#define HEAP __bss_end
#define HEAPEND heapend()
u8 *heapend(void);
void *memcpy(void *, const void *, __SIZE_TYPE__);
void *memset(void *, int, __SIZE_TYPE__);
