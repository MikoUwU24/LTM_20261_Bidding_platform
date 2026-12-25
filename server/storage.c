#include "server/storage.h"
#include "common/protocol.h"
#include <sqlite3.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>

static sqlite3 *g_db = NULL;
static char     g_error[256] = "";

static const char SCHEMA[] =
    "PRAGMA foreign_keys = ON;"
    "PRAGMA synchronous = FULL;"
    "BEGIN IMMEDIATE;"
    "CREATE TABLE IF NOT EXISTS accounts ("
    "  username TEXT PRIMARY KEY NOT NULL,"
    "  salt TEXT NOT NULL,"
    "  hash TEXT NOT NULL);"
    "CREATE TABLE IF NOT EXISTS rooms ("
    "  id INTEGER PRIMARY KEY,"
    "  owner TEXT NOT NULL,"
    "  name TEXT NOT NULL);"
    "CREATE TABLE IF NOT EXISTS items ("
    "  id INTEGER PRIMARY KEY,"
    "  room_id INTEGER NOT NULL REFERENCES rooms(id),"
    "  status TEXT NOT NULL"
    "    CHECK (status IN ('PENDING','ON_AUCTION','SOLD','UNSOLD','REMOVED')),"
    "  start_price INTEGER NOT NULL,"
    "  buy_now_price INTEGER NOT NULL,"
    "  current_price INTEGER NOT NULL,"
    "  winner TEXT NOT NULL,"
    "  name TEXT NOT NULL,"
    "  description TEXT NOT NULL);"
    "COMMIT;";

/* Chép lại ngay: ROLLBACK sau đó sẽ xóa thông báo lỗi gốc của SQLite */
static int fail(void) {
    snprintf(g_error, sizeof(g_error), "%s",
             g_db ? sqlite3_errmsg(g_db) : "database is not open");
    return -1;
}

const char *storage_error(void) {
    return g_error;
}

int storage_open(const char *path) {
    if (sqlite3_open(path, &g_db) != SQLITE_OK) {
        fail();
        storage_close();
        return -1;
    }
    /* Gateway chỉ đọc trong thời gian ngắn; giới hạn chờ để không treo select() */
    sqlite3_busy_timeout(g_db, DB_BUSY_TIMEOUT_MS);
    if (sqlite3_exec(g_db, SCHEMA, NULL, NULL, NULL) != SQLITE_OK) {
        fail();
        storage_close();
        return -1;
    }
    return 0;
}

void storage_close(void) {
    sqlite3_close(g_db);
    g_db = NULL;
}

int storage_query(const char *sql, storage_row_cb cb, void *ctx) {
    sqlite3_stmt *st = NULL;
    if (!g_db || sqlite3_prepare_v2(g_db, sql, -1, &st, NULL) != SQLITE_OK) return fail();

    char *col[DB_MAX_COLUMNS];
    int ncol = sqlite3_column_count(st);
    int rc = ncol <= DB_MAX_COLUMNS ? SQLITE_ROW : SQLITE_ERROR;
    while (rc == SQLITE_ROW && (rc = sqlite3_step(st)) == SQLITE_ROW) {
        for (int i = 0; i < ncol; i++) {
            const char *text = (const char *)sqlite3_column_text(st, i);
            col[i] = (char *)(text ? text : "");
        }
        if (cb(ncol, col, ctx) < 0) rc = SQLITE_ABORT;
    }
    if (rc != SQLITE_DONE) fail();
    sqlite3_finalize(st);
    return rc == SQLITE_DONE ? 0 : -1;
}

int storage_run(const char *sql, const char *types, ...) {
    sqlite3_stmt *st = NULL;
    if (!g_db || sqlite3_prepare_v2(g_db, sql, -1, &st, NULL) != SQLITE_OK) return fail();

    int rc = SQLITE_OK;
    va_list ap;
    va_start(ap, types);
    for (int i = 0; types[i] != '\0' && rc == SQLITE_OK; i++) {
        if (types[i] == 'i') {
            rc = sqlite3_bind_int64(st, i + 1, va_arg(ap, long long));
        } else {
            rc = sqlite3_bind_text(st, i + 1, va_arg(ap, const char *), -1, SQLITE_TRANSIENT);
        }
    }
    va_end(ap);

    if (rc == SQLITE_OK) rc = sqlite3_step(st);
    if (rc != SQLITE_DONE) fail();
    sqlite3_finalize(st);
    return rc == SQLITE_DONE ? 0 : -1;
}
