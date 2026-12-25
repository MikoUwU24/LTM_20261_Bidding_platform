#ifndef SERVER_STORAGE_H
#define SERVER_STORAGE_H

/* Lớp duy nhất gọi SQLite (ADR-11). Mọi hàm trả 0 = OK, -1 = lỗi. */

/* Mở (tạo nếu chưa có) CSDL và các bảng. File hỏng/không đọc được → -1. */
int  storage_open(const char *path);
void storage_close(void);

/* Gọi cb cho từng dòng kết quả, giá trị cột ở dạng chuỗi. cb trả -1 → dừng, hàm trả -1. */
typedef int (*storage_row_cb)(int ncol, char **col, void *ctx);
int storage_query(const char *sql, storage_row_cb cb, void *ctx);

/* Chạy một câu lệnh ghi. types: mỗi ký tự một tham số '?',
   'i' = long long, 's' = const char *. Không bao giờ ghép dữ liệu vào chuỗi SQL. */
int storage_run(const char *sql, const char *types, ...);

const char *storage_error(void);

#endif /* SERVER_STORAGE_H */
