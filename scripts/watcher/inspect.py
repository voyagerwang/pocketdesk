#!/usr/bin/env python3
"""
[INPUT]: ESP32-S3 的只读 32 MiB 整片备份。
[OUTPUT]: 分区边界、OTA 序号与应用描述，不读取或输出配网内容。
[POS]: 刷写前对照原机与构建布局，避免覆盖小智身份分区。
[PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
"""
import argparse
import struct
from pathlib import Path


def label(field):
    return field.split(b'\0')[0].decode('utf8', 'replace')


def inspect(image):
    if len(image) != 32 * 1024 * 1024:
        raise ValueError("备份长度错误")
    end = 0x9000
    for pos in range(0x8000, 0x9000, 32):
        magic, kind, subtype, start, size, name, flags = struct.unpack_from('<HBBII16sI', image, pos)
        if magic in (0xebeb, 0xffff) and pos > 0x8000:
            return
        if magic != 0x50aa or start < end or not size or start + size > len(image):
            raise ValueError("无法确认分区边界")
        end = start + size
        print(label(name), hex(start), hex(size), flags)
        if kind == 1 and subtype == 0:
            print(" OTA", [struct.unpack_from('<I', image, start + i)[0] for i in (0, 4096)])
        if kind == 0 and image[start] == 0xe9:
            desc = start + 32
            if struct.unpack_from('<I', image, desc)[0] != 0xabcd5432:
                raise ValueError("应用描述无效")
            print(" APP", *(label(image[desc+i:desc+i+32]) for i in (48, 16, 80, 112)))
    raise ValueError("分区表缺少终止符")


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    inspect(parser.parse_args().image.read_bytes())
