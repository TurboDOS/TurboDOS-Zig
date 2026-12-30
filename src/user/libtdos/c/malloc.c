#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>

#define HEAP_STACK_GUARD (64UL * 1024UL)

extern unsigned char __bss_end[];

typedef struct block_hdr {
    size_t size;
    size_t free;
    struct block_hdr *next;
    struct block_hdr *prev;
} block_hdr_t;

_Static_assert((sizeof(block_hdr_t) & 15U) == 0U, "block_hdr_t must stay 16-byte aligned");

static block_hdr_t *g_heap_head = NULL;
static uintptr_t    g_heap_start = 0;
static uintptr_t    g_heap_limit = 0;

static inline uintptr_t current_sp(void) {
    uintptr_t sp;
#if defined(__x86_64__)
    __asm__ volatile ("movq %%rsp, %0" : "=r"(sp));
#elif defined(__riscv)
    __asm__ volatile ("mv %0, sp" : "=r"(sp));
#else
#error "Unsupported architecture for current_sp"
#endif
    return sp;
}

static uintptr_t safe_stack_limit(void) {
    uintptr_t sp = current_sp();
    if (sp <= HEAP_STACK_GUARD) return 0U;
    return (sp - HEAP_STACK_GUARD) & ~(uintptr_t)15U;
}

static void heap_init(void) {
    uintptr_t start = ((uintptr_t)__bss_end + 15U) & ~(uintptr_t)15U;
    uintptr_t limit = safe_stack_limit();
    g_heap_start = start;
    g_heap_limit = limit;
    if (limit > start && (limit - start) >= sizeof(block_hdr_t) + 16U) {
        block_hdr_t *b = (block_hdr_t *)start;
        b->size = (size_t)(limit - start - sizeof(block_hdr_t));
        b->free = 1U;
        b->next = NULL;
        b->prev = NULL;
        g_heap_head = b;
    }
}

static void split_block(block_hdr_t *b, size_t req) {
    if (b->size >= req + sizeof(block_hdr_t) + 16U) {
        block_hdr_t *nb = (block_hdr_t *)((uint8_t *)(b + 1) + req);
        nb->size = b->size - req - sizeof(block_hdr_t);
        nb->free = 1U;
        nb->prev = b;
        nb->next = b->next;
        if (b->next) {
            b->next->prev = nb;
        }
        b->next = nb;
        b->size = req;
    }
}

static block_hdr_t *coalesce(block_hdr_t *b) {
    if (b->next && b->next->free) {
        block_hdr_t *nx = b->next;
        b->size += sizeof(block_hdr_t) + nx->size;
        b->next = nx->next;
        if (b->next) {
            b->next->prev = b;
        }
    }
    if (b->prev && b->prev->free) {
        block_hdr_t *pr = b->prev;
        pr->size += sizeof(block_hdr_t) + b->size;
        pr->next = b->next;
        if (b->next) {
            b->next->prev = pr;
        }
        b = pr;
    }
    return b;
}

void *malloc(size_t size) {
    if (!g_heap_head && g_heap_start == 0U) {
        heap_init();
    }
    if (!g_heap_head) {
        errno = ENOMEM;
        return NULL;
    }
    if (size == 0U) {
        size = 1U;
    }
    if (size > SIZE_MAX - 15U) {
        errno = ENOMEM;
        return NULL;
    }
    size_t req = (size + 15U) & ~(size_t)15U;
    uintptr_t live_limit = safe_stack_limit();
    if (live_limit > g_heap_limit) live_limit = g_heap_limit;

    for (block_hdr_t *b = g_heap_head; b != NULL; b = b->next) {
        if (b->free && b->size >= req) {
            uintptr_t payload = (uintptr_t)(b + 1);
            if (payload > live_limit || req > live_limit - payload) {
                continue;
            }
            split_block(b, req);
            b->free = 0U;
            return (void *)(b + 1);
        }
    }
    errno = ENOMEM;
    return NULL;
}

void free(void *ptr) {
    if (!ptr) return;
    uintptr_t p = (uintptr_t)ptr;
    if (p < g_heap_start + sizeof(block_hdr_t) || p >= g_heap_limit) {
        return;
    }
    block_hdr_t *b = ((block_hdr_t *)ptr) - 1;
    if (b->free) return;
    b->free = 1U;
    (void)coalesce(b);
}

void *calloc(size_t nmemb, size_t size) {
    if (nmemb != 0U && size > SIZE_MAX / nmemb) {
        errno = ENOMEM;
        return NULL;
    }
    size_t total = nmemb * size;
    void *ptr = malloc(total);
    if (ptr) {
        memset(ptr, 0, total);
    }
    return ptr;
}

void *realloc(void *ptr, size_t size) {
    if (!ptr) {
        return malloc(size);
    }
    if (size == 0U) {
        free(ptr);
        return NULL;
    }
    if (size > SIZE_MAX - 15U) {
        errno = ENOMEM;
        return NULL;
    }
    size_t req = (size + 15U) & ~(size_t)15U;
    block_hdr_t *b = ((block_hdr_t *)ptr) - 1;

    if (b->size >= req) {
        split_block(b, req);
        if (b->next && b->next->free) {
            (void)coalesce(b->next);
        }
        return ptr;
    }

    uintptr_t live_limit = safe_stack_limit();
    if (live_limit > g_heap_limit) live_limit = g_heap_limit;
    if (b->next && b->next->free &&
        b->size + sizeof(block_hdr_t) + b->next->size >= req &&
        (uintptr_t)(b + 1) <= live_limit &&
        req <= live_limit - (uintptr_t)(b + 1)) {
        block_hdr_t *nx = b->next;
        b->size += sizeof(block_hdr_t) + nx->size;
        b->next = nx->next;
        if (b->next) {
            b->next->prev = b;
        }
        split_block(b, req);
        return ptr;
    }

    void *new_ptr = malloc(size);
    if (!new_ptr) {
        return NULL;
    }
    size_t copy_len = (size < b->size) ? size : b->size;
    memcpy(new_ptr, ptr, copy_len);
    free(ptr);
    return new_ptr;
}
