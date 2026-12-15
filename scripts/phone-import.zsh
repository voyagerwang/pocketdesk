# [INPUT]: 安装脚本的暂存目录与已固定摘要的 Apple Silicon Homebrew 依赖
# [OUTPUT]: phone_flags 编译参数、应用私有动态库和许可
# [POS]: 两个打包入口共享，运行时不依赖 Homebrew
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
phone_flags=()
prepare_phone_import() {
  [[ "$(uname -m)" == arm64 ]] || return 0
  local cache="$HOME/Library/Caches/PocketDesk/mtp" deps="$TEMP_DIR/mtp" libs="$BUILD_APP/Contents/Frameworks"
  local package hash archive library
  mkdir -p "$cache" "$deps" "$libs"
  for package in libmtp libusb; do
    case "$package" in
      libmtp) hash=6bd6b1027d7491cce853f34578cfecad1645e95c5002619c51f28e261122b7ba ;;
      libusb) hash=184daaa6108f0a56eb72c58cc4124dbbb0b54a655632dffdf8334569d71e2a34 ;;
    esac
    archive="$cache/$package.tar.gz"
    if ! echo "$hash  $archive" | shasum -a 256 -c - >/dev/null 2>&1; then
      curl -fsSL --max-time 90 -H 'Authorization: Bearer QQ==' "https://ghcr.io/v2/homebrew/core/$package/blobs/sha256:$hash" -o "$archive"
    fi
    echo "$hash  $archive" | shasum -a 256 -c -
    tar -xf "$archive" -C "$deps"
    cp "$deps/$package"/*/COPYING "$BUILD_APP/Contents/Resources/$package-LICENSE"
  done
  cp "$deps/libmtp"/*/lib/libmtp.9.dylib "$deps/libusb"/*/lib/libusb-1.0.0.dylib "$libs/"
  cp "$deps/libmtp"/*/include/libmtp.h "$deps/"
  echo 'module PhoneMTP [system] { header "libmtp.h" export * }' > "$deps/module.modulemap"
  chmod u+w "$libs"/*.dylib
  install_name_tool -change @@HOMEBREW_PREFIX@@/opt/libusb/lib/libusb-1.0.0.dylib @loader_path/libusb-1.0.0.dylib "$libs/libmtp.9.dylib"
  for library in "$libs"/*.dylib; do
    install_name_tool -id "@executable_path/../Frameworks/${library:t}" "$library"
    codesign --force --sign - "$library"
  done
  phone_flags=(-I "$deps" "$libs/libmtp.9.dylib")
}
prepare_phone_import
