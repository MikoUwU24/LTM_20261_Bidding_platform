#include "server/storage.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

#define TEST_DB "bin/test_storage.db"

static int row_cb(int ncol, char **col, void *ctx) {
    assert(ncol == 3);
    snprintf(ctx, 128, "%s,%s,%s", col[0], col[1], col[2]);
    return 0;
}

static int stop_cb(int ncol, char **col, void *ctx) {
    (void)ncol;
    (void)col;
    (void)ctx;
    return -1;
}

int main(void) {
    const char *rooms = "SELECT id, owner, name FROM rooms";
    const char *insert = "INSERT INTO rooms (id, owner, name) VALUES (?, ?, ?)";
    const char *nasty = "x'); DROP TABLE rooms;--";
    char row[128] = "";
    char want[128];

    remove(TEST_DB);
    assert(storage_run(insert, "iss", 1LL, "a", "b") == -1);   /* chưa mở */
    assert(storage_open(TEST_DB) == 0);
    assert(storage_run(insert, "iss", 1LL, "alice", nasty) == 0);
    assert(storage_run(insert, "iss", 1LL, "bob", "trung id") == -1);
    assert(strstr(storage_error(), "UNIQUE") != NULL);
    /* Vật phẩm phải thuộc phòng có thật */
    assert(storage_run("INSERT INTO items VALUES (1, 99, 'PENDING', 1, 2, 1, '', 'n', '')", "") == -1);
    storage_close();

    assert(storage_open(TEST_DB) == 0);
    assert(storage_query(rooms, row_cb, row) == 0);
    snprintf(want, sizeof(want), "1,alice,%s", nasty);
    assert(strcmp(row, want) == 0);
    assert(storage_query(rooms, stop_cb, NULL) == -1);
    storage_close();

    FILE *fp = fopen(TEST_DB, "w");
    assert(fp != NULL);
    for (int i = 0; i < 100; i++) fputs("this is not a database\n", fp);
    fclose(fp);
    assert(storage_open(TEST_DB) == -1);
    remove(TEST_DB);

    printf("PASS unit/test_storage\n");
    return 0;
}
