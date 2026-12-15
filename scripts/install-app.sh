#!/bin/zsh
# [INPUT]: phone-import.zsh 打包 MTP，收纳可选的本机投屏助手，依赖 Swift/AppKit/WebKit、Sources、Web、Resources/Info.plist、AppIcon.icns 与米家 JSON 桥接、公开规格网络缓存、最小设备能力策略、一次温湿度读取及可选依赖安装脚本。 [OUTPUT]: 安装并启动 ~/Applications/PocketDesk.app。 [POS]: scripts 的本机打包入口。 [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIR="$(mktemp -d)"
BUILD_APP="$TEMP_DIR/PocketDesk.app"
INSTALL_DIR="$HOME/Applications"
INSTALL_APP="$INSTALL_DIR/PocketDesk.app"
trap 'rm -rf "$TEMP_DIR"' EXIT

# TLS 材料迁移：SecureTransport 现在直接从 DER 装配内存身份（不进钥匙串），需要派生副本。
# 已有身份只派生、绝不重新签发——重签会让手机已信任的 CA 与已授权的传感器权限全部作废。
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
source "$ROOT_DIR/scripts/phone-import.zsh"
swiftc "${phone_flags[@]}" "$ROOT_DIR"/Sources/*.swift -o "$BUILD_APP/Contents/MacOS/VoiceDeck" -framework AppKit -framework WebKit -framework Network -framework CoreImage -framework Carbon -Xlinker -sectcreate -Xlinker __CGPreLoginApp -Xlinker __cgpreloginapp -Xlinker /dev/null
cp "$ROOT_DIR/Resources/Info.plist" "$BUILD_APP/Contents/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$BUILD_APP/Contents/Resources/AppIcon.icns"
# 复制目录：优先 ditto（保留扩展属性与资源分支）；受限/沙箱环境下 ditto 会在写自己的
# .BC.T_* 临时文件时被拒（Operation not permitted），退回 cp -R，否则本地打包永远装不成。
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
# 神经音色桥脚本必须随包走：只装 App 不拷这个文件，DesktopVoiceTTS.ready 就是 false，
# 声音会静默退回系统音色（机械感），而且在控制台只表现为一句“音色服务不可用”。
mkdir -p "$BUILD_APP/Contents/Resources/TTS"
cp "$ROOT_DIR/scripts/tts-say.py" "$BUILD_APP/Contents/Resources/TTS/tts-say.py"
# 打包自检：缺少随包 TTS 脚本必须当场失败。
[ -f "$BUILD_APP/Contents/Resources/TTS/tts-say.py" ] || { echo "打包缺少 TTS 脚本，音色会退回系统音色" >&2; exit 1; }
# 固定 designated requirement，避免每次本地重编译都因 CDHash 改变而丢失辅助功能授权。
# 这是本机开发签名策略；正式分发时应替换为 Apple Developer ID 签名。
mkdir -p "$BUILD_APP/Contents/Helpers"
# --- 本机投屏助手：桌面原件可更新，重装时保留已收纳的副本 ---
for helper in 安卓投屏 影视投屏; do
  for base in "$HOME/Desktop" "$INSTALL_APP/Contents/Helpers"; do
    if [[ -d "$base/$helper.app" ]]; then
      dest="$BUILD_APP/Contents/Helpers/$helper.app"
      copy_tree "$base/$helper.app" "$dest"
      codesign --force --sign - "$dest"
      break
    fi
  done
done
xcrun clang -fobjc-arc -Wall -Wextra -framework Foundation -framework IOKit "$ROOT_DIR/Helpers/HeadsetOptionMapping/main.m" -o "$BUILD_APP/Contents/Helpers/HeadsetOptionMapping"
"$BUILD_APP/Contents/Helpers/HeadsetOptionMapping" --self-test
codesign --force --sign - --identifier dev.voicedeck.headset-option-mapping "$BUILD_APP/Contents/Helpers/HeadsetOptionMapping"
codesign --force --sign - --requirements '=designated => identifier "dev.voicedeck.app"' "$BUILD_APP"
launchctl bootout "gui/$(id -u)/dev.voicedeck.app" 2>/dev/null || true
rm -rf "$INSTALL_APP"
copy_tree "$BUILD_APP" "$INSTALL_APP"
# 清理历史更名遗留的安装目录（Voice Deck / Pocket Deck）。
if [ "$INSTALL_DIR/Voice Deck.app" != "$INSTALL_APP" ]; then rm -rf "$INSTALL_DIR/Voice Deck.app"; fi
if [ "$INSTALL_DIR/Pocket Deck.app" != "$INSTALL_APP" ]; then rm -rf "$INSTALL_DIR/Pocket Deck.app"; fi
# open 对已经在运行的应用只会把它激活，不会换成刚装进去的新二进制——
# 不先退出旧实例，改完的代码永远跑不起来（"我改了却没变化"的根源就在这）。
# 进程名取可执行文件 VoiceDeck（与 app 名 PocketDesk 不同，历史遗留）。
if pgrep -x VoiceDeck >/dev/null 2>&1; then
  echo "Quitting running VoiceDeck…"
  pkill -x VoiceDeck || true
  # 等端口释放：退得不够干净时新进程会绑不上 46387，白装一次。
  sleep 1.5
fi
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
