#!/bin/zsh
# [INPUT]: phone-import.zsh 打包 MTP，依赖 Swift/AppKit/WebKit、Sources、Web、Resources/Info.plist、AppIcon.icns、米家 JSON 桥接与已安装的本机投屏助手。 [OUTPUT]: 保留投屏助手，重装并启动 ~/Applications/PocketDesk.app。
# [POS]: scripts 的本机安全重装入口（替代 install-app.sh 中触发 safe-delete 的 rm -rf 整目录删除）。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d)"
BUILD_APP="$TEMP_DIR/PocketDesk.app"
INSTALL_DIR="$HOME/Applications"
INSTALL_APP="$INSTALL_DIR/PocketDesk.app"
trap 'rm -rf "$TEMP_DIR" 2>/dev/null || true' EXIT

# TLS 材料迁移：从现有 p12 派生 DER（仅当缺失时）
TLS_DIR="$HOME/Library/Application Support/VoiceDeck/tls"
if [[ -e "$TLS_DIR/server.p12" && ( ! -e "$TLS_DIR/server-key.der" || ! -e "$TLS_DIR/server-cert.der" ) ]]; then
  echo 'Deriving TLS DER material from the existing identity…'
  umask 077
  openssl pkcs12 -in "$TLS_DIR/server.p12" -nocerts -nodes -passin "file:$TLS_DIR/password" 2>/dev/null \
    | openssl rsa -outform DER -out "$TLS_DIR/server-key.der" 2>/dev/null
  openssl pkcs12 -in "$TLS_DIR/server.p12" -clcerts -nokeys -passin "file:$TLS_DIR/password" 2>/dev/null \
    | openssl x509 -outform DER -out "$TLS_DIR/server-cert.der" 2>/dev/null
fi

mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources" "$INSTALL_DIR"
# 从快照编译：本机有别的进程会在编译途中重写 Sources，直接指向源目录会让 swiftc 报
# “input file was modified during the build”并整轮失败。
mkdir -p "$TEMP_DIR/Sources"
cp "$ROOT_DIR"/Sources/*.swift "$TEMP_DIR/Sources/"
source "$ROOT_DIR/scripts/phone-import.zsh"
swiftc "${phone_flags[@]}" "$TEMP_DIR"/Sources/*.swift -o "$BUILD_APP/Contents/MacOS/VoiceDeck" -framework AppKit -framework WebKit -framework Network -framework CoreImage -framework Carbon -Xlinker -sectcreate -Xlinker __CGPreLoginApp -Xlinker __cgpreloginapp -Xlinker /dev/null
cp "$ROOT_DIR/Resources/Info.plist" "$BUILD_APP/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$BUILD_APP/Contents/Resources/AppIcon.icns"
copy_tree() {
  local src="$1" dst="$2"
  if ditto "$src" "$dst" 2>/dev/null; then return 0; fi
  rm -rf "$dst"
  cp -R "$src" "$dst"
}
copy_tree "$ROOT_DIR/Web" "$BUILD_APP/Contents/Resources/Web"
mkdir -p "$BUILD_APP/Contents/Resources/Mijia"
cp "$ROOT_DIR/scripts/mijia-bridge.py" "$BUILD_APP/Contents/Resources/Mijia/mijia-bridge.py"
cp "$ROOT_DIR/scripts/mijia-network.py" "$BUILD_APP/Contents/Resources/Mijia/mijia-network.py"
cp "$ROOT_DIR/scripts/mijia-policy.py" "$BUILD_APP/Contents/Resources/Mijia/mijia-policy.py"
cp "$ROOT_DIR/scripts/mijia-sensor.py" "$BUILD_APP/Contents/Resources/Mijia/mijia-sensor.py"
cp "$ROOT_DIR/scripts/setup-mijia.sh" "$BUILD_APP/Contents/Resources/Mijia/setup-mijia.sh"
mkdir -p "$BUILD_APP/Contents/Resources/TTS"
cp "$ROOT_DIR/scripts/tts-say.py" "$BUILD_APP/Contents/Resources/TTS/tts-say.py"
# 打包自检：缺少随包 TTS 脚本必须当场失败。
[ -f "$BUILD_APP/Contents/Resources/TTS/tts-say.py" ] || { echo "打包缺少 TTS 脚本，音色会退回系统音色" >&2; exit 1; }
mkdir -p "$BUILD_APP/Contents/Helpers"
# 本机投屏助手是用户已安装的功能原件：安全重装只换主程序，不能让旧 App 移入废纸篓后把助手一并带走。
for helper in 安卓投屏 影视投屏; do
  for base in "$HOME/Desktop" "$INSTALL_APP/Contents/Helpers"; do
    if [[ -d "$base/$helper.app" ]]; then
      copy_tree "$base/$helper.app" "$BUILD_APP/Contents/Helpers/$helper.app"
      codesign --force --sign - "$BUILD_APP/Contents/Helpers/$helper.app"
      break
    fi
  done
done
xcrun clang -fobjc-arc -Wall -Wextra -framework Foundation -framework IOKit "$ROOT_DIR/Helpers/HeadsetOptionMapping/main.m" -o "$BUILD_APP/Contents/Helpers/HeadsetOptionMapping"
"$BUILD_APP/Contents/Helpers/HeadsetOptionMapping" --self-test
codesign --force --sign - --identifier dev.voicedeck.headset-option-mapping "$BUILD_APP/Contents/Helpers/HeadsetOptionMapping"
codesign --force --sign - --requirements '=designated => identifier "dev.voicedeck.app"' "$BUILD_APP"

# Stop launchd ownership before replacing the bundle to prevent respawn during installation.
launchctl bootout "gui/$(id -u)/dev.voicedeck.app" 2>/dev/null || true
# 退出旧实例（进程名是 VoiceDeck，与 app 名不同）
if pgrep -x VoiceDeck >/dev/null 2>&1; then
  echo "Quitting running VoiceDeck…"
  pkill -x VoiceDeck || true
  sleep 1.5
fi

# 旧安装移到废纸篓，而非 rm -rf 整目录（避免触发本机 safe-delete 批量删除确认）
if [ -e "$INSTALL_APP" ]; then
  echo "Moving old install to Trash…"
  mv "$INSTALL_APP" "$HOME/.Trash/PocketDesk-$(date +%s).app" 2>/dev/null || true
fi
copy_tree "$BUILD_APP" "$INSTALL_APP"

# 清理历史更名遗留（同样移到废纸篓）
if [ -e "$INSTALL_DIR/Voice Deck.app" ]; then mv "$INSTALL_DIR/Voice Deck.app" "$HOME/.Trash/Voice Deck-$(date +%s).app" 2>/dev/null || true; fi
if [ -e "$INSTALL_DIR/Pocket Deck.app" ]; then mv "$INSTALL_DIR/Pocket Deck.app" "$HOME/.Trash/Pocket Deck-$(date +%s).app" 2>/dev/null || true; fi

# 耳机辅助服务与 App 服务一起在这步注册；这一步失败过（launchctl 已存在 exit 5）会把 App 一起留在停机状态，
# 所以失败不再是致命的：耳机辅助服务允许缺失，App 必须起来。
if ! python3 "$ROOT_DIR/scripts/install-headset-services.py"; then
  echo "耳机辅助服务注册失败，继续启动 App" >&2
fi
DOMAIN="gui/$(id -u)"
if ! launchctl print "$DOMAIN/dev.voicedeck.app" >/dev/null 2>&1; then
  launchctl bootstrap "$DOMAIN" "$HOME/Library/LaunchAgents/dev.voicedeck.app.plist" 2>/dev/null || true
fi
# launchd starts the app; do not race it with a second LaunchServices launch.
echo "Installed and started: $INSTALL_APP"
