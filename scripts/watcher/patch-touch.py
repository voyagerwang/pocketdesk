#!/usr/bin/env python3
"""
[INPUT]: 已完成首次 idf.py build、managed_components 里已下载的 esp_lcd_touch_spd2010 1.0.0。
[OUTPUT]: 让组件适配 IDF 新版 i2c_master 驱动的读路径，并给按芯片返回长度读取加上越界保护。
[POS]: 首次构建后运行一次再重新编译；可重复执行，已改过的源码不会重复修改。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
"""
import argparse
from pathlib import Path

COMPONENT = 'espressif__esp_lcd_touch_spd2010'
SOURCE = 'esp_lcd_touch_spd2010.c'

ANCHORS = [
    # 写命令走注入的设备句柄，不再经过 panel_io，避免与读争用总线。
    (
        '#define i2c_write(data_p, len)      ESP_RETURN_ON_ERROR(esp_lcd_panel_io_tx_param(tp->io, -1, data_p, len), TAG, "Tx failed");',
        '#define i2c_write(data_p, len)      ESP_RETURN_ON_ERROR(i2c_master_transmit(watcherTouchDevice, (data_p), (len), 100), TAG, "Tx failed");',
    ),
    # 读之前用一个 0x00 前导字节承担旧驱动的“写地址后读回”，地址仍由驱动自动发送。
    (
        '#define i2c_read(data_p, len)       ESP_RETURN_ON_ERROR(esp_lcd_panel_io_rx_param(tp->io, 0, data_p, len), TAG, "Rx failed");',
        '''static esp_err_t watcher_touch_read(void *buf, size_t len)
{
    if (watcherTouchDevice == NULL) return ESP_ERR_INVALID_STATE;
    /* 芯片报告没有剩余数据时长度为 0，这不是错误，直接视为读完。 */
    if (len == 0) return ESP_OK;
    /* 旧驱动读之前会先写一次设备地址再 repeated start 读回。新驱动不支持 0 长度写，
       这里用一个 0x00 前导字节承担同样的前置；地址仍由驱动自动发送，不要放进缓冲区。 */
    uint8_t lead = 0x00;
    return i2c_master_transmit_receive(watcherTouchDevice, &lead, 1, (uint8_t*)buf, len, 100);
}

#define i2c_read(data_p, len)       ESP_RETURN_ON_ERROR(watcher_touch_read((data_p), (len)), TAG, "Rx failed");''',
    ),
    # 芯片返回的剩余长度直接用于读取会写爆 32 字节缓冲。
    (
        '''    i2c_write(&sample_data[0], 2);
    esp_rom_delay_us(200);
    i2c_read(&sample_data[0], tp_hdp_status->next_packet_len);''',
        '''    i2c_write(&sample_data[0], 2);
    esp_rom_delay_us(200);
    size_t remain = tp_hdp_status->next_packet_len;
    if (remain > sizeof(sample_data)) remain = sizeof(sample_data);
    i2c_read(&sample_data[0], remain);''',
    ),
]

INCLUDE_ANCHOR = '#include "esp_lcd_touch.h"'
INCLUDE_PATCH = ('#include "esp_lcd_touch.h"\n#include "driver/i2c_master.h"\n\n'
                 '/* 由 touch.cc 初始化时注入，用于按旧驱动语义读取 */\n'
                 'i2c_master_dev_handle_t watcherTouchDevice = NULL;')


def patch(build_dir: Path) -> None:
    path = build_dir / 'managed_components' / COMPONENT / SOURCE
    if not path.exists():
        raise SystemExit(f'找不到组件源码 {path}，请先完成一次 idf.py build')
    source = path.read_text()

    if 'watcherTouchDevice = NULL' not in source:
        if source.count(INCLUDE_ANCHOR) != 1:
            raise SystemExit('组件头文件锚点变化，需要人工确认')
        source = source.replace(INCLUDE_ANCHOR, INCLUDE_PATCH)

    for old, new in ANCHORS:
        if new in source:
            continue
        if source.count(old) != 1:
            raise SystemExit(f'组件接口变化，锚点出现 {source.count(old)} 次：{old[:60]}')
        source = source.replace(old, new)

    path.write_text(source)
    print(f'已适配 {path}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('build_dir', type=Path, nargs='?',
                        default=Path.home() / 'esp/watcher-185')
    patch(parser.parse_args().build_dir)
