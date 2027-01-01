#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <setjmp.h>
#include <tdos_rv.h>

static int g_failures = 0;

static void fail(const char *msg) {
    printf("STRESRV_FAIL: %s\n", msg);
    g_failures++;
}

static uint8_t pattern_byte(size_t idx) {
    return (uint8_t)((idx * 37U + 0x5AU) & 0xFFU);
}

static int test_args(int argc, char **argv) {
    if (argc < 3) {
        fail("argc < 3 (expected: STRESRV ALPHA 42)");
        return -1;
    }
    if (strcmp(argv[1], "ALPHA") != 0) {
        fail("argv[1] != ALPHA");
        return -1;
    }
    if (atoi(argv[2]) != 42) {
        fail("atoi(argv[2]) != 42");
        return -1;
    }
    printf("STRESRV [1/5] args PASS (argc=%d argv[1]=%s argv[2]=%d)\n",
           argc, argv[1], atoi(argv[2]));
    return 0;
}

static void test_file_and_dir_ops(void) {
    enum { FILE_LEN = 1500 }; /* 11 * 128 + 92: > 1 KB and non-multiple of 128 */
    static uint8_t wbuf[FILE_LEN];
    static uint8_t rbuf[FILE_LEN + 64];

    for (size_t i = 0; i < FILE_LEN; i++) {
        wbuf[i] = pattern_byte(i);
    }

    FILE *f = fopen("ST1.DAT", "wb");
    if (!f) {
        fail("fopen ST1.DAT wb failed");
        return;
    }
    /* Write in mixed chunk sizes (128B records + odd remainder) */
    size_t written = fwrite(wbuf, 1, 512, f);
    written += fwrite(wbuf + 512, 1, FILE_LEN - 512, f);
    if (written != FILE_LEN) {
        fail("fwrite ST1.DAT incomplete");
        fclose(f);
        return;
    }
    if (fclose(f) != 0) {
        fail("fclose ST1.DAT wb failed");
        return;
    }

    f = fopen("ST1.DAT", "rb");
    if (!f) {
        fail("fopen ST1.DAT rb failed");
        return;
    }
    if (fseek(f, 0L, SEEK_END) != 0 || ftell(f) != FILE_LEN) {
        fail("fseek/ftell SEEK_END != 1500");
        fclose(f);
        return;
    }
    if (fseek(f, 0L, SEEK_SET) != 0 || ftell(f) != 0L) {
        fail("fseek/ftell SEEK_SET != 0");
        fclose(f);
        return;
    }
    if (fseek(f, 300L, SEEK_SET) != 0 || fseek(f, 100L, SEEK_CUR) != 0 || ftell(f) != 400L) {
        fail("fseek SEEK_CUR != 400");
        fclose(f);
        return;
    }
    memset(rbuf, 0, sizeof(rbuf));
    if (fread(rbuf, 1, 200, f) != 200 || memcmp(rbuf, wbuf + 400, 200) != 0) {
        fail("fread after SEEK_CUR mismatch");
        fclose(f);
        return;
    }
    if (fseek(f, -150L, SEEK_END) != 0 || ftell(f) != (FILE_LEN - 150L)) {
        fail("fseek SEEK_END -150 failed");
        fclose(f);
        return;
    }
    memset(rbuf, 0, sizeof(rbuf));
    if (fread(rbuf, 1, 150, f) != 150 || memcmp(rbuf, wbuf + FILE_LEN - 150, 150) != 0) {
        fail("fread tail mismatch");
        fclose(f);
        return;
    }
    rewind(f);
    memset(rbuf, 0, sizeof(rbuf));
    if (fread(rbuf, 1, FILE_LEN, f) != FILE_LEN || memcmp(rbuf, wbuf, FILE_LEN) != 0) {
        fail("full fread mismatch");
        fclose(f);
        return;
    }
    if (fread(rbuf, 1, 16, f) != 0 || !feof(f)) {
        fail("EOF not detected after full read");
        fclose(f);
        return;
    }
    fclose(f);

    if (remove("ST1.DAT") != 0) {
        fail("remove ST1.DAT failed");
        return;
    }
    if (fopen("ST1.DAT", "rb") != NULL) {
        fail("ST1.DAT still exists after remove");
        return;
    }

    /* Directory operations: mkdir, chdir, getcwd, file inside subdir, chdir \, rmdir */
    if (mkdir("STDIR") != 0) {
        fail("mkdir STDIR failed");
        return;
    }
    if (chdir("STDIR") != 0) {
        fail("chdir STDIR failed");
        return;
    }
    char cwd[128];
    if (!getcwd(cwd, sizeof(cwd)) || strstr(cwd, "STDIR") == NULL) {
        fail("getcwd missing STDIR");
        (void)chdir("\\");
        return;
    }
    FILE *sub = fopen("SUB.DAT", "wb");
    if (!sub) {
        fail("fopen SUB.DAT inside STDIR failed");
        (void)chdir("\\");
        return;
    }
    if (fwrite(wbuf, 1, 256, sub) != 256 || fclose(sub) != 0) {
        fail("write/close SUB.DAT failed");
        (void)chdir("\\");
        return;
    }
    sub = fopen("SUB.DAT", "rb");
    if (!sub || fread(rbuf, 1, 256, sub) != 256 || memcmp(rbuf, wbuf, 256) != 0) {
        fail("read/verify SUB.DAT failed");
        if (sub) fclose(sub);
        (void)chdir("\\");
        return;
    }
    fclose(sub);
    if (remove("SUB.DAT") != 0) {
        fail("remove SUB.DAT failed");
        (void)chdir("\\");
        return;
    }
    if (chdir("\\") != 0) {
        fail("chdir \\ failed");
        return;
    }
    if (rmdir("STDIR") != 0) {
        fail("rmdir STDIR failed");
        return;
    }
    if (chdir("STDIR") == 0) {
        fail("STDIR still exists after rmdir");
        (void)chdir("\\");
        return;
    }

    printf("STRESRV [2/5] stdio/dir PASS\n");
}

static long file_size(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1L;
    long n = lseek(fd, 0, SEEK_END);
    (void)close(fd);
    return n;
}

static int make_file(const char *path, size_t len) {
    static const uint8_t data[300];
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC);
    if (fd < 0) return 0;
    int ok = write(fd, data, len) == (ssize_t)len;
    return close(fd) == 0 && ok;
}

/* Directories belong to user 0. Under another user number a path into one must not
   reach a file of that name in the user area. A: is a drive of tdfsd here. */
static void test_dirs_of_user_0(void) {
    char before[128], after[128];
    if (mkdir("/USDIR") != 0 || !make_file("/USDIR/U.DAT", 200U)) {
        fail("USDIR for user 0 failed");
        return;
    }
    (void)tdos_bdos(BDOS_F_USERNUM, 5U);
    if ((tdos_bdos(BDOS_F_USERNUM, 0xFFU) & 0xFFU) != 5U) {
        fail("no change to user 5");
    } else {
        if (!make_file("/U.DAT", 100U)) fail("user 5: no file in the root");
        if (!getcwd(before, sizeof(before))) fail("user 5: getcwd");
        if (open("/USDIR/U.DAT", O_RDONLY) >= 0) fail("user 5: opened a file below a directory");
        if (make_file("A:/USDIR/U.DAT", 10U)) fail("user 5: made a file below a directory");
        if (unlink("/USDIR/U.DAT") == 0) fail("user 5: deleted below a directory");
        if (rename("/USDIR/U.DAT", "/USDIR/V.DAT") == 0) fail("user 5: renamed below a directory");
        if (!getcwd(after, sizeof(after)) || strcmp(before, after) != 0) fail("user 5: directory changed");
        if (file_size("/U.DAT") != 100L || file_size("U.DAT") != 100L) fail("user 5: own file changed");
        if (unlink("/U.DAT") != 0) fail("user 5: own file not deleted");
    }
    (void)tdos_bdos(BDOS_F_USERNUM, 0U);
    if (file_size("/USDIR/U.DAT") != 200L) fail("file of user 0 changed");
    if (unlink("/USDIR/U.DAT") != 0 || rmdir("/USDIR") != 0) fail("USDIR not removed");
}

static void fill_block(uint8_t *p, size_t sz, uint8_t tag) {
    for (size_t i = 0; i < sz; i++) {
        p[i] = (uint8_t)((tag * 13U + i * 7U + 3U) & 0xFFU);
    }
}

static int check_block(const uint8_t *p, size_t sz, uint8_t tag) {
    for (size_t i = 0; i < sz; i++) {
        uint8_t exp = (uint8_t)((tag * 13U + i * 7U + 3U) & 0xFFU);
        if (p[i] != exp) return 0;
    }
    return 1;
}

static void test_malloc(void) {
    enum { N_SMALL = 32, BIG_SZ = 256U * 1024U };
    void *ptrs[N_SMALL + 1];
    size_t sizes[N_SMALL + 1];

    memset(ptrs, 0, sizeof(ptrs));

    for (size_t i = 0; i < N_SMALL; i++) {
        size_t sz = 16U + ((i * 257U) & 2047U);
        sizes[i] = sz;
        if ((i & 1U) == 0U) {
            ptrs[i] = malloc(sz);
        } else {
            ptrs[i] = calloc(1, sz);
            if (ptrs[i]) {
                const uint8_t *z = (const uint8_t *)ptrs[i];
                for (size_t k = 0; k < sz; k++) {
                    if (z[k] != 0) {
                        fail("calloc block not zeroed");
                        break;
                    }
                }
            }
        }
        if (!ptrs[i]) {
            fail("malloc/calloc small block failed");
            goto cleanup;
        }
        fill_block((uint8_t *)ptrs[i], sz, (uint8_t)(i + 1U));
    }

    sizes[N_SMALL] = BIG_SZ;
    ptrs[N_SMALL] = malloc(BIG_SZ);
    if (!ptrs[N_SMALL]) {
        fail("malloc 256 KB block failed");
        goto cleanup;
    }
    fill_block((uint8_t *)ptrs[N_SMALL], BIG_SZ, 0xA5U);

    /* Verify before realloc */
    for (size_t i = 0; i < N_SMALL; i++) {
        if (!check_block((const uint8_t *)ptrs[i], sizes[i], (uint8_t)(i + 1U))) {
            fail("heap integrity check before realloc failed");
            goto cleanup;
        }
    }
    if (!check_block((const uint8_t *)ptrs[N_SMALL], BIG_SZ, 0xA5U)) {
        fail("256 KB block integrity check failed");
        goto cleanup;
    }

    /* Grow even blocks, shrink odd blocks */
    for (size_t i = 0; i < N_SMALL; i++) {
        size_t old_sz = sizes[i];
        size_t new_sz = ((i & 1U) == 0U) ? (old_sz + 192U) : (old_sz / 2U);
        if (new_sz < 8U) new_sz = 8U;
        void *np = realloc(ptrs[i], new_sz);
        if (!np) {
            fail("realloc failed");
            goto cleanup;
        }
        ptrs[i] = np;
        size_t keep = (old_sz < new_sz) ? old_sz : new_sz;
        if (!check_block((const uint8_t *)ptrs[i], keep, (uint8_t)(i + 1U))) {
            fail("realloc did not preserve prefix bytes");
            goto cleanup;
        }
        sizes[i] = new_sz;
        fill_block((uint8_t *)ptrs[i], new_sz, (uint8_t)(i + 33U));
    }

    for (size_t i = 0; i < N_SMALL; i++) {
        if (!check_block((const uint8_t *)ptrs[i], sizes[i], (uint8_t)(i + 33U))) {
            fail("heap integrity check after realloc failed");
            goto cleanup;
        }
    }
    if (!check_block((const uint8_t *)ptrs[N_SMALL], BIG_SZ, 0xA5U)) {
        fail("256 KB block corrupted during realloc");
        goto cleanup;
    }

    /* Free all and re-allocate to verify coalescing and reuse */
    for (size_t i = 0; i <= N_SMALL; i++) {
        free(ptrs[i]);
        ptrs[i] = NULL;
    }

    void *big2 = malloc(BIG_SZ);
    if (!big2) {
        fail("heap reuse 256 KB allocation failed");
        goto cleanup;
    }
    fill_block((uint8_t *)big2, BIG_SZ, 0x5AU);
    if (!check_block((const uint8_t *)big2, BIG_SZ, 0x5AU)) {
        fail("heap reuse 256 KB verify failed");
    }
    free(big2);

    printf("STRESRV [3/5] malloc/calloc/realloc/free PASS\n");
    return;

cleanup:
    for (size_t i = 0; i <= N_SMALL; i++) {
        if (ptrs[i]) free(ptrs[i]);
    }
}

static volatile long   g_sj_i0 = 0x12345678L;
static volatile long   g_sj_i1 = -98765432L;
static volatile long   g_sj_i2 = 0x2468ACE0L;
static volatile long   g_sj_i3 = 0x13579BDFL;
static volatile long   g_sj_i4 = 0x0F1E2D3CL;
static volatile double g_sj_d0 = 3.14159265358979;
static volatile double g_sj_d1 = -2.71828182845904;
static volatile double g_sj_d2 = 1.41421356237309;

__attribute__((noinline))
static void clobber_and_longjmp(jmp_buf env, int val) {
#if defined(__riscv)
    /* Clobber callee-saved integer & FP registers before jumping */
    double d0 = 999.125, d1 = -42.5, d2 = 12345.0;
    __asm__ volatile (
        "li s1, 0x1111\n"
        "li s2, 0x2222\n"
        "li s3, 0x3333\n"
        "li s4, 0x4444\n"
        "li s5, 0x5555\n"
        "li s6, 0x6666\n"
        "li s7, 0x7777\n"
        "li s8, 0x888\n"
        "li s9, 0x999\n"
        "li s10, 0xAAA\n"
        "li s11, 0xBBB\n"
        "fmv.d fs0, %0\n"
        "fmv.d fs1, %1\n"
        "fmv.d fs2, %2\n"
        "fmv.d fs3, %0\n"
        "fmv.d fs4, %1\n"
        "fmv.d fs5, %2\n"
        "fmv.d fs6, %0\n"
        "fmv.d fs7, %1\n"
        "fmv.d fs8, %2\n"
        "fmv.d fs9, %0\n"
        "fmv.d fs10, %1\n"
        "fmv.d fs11, %2\n"
        :
        : "f"(d0), "f"(d1), "f"(d2)
        : "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
          "fs0", "fs1", "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10", "fs11",
          "memory"
    );
#elif defined(__x86_64__)
    /* Clobber callee-saved integer registers (System V x86-64 has no callee-saved XMM regs) */
    __asm__ volatile (
        "movq $0x1111, %%rbx\n"
        "movq $0x2222, %%r12\n"
        "movq $0x3333, %%r13\n"
        "movq $0x4444, %%r14\n"
        "movq $0x5555, %%r15\n"
        :
        :
        : "rbx", "r12", "r13", "r14", "r15", "memory"
    );
#else
#error "Unsupported architecture for clobber_and_longjmp"
#endif
    longjmp(env, val);
}

__attribute__((noinline))
static void test_setjmp(void) {
    jmp_buf env;
    long i0 = g_sj_i0;
    long i1 = g_sj_i1;
    long i2 = g_sj_i2;
    long i3 = g_sj_i3;
    long i4 = g_sj_i4;
    double d0 = g_sj_d0;
    double d1 = g_sj_d1;
    double d2 = g_sj_d2;

#if defined(__riscv)
    __asm__ volatile ("" : "+r"(i0), "+r"(i1), "+r"(i2), "+r"(i3), "+r"(i4),
                           "+f"(d0), "+f"(d1), "+f"(d2));
#else
    __asm__ volatile ("" : "+r"(i0), "+r"(i1), "+r"(i2), "+r"(i3), "+r"(i4));
#endif

    int rc = setjmp(env);
    if (rc == 0) {
        clobber_and_longjmp(env, 7);
        fail("longjmp(7) returned to caller");
        return;
    }

#if defined(__riscv)
    __asm__ volatile ("" : "+r"(i0), "+r"(i1), "+r"(i2), "+r"(i3), "+r"(i4),
                           "+f"(d0), "+f"(d1), "+f"(d2));
#else
    __asm__ volatile ("" : "+r"(i0), "+r"(i1), "+r"(i2), "+r"(i3), "+r"(i4));
#endif

    if (rc != 7) {
        fail("setjmp returned unexpected value != 7");
        return;
    }
    if (i0 != g_sj_i0 || i1 != g_sj_i1 || i2 != g_sj_i2 || i3 != g_sj_i3 || i4 != g_sj_i4) {
        fail("longjmp failed to restore integer callee-saved state");
        return;
    }
    if (d0 != g_sj_d0 || d1 != g_sj_d1 || d2 != g_sj_d2) {
        fail("longjmp failed to restore double callee-saved state");
        return;
    }

    /* Verify longjmp(env, 0) maps to 1 */
    jmp_buf env0;
    int rc0 = setjmp(env0);
    if (rc0 == 0) {
        longjmp(env0, 0);
        fail("longjmp(0) returned to caller");
        return;
    }
    if (rc0 != 1) {
        fail("longjmp(0) did not map to 1");
        return;
    }

    printf("STRESRV [4/5] setjmp/longjmp (int + double) PASS\n");
}

static void test_t41_fatdir(void) {
    uint8_t cur_drv = (uint8_t)(tdos_bdos(BDOS_DRV_GET, 0U) & 0xFFU);
    uint8_t uf_buf[128];

    memset(uf_buf, 0, sizeof(uf_buf));
    memcpy(uf_buf, "FATDIR  ", 8);

    tdos_usrfn_t req;
    memset(&req, 0, sizeof(req));
    req.route_ch = TDOS_ROUTE_DRV(cur_drv);
    req.func_bl = 0U;
    req.dx = cur_drv;
    req.buf_ptr = (uintptr_t)uf_buf;

    uintptr_t rc = tdos_bdos(TDOS_USER_FUNC, (uintptr_t)&req);
    if (rc == 0U || rc == 0xFFU || rc == 0xFFFFU) {
        fail("T-41 FATDIR lookup failed");
        return;
    }
    uint8_t base = (uint8_t)(rc & 0xFFU);

    memset(uf_buf, 0, sizeof(uf_buf));
    memset(&req, 0, sizeof(req));
    req.route_ch = TDOS_ROUTE_DRV(cur_drv);
    req.func_bl = (uint8_t)(base + 1U); /* FATDIR GETCWD */
    req.dx = cur_drv;
    req.buf_ptr = (uintptr_t)uf_buf;

    rc = tdos_bdos(TDOS_USER_FUNC, (uintptr_t)&req);
    if (rc != 0U || uf_buf[0] != '\\') {
        fail("T-41 FATDIR GETCWD failed");
        return;
    }

    /* Also exercise TDOS_NODE_INFO & TDOS_ALLOC_INFO */
    tdos_node_info_t ni;
    memset(&ni, 0, sizeof(ni));
    if (tdos_bdos(TDOS_NODE_INFO, (uintptr_t)&ni) != 0U || ni.version != 0x14U) {
        fail("TDOS_NODE_INFO failed");
        return;
    }

    tdos_alloc_info_t ai;
    memset(&ai, 0, sizeof(ai));
    ai.drv = 0xFFU;
    if (tdos_bdos(TDOS_ALLOC_INFO, (uintptr_t)&ai) != 0U || ai.total_blks == 0U) {
        fail("TDOS_ALLOC_INFO failed");
        return;
    }

    printf("STRESRV [5/5] T-41 FATDIR PASS (base=%u cwd=%s unit=0x%04x)\n",
           (unsigned int)base, (const char *)uf_buf, (unsigned int)ni.unit);
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "FAULT") == 0) {
        printf("STRESRV_FAULT_START\n");
        fflush(stdout);
        volatile uint32_t *nullp = (volatile uint32_t *)0;
        volatile uint32_t val = *nullp;
        (void)val;
        printf("STRESRV_FAIL: NULL read did not fault!\n");
        return 1;
    }

    if (test_args(argc, argv) == 0) {
        test_file_and_dir_ops();
        test_dirs_of_user_0();
        test_malloc();
        test_setjmp();
        test_t41_fatdir();
    }

    if (g_failures == 0) {
        printf("STRESRV_PASS\n");
        return 0;
    }
    printf("STRESRV_FAIL (%d failures)\n", g_failures);
    return 1;
}
