#!/bin/bash
# Đóng gói WiFiProxyLite.app thành .deb (rootful + rootless) và tạo repo APT cho Sileo.
#   ./scripts/make-deb-repo.sh <đường-dẫn-.app> <version> <thư-mục-ra> <repo-url>
set -euo pipefail

APP="$1"; VERSION="$2"; OUT="$3"; REPO_URL="$4"
PKG_ID="com.ai009.wifiproxy"
PKG_NAME="WiFi Proxy"
APPNAME="$(basename "$APP")"
EXE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
WORK="$(mktemp -d)"

rm -rf "$OUT"; mkdir -p "$OUT/debs"

# Quyền cho app jailbreak: đọc SSID/BSSID, chạy như app hệ thống, không bị giới hạn container.
cat > "$WORK/ent.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$BUNDLE_ID</string>
  <key>platform-application</key><true/>
  <key>com.apple.private.security.no-container</key><true/>
  <key>com.apple.developer.networking.wifi-info</key><true/>
</dict></plist>
PL

build_deb() {
  local scheme="$1" prefix="$2" arch="$3" sh="$4"
  local root="$WORK/$scheme"
  local appdir="$root$prefix/Applications/$APPNAME"
  mkdir -p "$root$prefix/Applications" "$root/DEBIAN"
  cp -R "$APP" "$appdir"
  rm -rf "$appdir/_CodeSignature" "$appdir/embedded.mobileprovision"

  # SpringBoard chỉ hiện icon cho app có LSRequiresIPhoneOS = true.
  /usr/libexec/PlistBuddy -c 'Delete :LSRequiresIPhoneOS' "$appdir/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c 'Add :LSRequiresIPhoneOS bool true' "$appdir/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$appdir/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$appdir/Info.plist"

  # Ký giả (fake-sign) bằng ldid kèm entitlements – cách chuẩn cho app jailbreak.
  find "$appdir" \( -name '*.dylib' -o -name '*.framework' \) -print0 | while IFS= read -r -d '' f; do
    if [ -d "$f" ]; then b="$f/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$f/Info.plist")"; else b="$f"; fi
    ldid -S "$b"
  done
  ldid -S"$WORK/ent.plist" "$appdir/$EXE"
  chmod 755 "$appdir/$EXE"

  cat > "$root/DEBIAN/control" <<CTL
Package: $PKG_ID
Name: $PKG_NAME
Version: $VERSION
Architecture: $arch
Maintainer: ai009-collab
Author: ai009-collab
Section: Networking
Depends: firmware (>= 16.0)
Description: Biến iPhone thành Proxy HTTP/SOCKS5 trên mạng Wi-Fi đang kết nối, có bảng quản lý proxy theo từng mạng.
CTL

  # Gọi uicache bằng đường dẫn tuyệt đối (PATH của dpkg có thể không chứa /var/jb/usr/bin).
  cat > "$root/DEBIAN/postinst" <<S
#!$sh
UICACHE="$prefix/usr/bin/uicache"
[ -x "\$UICACHE" ] || UICACHE=uicache
echo "Đăng ký icon: \$UICACHE -p $prefix/Applications/$APPNAME"
"\$UICACHE" -p "$prefix/Applications/$APPNAME" || "\$UICACHE" -a || true
exit 0
S
  cat > "$root/DEBIAN/prerm" <<S
#!$sh
UICACHE="$prefix/usr/bin/uicache"
[ -x "\$UICACHE" ] || UICACHE=uicache
"\$UICACHE" -u "$prefix/Applications/$APPNAME" || true
exit 0
S
  chmod 755 "$root/DEBIAN/postinst" "$root/DEBIAN/prerm"

  dpkg-deb --root-owner-group -Zgzip -b "$root" "$OUT/debs/${PKG_ID}_${VERSION}_${arch}.deb"
}

build_deb rootful  ""        iphoneos-arm   /bin/sh
build_deb rootless "/var/jb" iphoneos-arm64 /var/jb/bin/sh

cd "$OUT"
dpkg-scanpackages -m debs /dev/null > Packages 2>/dev/null
gzip -9kf Packages
bzip2 -9kf Packages

{
  echo "Origin: WiFi Proxy Repo"
  echo "Label: WiFi Proxy"
  echo "Suite: stable"
  echo "Version: 1.0"
  echo "Codename: ios"
  echo "Architectures: iphoneos-arm iphoneos-arm64"
  echo "Components: main"
  echo "Description: Repo cài app WiFi Proxy (HTTP/SOCKS5 proxy qua Wi-Fi)"
  echo "MD5Sum:"
  for f in Packages Packages.gz Packages.bz2; do echo " $(md5 -q $f) $(stat -f%z $f) $f"; done
  echo "SHA256:"
  for f in Packages Packages.gz Packages.bz2; do echo " $(shasum -a 256 $f | cut -d' ' -f1) $(stat -f%z $f) $f"; done
} > Release

cat > index.html <<HTML
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>WiFi Proxy Repo</title>
<body style="font-family:-apple-system,sans-serif;max-width:560px;margin:40px auto;padding:0 16px">
<h1>WiFi Proxy Repo</h1>
<p>Thêm repo này vào Sileo:</p>
<p><a href="sileo://source/$REPO_URL" style="display:inline-block;padding:12px 18px;background:#007aff;color:#fff;border-radius:10px;text-decoration:none">Thêm vào Sileo</a></p>
<p>Hoặc nhập thủ công: <code>$REPO_URL</code></p>
</body>
HTML

echo "== Packages =="; cat Packages
