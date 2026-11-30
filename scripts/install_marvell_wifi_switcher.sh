#!/bin/bash
set -euo pipefail

if (( EUID != 0 )); then
    printf '请使用 sudo 运行此安装脚本。\n' >&2
    exit 2
fi

ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
BUILD="$ROOT/build/local"
SCRIPTS="$ROOT/scripts"

for f in \
    "$BUILD/marvell_fwupload" \
    "$BUILD/marvell_wifi_keychain" \
    "$BUILD/marvell_wifi_daemon" \
    "$BUILD/marvell-wifi" \
    "$SCRIPTS/org.marvellw8897.autojoin.plist" \
    "$SCRIPTS/org.marvellw8897.menubar.plist"; do
    [[ -e "$f" ]] || { printf '缺少构建产物：%s\n' "$f" >&2; exit 2; }
done
[[ -d "$BUILD/MarvellWiFi.app" ]] || { printf '缺少 MarvellWiFi.app\n' >&2; exit 2; }

AGENT_DIR='/Library/Application Support/MarvellW8897'
DAEMON_PLIST='/Library/LaunchDaemons/org.marvellw8897.autojoin.plist'
LABEL='org.marvellw8897.autojoin'

/usr/bin/install -d -o root -g wheel -m 700 "$AGENT_DIR"

if /bin/launchctl print "system/$LABEL" >/dev/null 2>&1; then
    /bin/launchctl bootout "system/$LABEL" 2>/dev/null || true
    /bin/sleep 1
fi

# Migrate legacy System Keychain password using the original binary (same CDHash ACL) if possible
LEGACY_KC="$ROOT/../MarvellW8897/build/local/marvell_wifi_keychain"
if [[ ! -f "$AGENT_DIR/credentials.json" && -x "$LEGACY_KC" && -r "$AGENT_DIR/ssid" ]]; then
    LEGACY_SSID=$(/usr/bin/head -n 1 "$AGENT_DIR/ssid" | /usr/bin/tr -d '\r\n')
    if [[ -n "$LEGACY_SSID" ]]; then
        /usr/bin/install -o root -g wheel -m 700 "$LEGACY_KC" "$AGENT_DIR/marvell_wifi_keychain"
        if LEGACY_PW=$("$AGENT_DIR/marvell_wifi_keychain" read "$LEGACY_SSID" 2>/dev/null); then
            if [[ -n "$LEGACY_PW" ]]; then
                /usr/bin/python3 -c '
import json, os, sys
path, ssid = sys.argv[1], sys.argv[2]
pw = sys.stdin.read().rstrip("\r\n")
if 8 <= len(pw.encode("utf-8")) <= 63:
    with open(path, "w", encoding="utf-8") as f:
        json.dump({ssid: pw}, f, ensure_ascii=False, indent=2)
    os.chmod(path, 0o600)
' "$AGENT_DIR/credentials.json" "$LEGACY_SSID" <<<"$LEGACY_PW"
                /usr/sbin/chown root:wheel "$AGENT_DIR/credentials.json"
                /bin/chmod 600 "$AGENT_DIR/credentials.json"
                printf '已自动迁移原 Wi-Fi「%s」的密码。\n' "$LEGACY_SSID"
            fi
        fi
    fi
fi

/usr/bin/install -o root -g wheel -m 700 "$BUILD/marvell_fwupload" "$AGENT_DIR/marvell_fwupload"
/usr/bin/install -o root -g wheel -m 700 "$BUILD/marvell_wifi_keychain" "$AGENT_DIR/marvell_wifi_keychain"
/usr/bin/install -o root -g wheel -m 700 "$BUILD/marvell_wifi_daemon" "$AGENT_DIR/marvell_wifi_daemon"

/usr/bin/install -d -o root -g wheel -m 755 /usr/local/bin
/usr/bin/install -o root -g wheel -m 755 "$BUILD/marvell-wifi" /usr/local/bin/marvell-wifi

/usr/bin/install -o root -g wheel -m 644 "$SCRIPTS/org.marvellw8897.autojoin.plist" "$DAEMON_PLIST"
/usr/bin/plutil -lint "$DAEMON_PLIST" >/dev/null
/bin/launchctl enable "system/$LABEL"
/bin/launchctl bootstrap system "$DAEMON_PLIST"

# Install menu bar app into /Applications
/usr/bin/pkill -x MarvellWiFi 2>/dev/null || true
/bin/rm -rf /Applications/MarvellWiFi.app
/usr/bin/ditto "$BUILD/MarvellWiFi.app" /Applications/MarvellWiFi.app
/usr/sbin/chown -R root:admin /Applications/MarvellWiFi.app
/bin/chmod -R a+rX /Applications/MarvellWiFi.app

# Configure user LaunchAgent & launch menu bar app for the invoking console user
TARGET_USER="${SUDO_USER:-$(/usr/bin/stat -f '%Su' /dev/console)}"
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    TARGET_UID=$(/usr/bin/id -u "$TARGET_USER")
    TARGET_HOME=$(/usr/bin/dscl . -read "/Users/$TARGET_USER" NFSHomeDirectory | /usr/bin/awk '{print $2}')
    USER_AGENTS="$TARGET_HOME/Library/LaunchAgents"
    USER_PLIST="$USER_AGENTS/org.marvellw8897.menubar.plist"
    /bin/mkdir -p "$USER_AGENTS"
    /usr/bin/install -o "$TARGET_USER" -g staff -m 644 "$SCRIPTS/org.marvellw8897.menubar.plist" "$USER_PLIST"
    /usr/sbin/chown "$TARGET_USER:staff" "$USER_AGENTS"
    /bin/launchctl bootout "gui/$TARGET_UID/org.marvellw8897.menubar" 2>/dev/null || true
    /bin/launchctl bootstrap "gui/$TARGET_UID" "$USER_PLIST" 2>/dev/null || \
        /usr/bin/sudo -u "$TARGET_USER" /usr/bin/open -a /Applications/MarvellWiFi.app
fi

for ((i=0; i<10; i++)); do
    [[ -S /var/run/marvellw8897.sock ]] && break
    /bin/sleep 0.5
done

printf '\n✅ 安装完成！\n'
printf '  - 后台服务: org.marvellw8897.autojoin (已保留原已保存 Wi-Fi)\n'
printf '  - 菜单栏 App: /Applications/MarvellWiFi.app (已设置为登录自启)\n'
printf '  - 命令行工具: marvell-wifi (支持 status / scan / connect / disconnect / list / forget)\n\n'
/usr/local/bin/marvell-wifi status || true
