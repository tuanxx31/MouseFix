# MouseFix Prototype

Menu bar app remap side button chuột sang Back/Forward trên macOS.

## Behavior

- `Btn 4` -> Back (`Cmd + [`)
- `Btn 5` -> Forward (`Cmd + ]`)
- Nhấn đúp `Btn 4` (double-press khoảng ~350ms) -> mở `Mission Control`

## Double-click delay setting

- Mở icon menu bar `MouseFix`
- Vào `Back Double-click Delay`
- Chọn một mức delay: `200 / 300 / 350 / 450 / 600 ms`
- Giá trị được lưu lại tự động cho lần mở app sau

## Debug logging

Mặc định app chạy ở chế độ log tối giản (chỉ lỗi quan trọng).

Để bật log debug tạm thời khi chạy từ terminal:

```bash
MOUSEFIX_DEBUG=1 /path/to/MouseFix.app/Contents/MacOS/MouseFix
```

Khi chạy từ Xcode, thêm biến môi trường `MOUSEFIX_DEBUG=1` trong Scheme > Run > Environment Variables.
