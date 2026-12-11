#ifndef CTRAIL_SQLITE_H
#define CTRAIL_SQLITE_H

/*
 * The SQLite calls Trail's App Data readers make, off Apple platforms, loaded at run time with
 * dlopen("libsqlite3.so.0"): building needs no -dev package (the Linux CI image has the library, not
 * the header), and a host without the library still runs Trail with App Data tables unavailable.
 * The functions keep SQLite's own names and constants, so the Swift readers read the same on every
 * host; they are static inline (no exported symbol can clash with another SQLite in the process) and
 * answer SQLITE_ERROR when the library is missing. Declarations follow SQLite 3's stable C API
 * (https://sqlite.org/c3ref/intro.html).
 */

#include <stddef.h>

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef long long sqlite3_int64;

#define SQLITE_OK 0
#define SQLITE_ERROR 1
#define SQLITE_INTERRUPT 9
#define SQLITE_ROW 100
#define SQLITE_DONE 101

#define SQLITE_INTEGER 1
#define SQLITE_FLOAT 2
#define SQLITE_TEXT 3
#define SQLITE_BLOB 4
#define SQLITE_NULL 5

#define SQLITE_OPEN_READONLY 0x00000001
#define SQLITE_OPEN_READWRITE 0x00000002
#define SQLITE_OPEN_CREATE 0x00000004
#define SQLITE_OPEN_NOMUTEX 0x00008000

#define SQLITE_LIMIT_LENGTH 0

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

typedef struct TrailSQLiteAPI {
    int (*open)(const char *filename, sqlite3 **database);
    int (*open_v2)(const char *filename, sqlite3 **database, int flags, const char *vfs);
    int (*close)(sqlite3 *database);
    const char *(*errmsg)(sqlite3 *database);
    int (*busy_timeout)(sqlite3 *database, int milliseconds);
    int (*limit)(sqlite3 *database, int identifier, int value);
    void (*progress_handler)(sqlite3 *database, int instructions, int (*handler)(void *), void *context);
    int (*exec)(sqlite3 *database, const char *sql, int (*callback)(void *, int, char **, char **), void *context,
                char **error);
    void (*free)(void *pointer);
    int (*prepare_v2)(sqlite3 *database, const char *sql, int bytes, sqlite3_stmt **statement, const char **tail);
    int (*step)(sqlite3_stmt *statement);
    int (*finalize)(sqlite3_stmt *statement);
    int (*column_count)(sqlite3_stmt *statement);
    int (*column_type)(sqlite3_stmt *statement, int column);
    sqlite3_int64 (*column_int64)(sqlite3_stmt *statement, int column);
    double (*column_double)(sqlite3_stmt *statement, int column);
    const unsigned char *(*column_text)(sqlite3_stmt *statement, int column);
    const void *(*column_blob)(sqlite3_stmt *statement, int column);
    int (*column_bytes)(sqlite3_stmt *statement, int column);
} TrailSQLiteAPI;

/* The loaded table, or NULL with the reason in `trail_sqlite_load_error()`. Loads once, thread safe. */
const TrailSQLiteAPI *trail_sqlite_api(void);
/* Why the library did not load (empty when it did). */
const char *trail_sqlite_load_error(void);

static inline int sqlite3_open(const char *filename, sqlite3 **database) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    if (!api) { if (database) *database = NULL; return SQLITE_ERROR; }
    return api->open(filename, database);
}
static inline int sqlite3_open_v2(const char *filename, sqlite3 **database, int flags, const char *vfs) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    if (!api) { if (database) *database = NULL; return SQLITE_ERROR; }
    return api->open_v2(filename, database, flags, vfs);
}
static inline int sqlite3_close(sqlite3 *database) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->close(database) : SQLITE_ERROR;
}
static inline const char *sqlite3_errmsg(sqlite3 *database) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->errmsg(database) : trail_sqlite_load_error();
}
static inline int sqlite3_busy_timeout(sqlite3 *database, int milliseconds) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->busy_timeout(database, milliseconds) : SQLITE_ERROR;
}
static inline int sqlite3_limit(sqlite3 *database, int identifier, int value) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->limit(database, identifier, value) : -1;
}
static inline void sqlite3_progress_handler(sqlite3 *database, int instructions, int (*handler)(void *), void *context) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    if (api) api->progress_handler(database, instructions, handler, context);
}
static inline int sqlite3_exec(sqlite3 *database, const char *sql, int (*callback)(void *, int, char **, char **),
                               void *context, char **error) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->exec(database, sql, callback, context, error) : SQLITE_ERROR;
}
static inline void sqlite3_free(void *pointer) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    if (api) api->free(pointer);
}
static inline int sqlite3_prepare_v2(sqlite3 *database, const char *sql, int bytes, sqlite3_stmt **statement,
                                     const char **tail) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    if (!api) { if (statement) *statement = NULL; return SQLITE_ERROR; }
    return api->prepare_v2(database, sql, bytes, statement, tail);
}
static inline int sqlite3_step(sqlite3_stmt *statement) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->step(statement) : SQLITE_ERROR;
}
static inline int sqlite3_finalize(sqlite3_stmt *statement) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->finalize(statement) : SQLITE_ERROR;
}
static inline int sqlite3_column_count(sqlite3_stmt *statement) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_count(statement) : 0;
}
static inline int sqlite3_column_type(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_type(statement, column) : SQLITE_NULL;
}
static inline sqlite3_int64 sqlite3_column_int64(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_int64(statement, column) : 0;
}
static inline double sqlite3_column_double(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_double(statement, column) : 0;
}
static inline const unsigned char *sqlite3_column_text(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_text(statement, column) : NULL;
}
static inline const void *sqlite3_column_blob(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_blob(statement, column) : NULL;
}
static inline int sqlite3_column_bytes(sqlite3_stmt *statement, int column) {
    const TrailSQLiteAPI *api = trail_sqlite_api();
    return api ? api->column_bytes(statement, column) : 0;
}

#pragma clang diagnostic pop

#endif /* CTRAIL_SQLITE_H */
