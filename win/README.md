# dbfriend cho Windows (bản thử)

Bản này để trả lời một câu hỏi: Blood đã đủ tốt trên Windows cho dbfriend chưa? Nó hiện một bảng 1.000.000 dòng dữ liệu giả, chưa kết nối MySQL.

## Cài một lần

1. Windows 10 hoặc 11, 64-bit (x64).
2. [LLVM](https://github.com/llvm/llvm-project/releases): Clang 16 trở lên.
3. [Visual Studio Build Tools](https://visualstudio.microsoft.com/downloads/) với mục **Desktop development with C++** và Windows SDK.
4. Blood 0.0.23, theo [hướng dẫn cho Windows](https://github.com/anomalyco/blood/blob/v0.0.23/docs/windows-bootstrap.md#install-it).

## Build

Chép cả thư mục dự án sang máy Windows, mở PowerShell trong `win` rồi chạy:

```powershell
powershell -ExecutionPolicy Bypass -File build.ps1
```

Ứng dụng nằm ở `..\dist\dbfriend.exe`.

## Cần thử gì

| Việc | Đạt khi |
|---|---|
| Lăn chuột, kéo thanh cuộn, bấm **Speed Test** | Cuộn mượt; trung bình khoảng 16,7 ms trên màn hình 60 Hz (6,9 ms với 144 Hz), không có lúc khựng |
| Gõ tiếng Việt vào ô phía trên bằng bộ gõ bạn hay dùng (UniKey, EVKey hoặc bộ gõ của Windows) | Chữ sau "You typed:" đúng như bạn gõ, không mất hay lặp chữ |
| Chuột phải vào ô | Menu hiện đúng chỗ, chọn được; dòng dưới cùng ghi lệnh và giá trị của ô |
| Phím mũi tên, Page Up, Page Down, `Space` (mở menu), `Esc` | Đi đúng ô, đóng được menu |
| Chữ, emoji, phóng to màn hình 125% hoặc 150% | Nét, không vỡ dòng |

Ghi lại thêm: dung lượng `dbfriend.exe`, RAM trong Task Manager, và card đồ họa.

## Mã nguồn

- `app/main.blood`: cửa sổ thử.
- `app/main_tests.blood`: kiểm tra tự động chuột phải, cuộn, phím mũi tên và nhập chữ Việt. Chạy bằng `blood test`.

`mysql/` và `core/` sẽ được thêm khi bản thử đạt. Phần lọc và giải mã sẽ dùng chung ví dụ trong `../shared/tests/cases/`.
