// C11 subset referenced by the AE 1.0.2 generated runtime on Darwin.
// Use the native header when available on newer SDKs.
#pragma once
#if __has_include_next(<threads.h>)
#include_next <threads.h>
#else
#include <pthread.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>

typedef pthread_t thrd_t;
typedef pthread_mutex_t mtx_t;
typedef pthread_cond_t cnd_t;
enum { thrd_success = 0, thrd_timedout = ETIMEDOUT, mtx_plain = 0 };
#define mtx_init(m, kind) pthread_mutex_init((m), NULL)
#define mtx_lock pthread_mutex_lock
#define mtx_unlock pthread_mutex_unlock
#define mtx_destroy pthread_mutex_destroy
#define cnd_init(c) pthread_cond_init((c), NULL)
#define cnd_wait pthread_cond_wait
#define cnd_timedwait pthread_cond_timedwait
#define cnd_signal pthread_cond_signal
#define cnd_broadcast pthread_cond_broadcast
#define cnd_destroy pthread_cond_destroy

typedef struct { int (*fn)(void *); void *arg; } memlog_thread_args;
static void *memlog_thread_start(void *ptr) {
    memlog_thread_args args = *(memlog_thread_args *)ptr;
    free(ptr);
    return (void *)(intptr_t)args.fn(args.arg);
}
static inline int thrd_create(thrd_t *out, int (*fn)(void *), void *arg) {
    memlog_thread_args *args = malloc(sizeof(*args));
    if (!args) return ENOMEM;
    args->fn = fn;
    args->arg = arg;
    int rc = pthread_create(out, NULL, memlog_thread_start, args);
    if (rc) free(args);
    return rc;
}
static inline int thrd_join(thrd_t thread, int *result) {
    void *value = NULL;
    int rc = pthread_join(thread, &value);
    if (!rc && result) *result = (int)(intptr_t)value;
    return rc;
}
#define thrd_exit(code) pthread_exit((void *)(intptr_t)(code))
#endif
