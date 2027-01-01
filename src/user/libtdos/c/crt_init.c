#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <tdos_rv.h>
#include "libc_int.h"

int errno = 0;

void (*__libc_atexit_stdio)(void) = NULL;
void (*__libc_atexit_io)(void) = NULL;

#define MAX_ARGV 513 /* more than a line can have */
static char  g_cmdline[1024];
static char *g_argv[MAX_ARGV + 1];

extern int main(int argc, char **argv);

void __libc_start(void) {
    uintptr_t long_addr = (uintptr_t)TDOS_LONG_TAIL;
    uintptr_t bp_addr = (uintptr_t)TDOS_DEFAULT_DMA;
    __asm__ volatile ("" : "+r"(long_addr), "+r"(bp_addr));
    const volatile uint8_t *text = (const volatile uint8_t *)long_addr;
    uint32_t tlen = text[0] | (uint32_t)text[1] << 8;
    text += 2;
    if (tlen == 0U) { /* also in a kernel from before there was this field */
        text = (const volatile uint8_t *)bp_addr;
        tlen = text[0] & 127U;
        text++;
    }
    if (tlen >= sizeof(g_cmdline)) tlen = sizeof(g_cmdline) - 1U;
    for (uint32_t i = 0; i < tlen; i++) {
        g_cmdline[i] = (char)text[i];
    }
    g_cmdline[tlen] = '\0';

    int argc = 0;
    g_argv[argc++] = (char *)"PROG";
    char *p = g_cmdline;
    while (argc < MAX_ARGV) {
        while (*p == ' ' || *p == '\t') p++;
        if (!*p) break;
        /* Blanks between quotes are part of the argument, also in the middle: B:"My file" */
        char *to = p;
        g_argv[argc++] = to;
        int quoted = 0;
        for (; *p && (quoted || (*p != ' ' && *p != '\t')); p++) {
            if (*p == '"') quoted = !quoted;
            else *to++ = *p;
        }
        if (*p) p++;
        *to = '\0';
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
