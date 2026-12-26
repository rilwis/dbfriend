# DBFriend

**Tải về:** [DBFriend cho Mac](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.dmg) (chip Apple, macOS 14 trở lên). Lần đầu mở, macOS sẽ chặn vì ứng dụng không ký bằng tài khoản Apple Developer: vào System Settings → Privacy & Security, chọn **Open Anyway**.

Ứng dụng quản lý MySQL trên máy, nhỏ và nhanh. Mỗi nền tảng có mã riêng.

| Thư mục | Nội dung |
|---|---|
| [mac/](mac/README.md) | Bản Mac, viết bằng Swift và AppKit |
| [win/](win/README.md) | Bản thử cho Windows, viết bằng Blood |
| `shared/tests/seed.sql` | Dữ liệu MySQL mẫu để kiểm tra |
| `shared/tests/cases/` | Đầu vào và kết quả đúng cho phần lọc, JSON và PHP serialized; bản nào cũng phải đạt |
| `shared/icon/` | Mã vẽ icon |
| `dist/` | Ứng dụng đã build, không đưa vào git |
