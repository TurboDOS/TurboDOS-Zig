#ifndef TDOS_RV_H
#define TDOS_RV_H

#include <stdint.h>
#include <stddef.h>

/* Base Page addresses */
#define TDOS_BASE_PAGE    0x00001000U
#define TDOS_DEFAULT_DMA  0x00001080U
/* The whole command line after the command: its length (16 bits), and up to 1,023 characters */
#define TDOS_LONG_TAIL    0x00001100U

/* Standard CP/M / MP/M / TurboDOS BDOS function numbers (ECALL a7) */
#define BDOS_EXIT         0
#define BDOS_C_READ       1
#define BDOS_C_WRITE      2
#define BDOS_C_RAWIO      6
#define BDOS_C_WRITESTR   9
#define BDOS_C_READSTR    10
#define BDOS_C_STAT       11
#define BDOS_S_BDOSVER    12
#define BDOS_DRV_ALLRESET 13
#define BDOS_DRV_SET      14
#define BDOS_F_OPEN       15
#define BDOS_F_CLOSE      16
#define BDOS_F_SFIRST     17
#define BDOS_F_SNEXT      18
#define BDOS_F_DELETE     19
#define BDOS_F_READ       20
#define BDOS_F_WRITE      21
#define BDOS_F_MAKE       22
#define BDOS_F_RENAME     23
#define BDOS_DRV_LOGINVEC 24
#define BDOS_DRV_GET      25
#define BDOS_F_DMAOFF     26
#define BDOS_F_ATTRIB     30
#define BDOS_F_USERNUM    32
#define BDOS_F_READRAND   33
#define BDOS_F_WRITERAND  34
#define BDOS_F_SIZE       35
#define BDOS_F_RANDREC    36
#define BDOS_F_WRITEZF    40
#define BDOS_F_LOCK       42
#define BDOS_F_UNLOCK     43
#define BDOS_DRV_SPACE    46
#define BDOS_T_SET        104
#define BDOS_T_GET        105
#define BDOS_P_CODE       108
#define BDOS_C_DELIM      110
#define BDOS_P_DELAY      141
#define BDOS_P_DISPATCH   142
#define BDOS_S_OSVER      163

/* TurboDOS extended syscalls (ECALL a7 = 230..241) */
#define TDOS_NODE_INFO    230
#define TDOS_ALLOC_INFO   231
#define TDOS_CHDIR        232
#define TDOS_GETCWD       233
#define TDOS_MKDIR        234
#define TDOS_RMDIR        235
#define TDOS_OPEN_LEN     236
#define TDOS_MAKE_LEN     237
#define TDOS_SET_LEN      238
#define TDOS_GET_LEN      239
#define TDOS_LOCK_RANGE   240
#define TDOS_USER_FUNC    241

/* Files and directories by path: docs/TURBODOS_ZIG_FILES.md */
#define TDOS_FILE_OPEN    256
#define TDOS_FILE_READ    257
#define TDOS_FILE_WRITE   258
#define TDOS_FILE_SEEK    259
#define TDOS_FILE_CLOSE   260
#define TDOS_FILE_CONTROL 261
/* Operations of TDOS_FILE_CONTROL */
#define TDOS_FC_TEST      0
#define TDOS_FC_DELETE    4
#define TDOS_FC_RENAME    5
#define TDOS_FC_MKDIR     6
#define TDOS_FC_RMDIR     7
#define TDOS_FC_CHDIR     11
#define TDOS_FC_GETCWD    12
/* With the sharing vector of TDOS_FILE_OPEN */
#define TDOS_FO_READ      0x001
#define TDOS_FO_WRITE     0x004
#define TDOS_FO_DENY_WR   0x040
#define TDOS_FO_CREATE    0x200
#define TDOS_FO_NEW       0x400
#define TDOS_FO_EMPTY     0x800

/* T-41 to CONCTL, from the base on: docs/TURBODOS_ZIG_REDIRECTION.md */
#define TDOS_CONCTL_STATUS     0
#define TDOS_CONCTL_WRITE      4
#define TDOS_CONCTL_KEY        5
#define TDOS_CONCTL_REDIRECTED 11   /* byte in the status with these: */
#define TDOS_REDIRECTED_INPUT  1
#define TDOS_REDIRECTED_OUTPUT 2
#define TDOS_INPUT_ENDED       4

/* T-41 routing byte (tdos_usrfn_t.route_ch) */
#define TDOS_ROUTE_LOCAL  0x00
#define TDOS_ROUTE_DRV(d) ((uint8_t)(0x10U | ((d) & 0x0FU)))
#define TDOS_ROUTE_PTR(p) ((uint8_t)(0x20U | ((p) & 0x0FU)))
#define TDOS_ROUTE_QUE(q) ((uint8_t)(0x30U | ((q) & 0x0FU)))
#define TDOS_ROUTE_NODE   0xFE
#define TDOS_ROUTE_SERVER 0xFF

/* Exact layouts matching src/kernel/osntry.zig */
typedef struct {
    uint16_t days;       /* +0: CP/M days since 1977-12-31 (1 = 1978-01-01) */
    uint8_t  hour;       /* +2: hours 0..23 */
    uint8_t  min;        /* +3: minutes 0..59 */
    uint8_t  sec;        /* +4: seconds 0..59 */
} __attribute__((packed)) tdos_time_t;

typedef struct {
    uint16_t origin;     /* +0 */
    uint16_t unit;       /* +2 */
    uint8_t  version;    /* +4 */
    uint8_t  priv;       /* +5 */
    uint8_t  logged_on;  /* +6: 1 = somebody is, in this session */
    uint8_t  rsvd;       /* +7 */
} tdos_node_info_t;

typedef struct {
    uint8_t  drv;        /* +0 */
    uint8_t  blksiz;     /* +1 */
    uint8_t  dirblks;    /* +2 */
    uint8_t  rsvd;       /* +3 */
    uint16_t total_blks; /* +4 */
    uint16_t free_blks;  /* +6 */
} tdos_alloc_info_t;

typedef struct {
    uint8_t  drv;        /* +0: in: 0=default, 1..16=A..P; out: 1..16=A..P */
    uint8_t  rsvd[3];    /* +1..3 */
    char     path[124];  /* +4: NUL-terminated path */
} tdos_cwd_t;

typedef struct {
    uint8_t   route_ch;  /* +0 */
    uint8_t   func_bl;   /* +1 */
    uint8_t   arg_bh;    /* +2 */
    uint8_t   rsvd;      /* +3 */
    uint16_t  dx;        /* +4 */
    uint16_t  ax_out;    /* +6 */
    uint16_t  bx_out;    /* +8 */
    uint16_t  cx_out;    /* +10 */
    uint16_t  dx_out;    /* +12 */
    uint16_t  rsvd2;     /* +14 */
    uintptr_t buf_ptr;   /* +16: user pointer to 128-byte in/out buffer (0 = none) */
} tdos_usrfn_t;

typedef struct {
    uint64_t address;    /* +0: of the text */
    uint16_t len;        /* +8 */
    uint8_t  user;       /* +10: 0xFF = the current one */
    uint8_t  rsvd[5];    /* +11 */
} tdos_path_t;

_Static_assert(sizeof(tdos_path_t) == 16, "tdos_path_t must be 16 bytes");
_Static_assert(sizeof(tdos_time_t) == 5, "tdos_time_t must be 5 bytes");
_Static_assert(sizeof(tdos_node_info_t) == 8, "tdos_node_info_t must be 8 bytes");
_Static_assert(sizeof(tdos_alloc_info_t) == 8, "tdos_alloc_info_t must be 8 bytes");
_Static_assert(sizeof(tdos_cwd_t) == 128, "tdos_cwd_t must be 128 bytes");
_Static_assert(offsetof(tdos_usrfn_t, buf_ptr) == 16, "tdos_usrfn_t.buf_ptr must be at +16");

static inline uintptr_t tdos_ecall(uintptr_t func, uintptr_t a0, uintptr_t a1, uintptr_t a2) {
#if defined(__x86_64__)
    uintptr_t ret;
    __asm__ volatile ("int $0x30"
                      : "=a"(ret)
                      : "a"(func), "D"(a0), "S"(a1), "d"(a2)
                      : "memory");
    return ret;
#elif defined(__riscv)
    register uintptr_t x10 __asm__("a0") = a0;
    register uintptr_t x11 __asm__("a1") = a1;
    register uintptr_t x12 __asm__("a2") = a2;
    register uintptr_t x17 __asm__("a7") = func;
    __asm__ volatile ("ecall"
                      : "+r"(x10)
                      : "r"(x11), "r"(x12), "r"(x17)
                      : "memory");
    return x10;
#else
#error "Unsupported architecture for tdos_ecall"
#endif
}

static inline uintptr_t tdos_bdos(uintptr_t func, uintptr_t arg) {
    return tdos_ecall(func, arg, 0, 0);
}

#endif /* TDOS_RV_H */
