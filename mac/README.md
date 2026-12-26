# DBFriend

Ứng dụng Mac để quản lý MySQL, viết bằng Swift và AppKit, không dùng thư viện ngoài. Cần macOS 14 trở lên.

## Build

Chỉ cần Command Line Tools, không cần Xcode.

```bash
./build.sh
```

Lệnh này tạo `../dist/DBFriend.app`. Kéo nó vào thư mục Applications để dùng.

Ứng dụng được ký bằng một chứng chỉ tự tạo ở lần build đầu, nằm trong `../.signing` (không đưa lên git). macOS chỉ hỏi quyền đọc mật khẩu đã lưu một lần; chọn Always Allow.

**Giữ một bản sao của thư mục `.signing`.** Mất nó thì các bản đã cài sẽ từ chối mọi bản cập nhật sau này.

## Tự cập nhật

Ứng dụng hỏi GitHub khi mở và sau đó mỗi ngày một lần. Có bản mới thì tải về, kiểm tra chữ ký, rồi thay bản cũ khi bạn thoát, hoặc khi ứng dụng chạy nền mà không mở database nào. Muốn cập nhật ngay thì chọn **Update to…** trong menu DBFriend.

Để ra bản mới, tăng `CFBundleShortVersionString` trong `Resources/Info.plist`, rồi chạy (tag phải trùng số version):

```bash
./build.sh && ./build.sh package && gh release create 1.0.1 .build/DBFriend.dmg .build/DBFriend.zip --title "DBFriend 1.0.1" --generate-notes
```

Ứng dụng chỉ đọc được release khi repo ở chế độ công khai.

## Thao tác

| Việc | Cách làm |
|---|---|
| Xem tạm một bảng | Bấm một lần ở cột trái |
| Giữ bảng thành tab riêng | Double click |
| Sửa ô | Double click, hoặc `Return` |
| Lưu ô | Bấm ra ngoài, `Return` hoặc `Tab` |
| Hủy khi đang sửa | `Esc` |
| Xuống dòng trong ô | `Option+Return` |
| Hoàn tác, làm lại | `Cmd+Z`, `Cmd+Shift+Z` |
| Thêm dòng | `Cmd+I`; dòng được lưu khi bạn rời khỏi nó |
| Xóa dòng | `Delete` (luôn hỏi lại) |
| Đặt NULL | Chuột phải vào ô |
| Xem JSON, PHP serialized | `Space`, hoặc bấm dấu `{ }` trong ô |
| Tìm và lọc | `Cmd+F` (xem mục dưới) |
| Khung chi tiết bên phải | `Cmd+Option+I` |
| Tab SQL mới | `Cmd+T` |
| Chạy câu lệnh tại con trỏ, chạy hết | `Cmd+Return`, `Cmd+Shift+Return` |
| Dừng | `Cmd+.` |
| Nhập tệp `.sql` | `Cmd+Shift+I`, hoặc chuột phải vào chỗ trống ở cột trái |
| Xuất SQL, CSV | `Cmd+Shift+E`, hoặc chuột phải vào bảng |

## Tìm và lọc

Ô tìm luôn nằm trên bảng dữ liệu và lọc ngay khi gõ. Bảng từ khoảng 300.000 dòng trở lên thì chờ bạn nhấn `Return`.

- Gõ chữ bất kỳ để tìm trong mọi cột; chọn một cột ở bên trái để chỉ tìm trong cột đó.
- Gõ điều kiện: `post_id = 5`, `ID > 100`, `status != draft`, `meta_key: price` (chứa), `post_id in 1,2,3`, `ID between 1 and 9`, `note is null`.
- `Cmd+Option+F` thêm một dòng điều kiện, nối bằng and/or, bật tắt được từng dòng. Cột **Custom SQL** nhận điều kiện SQL tự viết.
- `Cmd+Shift+F` lọc theo giá trị của ô đang chọn. Chuột phải vào ô hoặc tên cột có thêm lựa chọn.
- `Esc` xóa ô tìm, nhấn lần nữa để về bảng. Mũi tên xuống để vào bảng. `Cmd+Option+Delete` bỏ mọi điều kiện.
- Kính lúp giữ các lần tìm gần đây của từng bảng.

## Nhập tệp SQL

Import chạy thẳng tệp từ đĩa, không hiện nội dung, nên dung lượng không bị giới hạn: tệp 831 MB chỉ cần khoảng 110 MB RAM.

- Tệp chạy vào database bạn chọn. Nếu trong tệp có lệnh `USE` hoặc ghi rõ tên database khác thì MySQL làm theo tệp.
- Gặp lỗi thì dừng ngay và báo số dòng. Những gì đã chạy trước đó được giữ lại, giống lệnh `mysql`. Bấm Cancel cũng vậy.
- Tệp nén (`.gz`, `.zip`) phải giải nén trước.

## Xem JSON và PHP serialized

`Space` mở cửa sổ xem giá trị, có ba kiểu: cây, JSON và nguyên bản. Cửa sổ đổi theo ô đang chọn. Chuột phải vào cây để chép giá trị hoặc đường dẫn như `['a'][0]`.

Nếu độ dài trong dữ liệu serialized bị sai (thường do tìm và thay thế trực tiếp trong database), cửa sổ sẽ báo PHP không đọc được. Dữ liệu serialized chỉ sửa được ở dạng nguyên bản.

## Giới hạn

- Kết nối không mã hóa (chưa có TLS, SSH), nên chỉ dùng với MySQL trên máy này.
- Bảng không có khóa chính, và không có khóa unique với mọi cột NOT NULL, thì chỉ xem và thêm dòng được.
- Tab SQL hiện tối đa 100.000 dòng cho mỗi câu lệnh.
- Tệp SQL xuất ra không gồm trigger, procedure, function và event.
- Chưa nhập được CSV.
- Khi nhập, mỗi câu lệnh không được lớn hơn `max_allowed_packet` của MySQL.
- Chưa thử với MariaDB.

## Mã nguồn

- `Sources/Core`: giao thức MySQL, kết quả truy vấn, đọc cấu trúc bảng, xuất dữ liệu.
- `Sources/App`: giao diện.
- `Resources`: biểu tượng và `Info.plist`.

## Kiểm tra

Cần một MySQL **dùng tạm**: các bài kiểm tra tạo tài khoản, xóa database `dbf_shop`, `dbf_tmp`, `dbf_copy` và đổi vài thiết lập chung của máy chủ. Nạp `../shared/tests/seed.sql` bằng tài khoản root, rồi:

```bash
DBFRIEND_TEST_PORT=33999 ./build.sh test
```

```bash
DBFRIEND_TEST_PORT=33999 ./build.sh uitest
```

Lệnh thứ hai chạy ngầm một bản thử riêng và tự bấm chuột, gõ phím trong đó.
