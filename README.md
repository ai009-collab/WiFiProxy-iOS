# WiFi Proxy cho iOS

Ứng dụng biến iPhone/iPad thành **Proxy Server HTTP/SOCKS5** chạy trên mạng Wi-Fi đang kết nối. Mỗi proxy gắn với một mạng Wi-Fi (SSID/BSSID). App có bảng quản lý, nút copy nhanh, kiểm tra sống/chết và xuất ra file TXT/CSV.

---

## 1. Kiến trúc và lý do chọn nền tảng

**Nền tảng: Swift 5.9 + SwiftUI + Network.framework (iOS 16 trở lên).**

Không dùng Flutter/React Native vì cả 3 phần cốt lõi đều là API native mà framework đa nền tảng không bọc sẵn:

| Yêu cầu | API iOS dùng | Điều kiện của Apple |
|---|---|---|
| Đọc SSID / BSSID | `NEHotspotNetwork.fetchCurrent()` | Entitlement **Access Wi-Fi Information** + quyền **Vị trí chính xác** |
| Đọc IP của thiết bị | `getifaddrs()` trên `en0` | Không cần quyền |
| Phát hiện đổi mạng | `NWPathMonitor(.wifi)`, kiểm tra lại mỗi 5 giây (bắt cả trường hợp roaming đổi BSSID) | — |
| Mở cổng TCP cho LAN | `NWListener` | Quyền **Local Network** (iOS tự hỏi) |
| Chạy khi khóa máy / app ở nền | **Network Extension – Packet Tunnel** | **Tài khoản Apple Developer trả phí**, entitlement Network Extension |

### Giới hạn quan trọng của iOS
iOS **tạm ngưng app khoảng 30 giây sau khi app rời màn hình**. Khi đó socket ngừng nhận kết nối. Vì vậy app có 2 chế độ chạy:

- **Foreground:** proxy chạy ngay trong app. Khi có proxy đang chạy, app tắt tự khóa màn hình (`isIdleTimerDisabled`). Khi bạn mở lại app, các listener bị hệ thống hủy sẽ tự khởi động lại. Chế độ này **dùng được với tài khoản Apple miễn phí**.
- **Nền:** proxy chạy bên trong một Packet Tunnel extension. Extension này **không có route nào**, nên không lưu lượng nào của máy đi qua "VPN". Nó chỉ là một tiến trình nền hợp lệ để giữ socket mở. iOS sẽ hiện biểu tượng VPN trên thanh trạng thái. Chế độ này dùng **On-Demand rule theo SSID**: iOS **tự khởi động proxy khi bạn kết nối vào Wi-Fi có bật Auto-start, kể cả khi app đang đóng**.

```
┌───────────────────────── App (SwiftUI) ─────────────────────────┐
│ ContentView / WiFiCard / ProxyCardView / ProxyTableView (iPad)  │
│            │                                                   │
│        AppModel ── WiFiInfoProvider (NEHotspotNetwork, getifaddrs)
│            │  ├─ Foreground: ProxyEngine ──► ProxyServer × N   │
│            │  └─ Nền: TunnelController ──IPC JSON──┐           │
└────────────┼───────────────────────────────────────┼───────────┘
             │ SQLite (App Group)                    ▼
             └──────────────────────► PacketTunnelProvider
                                       └─ ProxyEngine ──► ProxyServer × N
ProxyServer (NWListener) ──► ProxySession: HTTP CONNECT / absolute-URI │ SOCKS5 (RFC1928/1929)
```

**ProxyCore** (`Shared/ProxyCore`) là lõi dùng chung, không phụ thuộc UIKit:
- Mỗi `ProxyServer` có một **serial queue riêng**. Mọi trạng thái của phiên chỉ được truy cập trên queue đó, nên không cần khóa và không có data race.
- **Back-pressure:** mỗi chiều chỉ đọc tiếp sau khi lần ghi trước đã hoàn tất. Bộ nhớ của mỗi phiên vì thế không vượt quá khoảng 64 KB mỗi chiều.
- **Chống rò rỉ:** có timeout handshake (15 giây), timeout kết nối upstream (10 giây) và idle timeout (300 giây). Khi đóng phiên, code gỡ mọi handler, hủy cả hai `NWConnection` và xóa phiên khỏi bảng của server. Unit test `testSessionsReleasedAfterManyConnections` kiểm tra điều này.
- **Half-close:** khi client gửi FIN, FIN được chuyển sang upstream và dữ liệu trả về vẫn tiếp tục được nhận. Khi upstream đóng, phiên đóng theo.
- **Bảo mật:**
  - Chỉ chấp nhận client có IP nội bộ (LAN, Personal Hotspot, loopback).
  - **Chặn đích 127.0.0.1/::1**, kể cả tên miền phân giải ra loopback, để máy khác không dùng proxy truy cập dịch vụ nội bộ của iPhone.
  - Chặn proxy tự kết nối vào chính nó.
  - So sánh mật khẩu bằng thuật toán hằng thời gian (chống timing attack).

---

## 2. Cấu trúc thư mục

```
WiFiProxy-iOS/
├── project.yml                 # XcodeGen: App + Packet Tunnel (tài khoản trả phí)
├── project-lite.yml            # XcodeGen: chỉ App, chế độ Foreground (tài khoản miễn phí)
├── Package.swift               # chỉ để chạy `swift test` cho ProxyCore trên macOS
├── App/
│   ├── WiFiProxyApp.swift      # @main, tiện ích định dạng
│   ├── AppModel.swift          # điều phối: Wi-Fi, CRUD, start/stop, check, export, tốc độ
│   ├── Services/
│   │   ├── TunnelController.swift    # NETunnelProviderManager, On-Demand, IPC
│   │   └── LocationPermission.swift  # quyền Vị trí (bắt buộc để đọc SSID)
│   └── Views/
│       ├── ContentView.swift   # màn hình chính, export, toast, thống kê
│       ├── WiFiCard.swift      # thẻ thông tin Wi-Fi hiện tại
│       ├── ProxyViews.swift    # thẻ (iPhone) + bảng (iPad), copy 1 chạm, hành động
│       └── ProxyFormSheet.swift# form Tạo/Sửa + màn hình Cài đặt
├── PacketTunnel/
│   └── PacketTunnelProvider.swift   # extension chạy nền (không định tuyến lưu lượng)
├── Shared/                     # biên dịch vào cả App và Extension
│   ├── ProxyCore/
│   │   ├── ProxyTypes.swift    # cấu hình, thống kê thread-safe, chính sách địa chỉ
│   │   ├── ProxyServer.swift   # NWListener + quản lý phiên
│   │   ├── ProxySession.swift  # HTTP CONNECT/absolute-URI + SOCKS5 + relay 2 chiều
│   │   └── ProxyClient.swift   # client nhỏ để kiểm tra sống/chết và cho test
│   ├── Engine/ProxyEngine.swift# quyết định proxy nào chạy theo Wi-Fi; Auto-start; lưu lưu lượng
│   ├── Models/                 # ProxyRecord (+ định dạng chuỗi proxy), WiFiSnapshot
│   └── Storage/                # SQLite (ProxyStore), App Group, cài đặt, cache Wi-Fi
└── Tests/ProxyCoreTests/       # test tích hợp với proxy thật và upstream thật trên 127.0.0.1
```

### Cơ sở dữ liệu (SQLite trong thư mục App Group)
Bảng `proxies` gồm các cột: `id, ssid, bssid, protocol, port, auth_enabled, username, password, auto_start, desired_running, last_ip, created_at, last_used_at, bytes_up, bytes_down`.

Cột `desired_running` thể hiện "người dùng muốn proxy này chạy". App và extension cùng đọc cột này để đồng bộ trạng thái.

**Logic Auto-start:**
- Khi thiết bị **vào** một mạng đã lưu, mọi proxy có `auto_start` được bật lại.
- Khi **rời** mạng, proxy không có Auto-start sẽ chuyển sang trạng thái dừng hẳn.

---

## 3. Cài đặt và build

### Yêu cầu
- Máy Mac có **Xcode 15 trở lên**
- iPhone/iPad thật chạy **iOS 16 trở lên**. Simulator không có Wi-Fi thật nên không đọc được SSID.
- XcodeGen: `brew install xcodegen`

### Các bước
1. **Đổi định danh** cho khớp tài khoản của bạn:
   - Trong `project.yml`: `DEVELOPMENT_TEAM`, `com.example.wifiproxy` (2 chỗ), `group.com.example.wifiproxy` (2 chỗ).
   - Trong `Shared/Storage/AppGroup.swift`: `identifier` và `tunnelBundleID` phải trùng với giá trị trên.
2. Tạo project:
   ```bash
   cd WiFiProxy-iOS
   xcodegen generate                       # tài khoản trả phí (có chế độ Nền)
   # hoặc
   xcodegen generate --spec project-lite.yml   # tài khoản miễn phí (chỉ Foreground)
   open WiFiProxy.xcodeproj                # (bản lite: WiFiProxyLite.xcodeproj)
   ```
3. Trong Xcode, mở **Signing & Capabilities** của từng target. Bật *Automatically manage signing* và chọn Team của bạn. Xcode sẽ tự đăng ký các capability: Access Wi-Fi Information, Network Extensions (Packet Tunnel) và App Groups.
4. Cắm iPhone, chọn thiết bị và bấm **Run**.
5. Lần đầu mở app, cấp các quyền sau:
   - **Vị trí → Khi dùng app**, và **bật "Vị trí chính xác"**.
   - **Mạng cục bộ → Cho phép.** iOS chỉ hỏi khi proxy mở lần đầu. Nếu lỡ bấm từ chối, vào *Cài đặt → Quyền riêng tư → Mạng cục bộ* để bật lại.
   - Ở **chế độ Nền**, iOS sẽ hỏi *"Cho phép thêm cấu hình VPN"*. Hãy bấm Cho phép.

> **Tài khoản miễn phí:** nếu Xcode báo không ký được `com.apple.developer.networking.wifi-info`, xóa entitlement đó trong `project-lite.yml` rồi chạy lại `xcodegen`. App vẫn chạy được, nhưng không đọc được SSID nên proxy hiển thị là "(SSID ẩn)".

---

## 4. Chạy thử từ thiết bị khác cùng mạng Wi-Fi

1. Trong app, bấm **Tạo Proxy trên mạng này**, chọn HTTP hoặc SOCKS5, chọn port, bật hoặc tắt xác thực, rồi bấm **Tạo & Chạy**.
2. Bấm nút copy cạnh chuỗi proxy, ví dụ `http://u8k2mzp:Xa9…@192.168.1.23:8080`.
3. Trên **laptop cùng Wi-Fi** (thay IP, port, user, pass bằng giá trị của bạn):

```bash
# HTTP proxy – request HTTP thường
curl -x http://192.168.1.23:8080 http://api.ipify.org

# HTTP proxy có xác thực – HTTPS (đi qua CONNECT)
curl -x http://user:pass@192.168.1.23:8080 https://api.ipify.org

# Kiểm tra từ chối khi sai mật khẩu (phải thấy "407 Proxy Authentication Required")
curl -v -x http://user:WRONG@192.168.1.23:8080 http://example.com

# SOCKS5 (socks5h = để proxy phân giải DNS)
curl -x socks5h://user:pass@192.168.1.23:1080 https://api.ipify.org
curl --socks5-hostname 192.168.1.23:1080 https://example.com      # không xác thực

# Windows PowerShell: dùng curl.exe với các tham số giống hệt ở trên
```

Kết quả trả về là IP công cộng của mạng Wi-Fi. Đồng thời, trong app bạn sẽ thấy trạng thái **Đang hoạt động**, lưu lượng ↑/↓ và số kết nối tăng lên.

**Trình duyệt:**
- **Firefox:** *Settings → Network Settings → Manual proxy*. Nhập IP và port vào ô HTTP Proxy (tick "Also use this proxy for HTTPS"), hoặc vào ô SOCKS Host (chọn SOCKS v5 và tick "Proxy DNS").
- **Chrome:** `chrome --proxy-server="socks5://192.168.1.23:1080"`

**Trong app:**
- **Kiểm tra:** app gửi `GET http://api.ipify.org` đi qua chính proxy, rồi hiển thị độ trễ và IP ra Internet.
- **Xuất file:** biểu tượng chia sẻ cho phép xuất `.txt` (chọn 1 trong 3 định dạng: `protocol://user:pass@ip:port`, `ip:port`, `ip:port:user:pass`) hoặc `.csv`. Sau đó bạn có thể gửi qua AirDrop hoặc lưu vào Files.

---

## 5. Unit test lõi proxy (trên Mac, không cần iPhone)

```bash
cd WiFiProxy-iOS
swift test
```
Các test này chạy proxy thật cùng một HTTP server thật trên `127.0.0.1` và kiểm tra:
- HTTP thường có xác thực, lỗi 407, tunnel CONNECT
- SOCKS5 có xác thực, SOCKS5 với đích là tên miền, SOCKS5 sai mật khẩu
- Chặn loopback
- Giải phóng toàn bộ phiên sau 50 kết nối (không rò rỉ)

---

## 6. Xử lý sự cố

| Hiện tượng | Nguyên nhân và cách xử lý |
|---|---|
| Máy khác không kết nối được, `curl` bị timeout | Nhiều Wi-Fi công cộng, quán cà phê hoặc mạng Guest bật **AP/Client Isolation**, chặn các thiết bị nói chuyện với nhau. Hãy thử với Wi-Fi nhà. Ngoài ra, kiểm tra quyền *Mạng cục bộ* của app. |
| SSID hiện "(Không đọc được SSID)" | Chưa cấp quyền Vị trí **chính xác**, hoặc thiếu entitlement Access Wi-Fi Information. |
| Proxy ngừng khi khóa màn hình | Đây là hành vi bình thường của chế độ **Foreground**. Hãy chuyển sang chế độ **Nền** trong Cài đặt (cần tài khoản trả phí). |
| "Port đang được dùng" | Chọn port khác, hoặc bấm biểu tượng xúc xắc để lấy port ngẫu nhiên. iOS không cho mở port < 1024. |
| Trạng thái "Sai dải IP (khác Wi-Fi)" | Proxy thuộc một mạng Wi-Fi khác. Kết nối lại đúng mạng đó thì proxy tự chạy (nếu đã bật Auto-start). |

## 7. Giới hạn đã biết
- **HTTP thường (không phải CONNECT):** mỗi request dùng một kết nối upstream riêng (`Connection: close`). Cách này đơn giản và không rò rỉ trạng thái giữa các request. HTTPS dùng CONNECT nên không bị ảnh hưởng.
- **SOCKS5:** hỗ trợ lệnh `CONNECT` (TCP). Không hỗ trợ `UDP ASSOCIATE` và `BIND`.
- **Mật khẩu proxy** được lưu trong SQLite để app hiển thị và copy được. File này nằm trong container của app, được iOS mã hóa (Data Protection, mức *until first unlock* để extension đọc được khi máy đang khóa).
- **App Store:** việc dùng Packet Tunnel chỉ để giữ app chạy nền có thể bị từ chối khi review. Phù hợp nhất cho dùng cá nhân, TestFlight hoặc phân phối nội bộ.
