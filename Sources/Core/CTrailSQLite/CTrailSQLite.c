#include "CTrailSQLite.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

static TrailSQLiteAPI trail_sqlite;
static const TrailSQLiteAPI *trail_sqlite_loaded;
static char trail_sqlite_error[256];
static pthread_once_t trail_sqlite_once = PTHREAD_ONCE_INIT;

#define TRAIL_SQLITE_SYMBOL(field, name)                                                           \
    do {                                                                                           \
        void *symbol = dlsym(handle, name);                                                        \
        if (!symbol) {                                                                             \
            snprintf(trail_sqlite_error, sizeof trail_sqlite_error, "libsqlite3.so.0 has no %s", name); \
            return;                                                                                \
        }                                                                                          \
        *(void **)(&trail_sqlite.field) = symbol;                                                  \
    } while (0)

static void trail_sqlite_load(void) {
    /* The handle stays open for the life of the process. */
    void *handle = dlopen("libsqlite3.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        const char *reason = dlerror();
        snprintf(trail_sqlite_error, sizeof trail_sqlite_error,
                 "SQLite is not installed on this computer (libsqlite3.so.0: %s)", reason ? reason : "not found");
        return;
    }
    TRAIL_SQLITE_SYMBOL(open, "sqlite3_open");
    TRAIL_SQLITE_SYMBOL(open_v2, "sqlite3_open_v2");
    TRAIL_SQLITE_SYMBOL(close, "sqlite3_close");
    TRAIL_SQLITE_SYMBOL(errmsg, "sqlite3_errmsg");
    TRAIL_SQLITE_SYMBOL(busy_timeout, "sqlite3_busy_timeout");
    TRAIL_SQLITE_SYMBOL(limit, "sqlite3_limit");
    TRAIL_SQLITE_SYMBOL(progress_handler, "sqlite3_progress_handler");
    TRAIL_SQLITE_SYMBOL(exec, "sqlite3_exec");
    TRAIL_SQLITE_SYMBOL(free, "sqlite3_free");
    TRAIL_SQLITE_SYMBOL(prepare_v2, "sqlite3_prepare_v2");
    TRAIL_SQLITE_SYMBOL(step, "sqlite3_step");
    TRAIL_SQLITE_SYMBOL(finalize, "sqlite3_finalize");
    TRAIL_SQLITE_SYMBOL(column_count, "sqlite3_column_count");
    TRAIL_SQLITE_SYMBOL(column_type, "sqlite3_column_type");
    TRAIL_SQLITE_SYMBOL(column_int64, "sqlite3_column_int64");
    TRAIL_SQLITE_SYMBOL(column_double, "sqlite3_column_double");
    TRAIL_SQLITE_SYMBOL(column_text, "sqlite3_column_text");
    TRAIL_SQLITE_SYMBOL(column_blob, "sqlite3_column_blob");
    TRAIL_SQLITE_SYMBOL(column_bytes, "sqlite3_column_bytes");
    trail_sqlite_loaded = &trail_sqlite;
}

const TrailSQLiteAPI *trail_sqlite_api(void) {
    pthread_once(&trail_sqlite_once, trail_sqlite_load);
    return trail_sqlite_loaded;
}

const char *trail_sqlite_load_error(void) {
    pthread_once(&trail_sqlite_once, trail_sqlite_load);
    return trail_sqlite_error;
}
