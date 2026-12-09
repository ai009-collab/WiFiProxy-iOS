# Cài app lên iPhone khi KHÔNG có máy Mac (chỉ cần Windows)

Ý tưởng:
- **GitHub Actions** cho mượn miễn phí một máy Mac trên mạng để build ra file `.ipa`.
- **Sideloadly** trên Windows ký file `.ipa` bằng Apple ID của bạn rồi cài lên iPhone qua cáp.

Bản được build là **bản Lite** (chế độ Foreground). Chế độ chạy Nền cần tài khoản Apple Developer trả phí kèm Network Extension, nên không dùng được theo cách này.

---

## Phần 1: Build file .ipa trên GitHub (khoảng 15 phút)

1. Tạo tài khoản miễn phí tại https://github.com.
2. Bấm **+** → **New repository**, đặt tên `WiFiProxy-iOS`, chọn **Public**, rồi bấm **Create repository**.
   - Repo Public được dùng máy Mac miễn phí không giới hạn.
   - Repo Private chỉ có khoảng 200 phút máy Mac mỗi tháng.
3. Bấm **uploading an existing file**. Giải nén `WiFiProxy-iOS.zip` trên máy tính, rồi **kéo toàn bộ nội dung bên trong thư mục `WiFiProxy-iOS`** vào trang web. Bấm **Commit changes**.
   - ⚠️ Thư mục `.github` có thể bị Windows ẩn đi. Nếu sau khi upload không thấy file `.github/workflows/build-ios.yml` trên GitHub, hãy tạo nó thủ công: bấm **Add file → Create new file**, gõ tên `.github/workflows/build-ios.yml`, rồi dán nội dung của file đó vào.
4. Mở tab **Actions** của repo. Chọn **Build iOS IPA**, bấm **Run workflow** rồi **Run workflow** lần nữa.
5. Đợi khoảng 5–10 phút cho đến khi xuất hiện dấu ✅ xanh. Bấm vào lần chạy đó, kéo xuống mục **Artifacts** và tải **WiFiProxyLite-ipa**. Đây là file zip; giải nén ra sẽ được `WiFiProxyLite.ipa`.
   - Nếu thấy ❌ đỏ: tải **build-log**, rồi gửi cho Claude đoạn có chữ `error:` để được sửa.

## Phần 2: Cài lên iPhone bằng Sideloadly (Windows)

1. Cài **iTunes** và **iCloud** bản tải trực tiếp từ apple.com, không dùng bản Microsoft Store. Sideloadly cần driver của chúng.
2. Tải và cài **Sideloadly** từ https://sideloadly.io.
3. Cắm iPhone vào máy tính và bấm **Tin cậy** trên iPhone.
4. Mở Sideloadly:
   - Kéo file `WiFiProxyLite.ipa` vào cửa sổ.
   - Ở ô **Apple account**, nhập Apple ID của bạn. Nên dùng một Apple ID phụ.
   - Bấm **Start** và nhập mật khẩu Apple ID khi được hỏi.
5. Trên iPhone, làm 2 việc sau:
   - Vào **Cài đặt → Quyền riêng tư & Bảo mật → Chế độ nhà phát triển**, bật lên rồi khởi động lại máy.
   - Vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị**, chọn Apple ID của bạn → **Tin cậy**.
6. Mở app **WiFi Proxy** và cấp quyền **Vị trí** (bật Vị trí chính xác) và quyền **Mạng cục bộ**.

### Lưu ý khi dùng Apple ID miễn phí
- App **hết hạn sau 7 ngày**. Khi đó, cắm iPhone vào và bấm Start trong Sideloadly lại với cùng file `.ipa`; dữ liệu trong app vẫn được giữ.
- Apple ID miễn phí có thể **không được cấp quyền đọc tên Wi-Fi**. Khi đó app vẫn chạy và proxy vẫn hoạt động bình thường, chỉ là tên mạng hiển thị "(SSID ẩn)".
- Chế độ Foreground: proxy chỉ chạy khi app đang mở trên màn hình. App đã tự tắt chức năng khóa màn hình trong lúc có proxy chạy; bạn nên cắm sạc cho iPhone.

## Phần 3: Thử proxy
Trên laptop dùng cùng Wi-Fi với iPhone, mở **PowerShell** và chạy:
```powershell
curl.exe -x http://IP-cua-iPhone:PORT https://api.ipify.org
```
Nếu lệnh in ra một địa chỉ IP thì proxy đã hoạt động.
