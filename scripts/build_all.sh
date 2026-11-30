#!/bin/bash
# Build MarvellW8897Kext (1.0.3) and all companion user-space switcher tools
# (marvell_fwupload, marvell_wifi_keychain, marvell_wifi_daemon, marvell-wifi, MarvellWiFi.app)
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
OUT="$ROOT/build/local"
mkdir -p "$OUT/obj"

echo "==> 1/5 Building MarvellW8897Kext.kext (1.0.3)..."
if [[ -x "$OUT/build-clt.sh" ]]; then
    bash "$OUT/build-clt.sh"
else
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    cxx=$(xcrun -f clang++)
    cc=$(xcrun -f clang)
    kernel_archives="$("$cc" -print-resource-dir)/lib/darwin"
    bundle="$OUT/MarvellW8897Kext.kext/Contents"
    mkdir -p "$bundle/MacOS" "$OUT/obj"

    python3 "$ROOT/scripts/generate_embedded_firmware.py"

    mlan_sources=(
      shim init txrx cmdevt misc cfp wmm pcie
      11n_aggr 11n_rxreorder 11n 11ac 11ax 11d 11h
      meas scan sta_ioctl sta_rx sta_tx sta_event sta_cmd sta_cmdresp join
      uap_ioctl uap_cmdevent uap_txrx
    )
    target=(-target x86_64-apple-macos15.4 -isysroot "$sdk")
    mlan_objects=()
    for name in "${mlan_sources[@]}"; do
      object="$OUT/obj/mlan_$name.o"
      "$cc" "${target[@]}" -std=gnu99 -fgnu89-inline -O2 -fno-builtin \
        -fno-stack-protector -fno-common -Wno-pointer-sign -Wno-address-of-packed-member \
        -DKERNEL -DMLAN_64BIT -DPCIE -DPCIE8897 -DSTA_SUPPORT -DUAP_SUPPORT \
        -DDEBUG_LEVEL1 '-Dfallthrough=__attribute__((fallthrough))' \
        -I "$ROOT/nxp-mwifiex/mlan" -c "$ROOT/nxp-mwifiex/mlan/mlan_$name.c" -o "$object"
      mlan_objects+=("$object")
    done
    xcrun libtool -static -o "$OUT/obj/libmlan8897.a" "${mlan_objects[@]}"

    cat > "$OUT/obj/kmod_info.c" <<'KMOD'
#include <mach/mach_types.h>
extern kern_return_t MarvellW8897_start(kmod_info_t *, void *);
extern kern_return_t MarvellW8897_stop(kmod_info_t *, void *);
extern kmod_start_func_t _start;
extern kmod_stop_func_t _stop;
KMOD_EXPLICIT_DECL(brainworks.driver.MarvellW8897, "1.0.4", _start, _stop)
__private_extern__ kmod_start_func_t *_realmain = MarvellW8897_start;
__private_extern__ kmod_stop_func_t *_antimain = MarvellW8897_stop;
__private_extern__ int _kext_apple_cc = __APPLE_CC__;
KMOD

    flags=(-mkernel -O2 -fno-common -DKERNEL -DKERNEL_PRIVATE
      -isystem "$ROOT/MacKernelSDK/Headers" -I "$ROOT/nxp-mwifiex/mlan")
    driver_objects=()
    for source in "$ROOT"/Contents/MacOS/*.cpp; do
      object="$OUT/obj/$(basename "$source" .cpp).o"
      "$cxx" "${target[@]}" "${flags[@]}" -std=gnu++20 -fapple-kext \
        -fno-exceptions -fno-rtti -nostdinc++ -c "$source" -o "$object"
      driver_objects+=("$object")
    done
    for source in "$ROOT/Contents/MacOS/MarvellW8897KextMain.c" "$OUT/obj/kmod_info.c"; do
      object="$OUT/obj/$(basename "$source" .c).o"
      "$cc" "${target[@]}" "${flags[@]}" -std=gnu17 -c "$source" -o "$object"
      driver_objects+=("$object")
    done
    "$cxx" "${target[@]}" -mkernel -nostdlib -static -Wl,-kext,-export_dynamic \
      "${driver_objects[@]}" "$OUT/obj/libmlan8897.a" "$ROOT/MacKernelSDK/Library/x86_64/libkmod.a" \
      "$kernel_archives/libclang_rt.cc_kext.a" -o "$bundle/MacOS/MarvellW8897Kext"
    cp "$ROOT/Contents/info.plist" "$bundle/Info.plist"
fi

echo "==> 2/5 Building marvell_fwupload and marvell_wifi_keychain..."
clang++ -std=c++17 -O2 -Wall -Wextra \
    "$ROOT/local-test/marvell_fwupload.cpp" \
    "$ROOT/Contents/MacOS/MarvellW8897FirmwareProtocol.cpp" \
    -framework IOKit -framework CoreFoundation \
    -o "$OUT/marvell_fwupload"
clang -O2 -Wall -Wextra \
    "$ROOT/scripts/marvell_wifi_keychain.c" \
    -framework Security -framework CoreFoundation \
    -o "$OUT/marvell_wifi_keychain"

echo "==> 3/5 Building marvell_wifi_daemon and marvell-wifi CLI..."
swiftc -O -target x86_64-apple-macos15.0 \
    "$ROOT/scripts/marvell_wifi_daemon.swift" -o "$OUT/marvell_wifi_daemon"
swiftc -O -target x86_64-apple-macos15.0 \
    "$ROOT/scripts/marvell_wifi_ctl.swift" -o "$OUT/marvell-wifi"

echo "==> 4/5 Rendering AppIcon.icns..."
PNG1024="$OUT/AppIcon_1024.png"
ICONSET="$OUT/AppIcon.iconset"
ICNS="$OUT/AppIcon.icns"
swift "$ROOT/scripts/generate_app_icon.swift" "$PNG1024"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -z 16 16     "$PNG1024" --out "$ICONSET/icon_16x16.png"      >/dev/null
sips -z 32 32     "$PNG1024" --out "$ICONSET/icon_16x16@2x.png"   >/dev/null
sips -z 32 32     "$PNG1024" --out "$ICONSET/icon_32x32.png"      >/dev/null
sips -z 64 64     "$PNG1024" --out "$ICONSET/icon_32x32@2x.png"   >/dev/null
sips -z 128 128   "$PNG1024" --out "$ICONSET/icon_128x128.png"    >/dev/null
sips -z 256 256   "$PNG1024" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$PNG1024" --out "$ICONSET/icon_256x256.png"    >/dev/null
sips -z 512 512   "$PNG1024" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$PNG1024" --out "$ICONSET/icon_512x512.png"    >/dev/null
cp "$PNG1024"                      "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$ICNS"

echo "==> 5/5 Packaging MarvellWiFi.app..."
APP="$OUT/MarvellWiFi.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target x86_64-apple-macos15.0 -framework Cocoa \
    "$ROOT/scripts/MarvellWiFiApp.swift" -o "$APP/Contents/MacOS/MarvellWiFi"
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>MarvellWiFi</string>
    <key>CFBundleIdentifier</key>
    <string>org.marvellw8897.MarvellWiFi</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Marvell Wi-Fi</string>
    <key>CFBundleDisplayName</key>
    <string>Marvell Wi-Fi</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.3</string>
    <key>CFBundleVersion</key>
    <string>1.0.3</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"

echo "Build complete. Outputs in: $OUT"
