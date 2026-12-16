#!/usr/bin/env python3
"""
[INPUT]: 干净的上游小智 v1.8.5 源码目录、Mac 私网地址和本地独立配对密钥。
[OUTPUT]: 私有构建目录、板端接入点、配对头和默认配置，不执行刷写。
[POS]: 固件变更仅作用于新副本，上游接入点变化时拒绝构建。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
"""
import argparse
import ipaddress
import os
from pathlib import Path
import secrets
import shutil


def replace(path, anchor, value):
    source = path.read_text()
    if source.count(anchor) != 1:
        raise ValueError(f"上游接口变化 {path.name} {anchor}")
    path.write_text(source.replace(anchor, value))


def prepare(source, out, host, key):
    if not host.is_private or host.is_loopback or host.is_unspecified:
        raise ValueError("需要 Mac 局域网 IPv4 地址")
    if 'set(PROJECT_VER "1.8.5")' not in (source / 'CMakeLists.txt').read_text():
        raise ValueError("仅适配 v1.8.5")
    os.umask(0o077)
    shutil.copytree(source, out, ignore=shutil.ignore_patterns('.git', 'build', 'managed_components', 'sdkconfig'))
    main = out / 'main'
    board = main / 'boards/sensecap-watcher'
    cpp = board / 'sensecap_watcher.cc'
    audio = main / 'audio/audio_service.cc'
    # 定制测试槽必须保留另一槽原始小智，仍允许服务端配对与时间同步。
    replace(main / 'ota.h', 'bool HasNewVersion() { return has_new_version_; }',
            'bool HasNewVersion() { return false; }')
    for filename in ('watcher.cc', 'touch.cc', 'face.h'):
        shutil.copyfile(Path(__file__).with_name(filename), board / filename)
    replace(cpp, '#define TAG "sensecap_watcher"', '''#define TAG "sensecap_watcher"
extern void watcherStart();
extern void watcherVolume(int);
extern void watcherPage(int);
extern void watcherToggle();
extern void watcherTouchStart();
extern bool watcherRotate(bool);
extern bool watcherPress(bool);''')
    replace(cpp, 'void OnKnobRotate(bool clockwise) {', '''void OnKnobRotate(bool clockwise) {
        if (watcherRotate(clockwise)) { power_save_timer_->WakeUp(); return; }''')
    replace(cpp, 'codec->SetOutputVolume(new_volume);',
            'codec->SetOutputVolume(new_volume); watcherVolume(new_volume);')
    display = main / 'display/lcd_display.cc'
    replace(display, 'settings.GetString("theme", "light")', '"dark"')
    display.write_text(display.read_text().replace('buffer(width_, 0xFFFF)', 'buffer(width_, 0)', 1))
    replace(cpp, 'app.ToggleChatState();', 'if (!watcherPress(false)) app.ToggleChatState();')
    anchor = 'iot_button_register_cb(btns, BUTTON_LONG_PRESS_START'
    replace(cpp, anchor, '''button_event_args_t triple{};
        triple.multiple_clicks.clicks = 3;
        iot_button_register_cb(btns, BUTTON_MULTIPLE_CLICK, &triple, [](void*, void* arg) {
            static_cast<SensecapWatcher*>(arg)->power_save_timer_->WakeUp();
            watcherToggle();
        }, this);
        iot_button_register_cb(btns, BUTTON_DOUBLE_CLICK, nullptr, [](void*, void* arg) {
            static_cast<SensecapWatcher*>(arg)->power_save_timer_->WakeUp();
            watcherPress(true);
        }, this);
        ''' + anchor)
    replace(cpp, '        InitializeCamera();', '''        InitializeCamera();
        watcherStart();
        watcherTouchStart();''')
    replace(audio, 'void AudioService::AudioInputTask() {', '''extern bool watcherRecording();
extern void watcherSamples(const int16_t*, size_t);
void AudioService::AudioInputTask() {''')
    replace(audio, 'pdFALSE, pdFALSE, portMAX_DELAY);', 'pdFALSE, pdFALSE, pdMS_TO_TICKS(40));')
    anchor = '/* Used for audio testing in NetworkConfiguring mode by clicking the BOOT button */'
    replace(audio, anchor, '''if (watcherRecording()) {
            std::vector<int16_t> pcm;
            if (ReadAudioData(pcm, 16000, 160)) watcherSamples(pcm.data(), pcm.size());
            else vTaskDelay(pdMS_TO_TICKS(10));
            continue;
        }
        if (!bits) continue;
        ''' + anchor)
    replace(main / 'idf_component.yml', 'dependencies:\n',
            'dependencies:\n  espressif/esp_lcd_touch_spd2010: ==1.0.0\n')
    # 仅供 ESP-Hi 和 EchoEar 的两个组件已从仓库撤下。
    for dep in ('image_player: ==1.1.0~1', 'esp_emote_gfx: ^1.0.0'):
        replace(main / 'idf_component.yml', '  espressif2022/' + dep + '\n', '')
    key.parent.mkdir(parents=True, exist_ok=True)
    if not key.exists():
        with key.open('xb') as handle:
            handle.write(secrets.token_bytes(32))
    secret = key.read_bytes()
    if len(secret) != 32 or key.stat().st_mode & 0o077:
        raise ValueError("密钥必须是权限 0600 的 32 字节文件")
    values = ','.join(map(str, secret))
    (board / 'watcher_private.h').write_text(
        f'constexpr char watcherHost[] = "{host}";\nconstexpr unsigned char watcherSecret[32] = {{{values}}};\n')
    (out / 'watcher.defaults').write_text('''CONFIG_BOARD_TYPE_SENSECAP_WATCHER=y
CONFIG_ESPTOOLPY_FLASHSIZE_32MB=y
CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions/v1/32m.csv"
CONFIG_BOOTLOADER_CACHE_32BIT_ADDR_QUAD_FLASH=y
CONFIG_ESPTOOLPY_FLASH_MODE_AUTO_DETECT=n
CONFIG_IDF_EXPERIMENTAL_FEATURES=y
CONFIG_FREERTOS_HZ=1000
CONFIG_MBEDTLS_GCM_C=y
''')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('source', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('host', type=ipaddress.IPv4Address)
    parser.add_argument('--key', type=Path, default=Path.home() / 'Library/Application Support/VoiceDeck/watcher.key')
    args = parser.parse_args()
    prepare(args.source, args.out, args.host, args.key)
