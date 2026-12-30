#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <tdos_rv.h>
#include "libc_int.h"

int errno = 0;

void (*__libc_atexit_stdio)(void) = NULL;
void (*__libc_atexit_io)(void) = NULL;

#define MAX_ARGV 32
static char  g_cmdline[128];
static char *g_argv[MAX_ARGV + 1];

extern int main(int argc, char **argv);

void __libc_start(void) {
    /* Base Page + 0x80 (0x1080) holds command tail length + bytes */
    uintptr_t bp_addr = (uintptr_t)TDOS_DEFAULT_DMA;
    __asm__ volatile ("" : "+r"(bp_addr));
    const volatile uint8_t *bp = (const volatile uint8_t *)bp_addr;
    uint32_t tlen = bp[0];
    if (tlen > 127U) tlen = 127U;
    for (uint32_t i = 0; i < tlen; i++) {
        g_cmdline[i] = (char)bp[1U + i];
    }
    g_cmdline[tlen] = '\0';

    int argc = 0;
    g_argv[argc++] = (char *)"PROG";
    char *p = g_cmdline;
    while (*p && argc < MAX_ARGV) {
        while (*p == ' ' || *p == '\t') p++;
        if (!*p) break;
        if (*p == '"') {
            p++;
            g_argv[argc++] = p;
            while (*p && *p != '"') p++;
            if (*p == '"') *p++ = '\0';
        } else {
            g_argv[argc++] = p;
            while (*p && *p != ' ' && *p != '\t') p++;
            if (*p) *p++ = '\0';
        }
    }
    g_argv[argc] = NULL;

    __libc_stdio_init();

    int rc = main(argc, g_argv);
    exit(rc);
}

void _exit(int status) {
    uintptr_t code = (uintptr_t)(unsigned int)status & 0xFFFFU;
    /* BDOS 108 treats 0xFFFF as "get return code", so map it to 0xFF. */
    if (code == 0xFFFFU) code = 0xFFU;
    (void)tdos_bdos(BDOS_P_CODE, code);
    (void)tdos_bdos(BDOS_EXIT, 0U);
    for (;;) {}
}

void exit(int status) {
    if (__libc_atexit_stdio) __libc_atexit_stdio();
    if (__libc_atexit_io) __libc_atexit_io();
    _exit(status);
}

void abort(void) {
    _exit(134);
}
