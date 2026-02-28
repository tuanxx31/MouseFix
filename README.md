# MouseFix Prototype

Menu bar app remap side button chuột sang Back/Forward trên macOS.

## Debug logging

Mặc định app chạy ở chế độ log tối giản (chỉ lỗi quan trọng).

Để bật log debug tạm thời khi chạy từ terminal:

```bash
MOUSEFIX_DEBUG=1 /path/to/MouseFix.app/Contents/MacOS/MouseFix
```

Khi chạy từ Xcode, thêm biến môi trường `MOUSEFIX_DEBUG=1` trong Scheme > Run > Environment Variables.
