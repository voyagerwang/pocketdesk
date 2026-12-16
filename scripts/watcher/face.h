/**
 * [INPUT]: LVGL 9、板载普惠字体、连接与交互状态、音量峰值和限时回执。
 * [OUTPUT]: 412 像素圆屏的常驻操作界面，真实声压条、计时、页签和下一步提示。
 * [POS]: 仅在 LVGL 定时器内绘制，原生小智对话期间让出整个图层。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
#pragma once
#include "lvgl.h"
#include <mutex>
#include <algorithm>
LV_FONT_DECLARE(font_puhui_30_4);

namespace face {
static std::atomic<int> peak{0};
static std::atomic<uint32_t> started{0}, previewUntil{0};
static std::atomic<bool> pending{false};
static std::mutex gate;
static std::string message;
static uint32_t expires;
static lv_obj_t *root, *ring, *brand, *title, *hint, *detail, *bars[7], *dots[4];
static int lastMode = -1;
static std::string lastText;

static void show(const std::string& value, uint32_t duration = 3500) {
    std::lock_guard<std::mutex> lock(gate);
    message = value;
    expires = millisNow() + duration;
}
static bool preview() { return previewUntil && int32_t(previewUntil.load() - millisNow()) > 0; }

static lv_obj_t* block(lv_obj_t* parent, int width, int height, int radius, uint32_t color) {
    auto obj = lv_obj_create(parent);
    lv_obj_remove_style_all(obj);
    lv_obj_remove_flag(obj, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_size(obj, width, height);
    lv_obj_set_style_radius(obj, radius, 0);
    lv_obj_set_style_bg_color(obj, lv_color_hex(color), 0);
    lv_obj_set_style_bg_opa(obj, LV_OPA_COVER, 0);
    return obj;
}

static lv_obj_t* label(int y, int width, uint32_t ink, bool small = false) {
    auto obj = lv_label_create(root);
    lv_obj_set_width(obj, width);
    lv_obj_set_style_text_font(obj, small ? &lv_font_montserrat_14 : &font_puhui_30_4, 0);
    lv_obj_set_style_text_color(obj, lv_color_hex(ink), 0);
    lv_obj_set_style_text_align(obj, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_long_mode(obj, LV_LABEL_LONG_SCROLL_CIRCULAR);
    lv_obj_align(obj, LV_ALIGN_CENTER, 0, y);
    lv_label_set_text(obj, "");
    return obj;
}

static void create() {
    root = block(lv_layer_top(), 412, 412, 0, 0x08111f);
    lv_obj_center(root);
    ring = block(root, 392, 392, LV_RADIUS_CIRCLE, 0x08111f);
    lv_obj_center(ring);
    lv_obj_set_style_border_width(ring, 3, 0);
    brand = label(-147, 215, 0x76e4ce, true);
    lv_obj_set_style_text_letter_space(brand, 2, 0);
    title = label(-97, 300, 0xf3f7ff);
    for (int i = 0; i < 7; ++i) {
        bars[i] = block(root, 13, 16, 7, 0x76e4ce);
        lv_obj_align(bars[i], LV_ALIGN_CENTER, (i-3)*23, -14);
    }
    hint = label(68, 330, 0xf3f7ff);
    detail = label(111, 276, 0xaebed3);
    for (int i = 0; i < 4; ++i) {
        dots[i] = block(root, 9, 9, 5, 0x364456);
        lv_obj_align(dots[i], LV_ALIGN_CENTER, (i-1)*25-12, 155);
    }
}
static void render(lv_timer_t*) {
    if (!idle()) {
        if (root && lastMode >= 0) { lv_obj_add_flag(root, LV_OBJ_FLAG_HIDDEN); lastMode = -1; }
        return;
    }
    if (!root) create();
    const bool rec = recording.load(), connected = online.load();
    const int p = connected ? page.load() : 0;
    const int mode = p + 4*int(rec) + 8*int(connected) + 16*int(preview()) + 32*int(pending.load());
    auto now = millisNow();
    std::string text;
    {
        std::lock_guard<std::mutex> lock(gate);
        if (int32_t(expires - now) > 0) text = message;
    }
    if (rec) text = std::to_string((now - started.load()) / 1000) + " s";
    if (mode == lastMode && !rec && text == lastText) return;
    if (lastMode < 0) lv_obj_remove_flag(root, LV_OBJ_FLAG_HIDDEN);
    constexpr uint32_t palette[] = {0xffbc75,0x6cdcca,0x87baff,0xc4a4ff};
    constexpr int heights[] = {24,48,72,96,72,48,24};
    auto accent = lv_color_hex(palette[p]);
    if (mode != lastMode) {
        lv_obj_set_style_border_color(ring, accent, 0);
        lv_obj_set_style_text_color(brand, accent, 0);
        lv_label_set_text(brand, connected ? "POCKETDESK" : "MAC OFFLINE");
        for (int i=0; i<4; ++i) {
            lv_obj_set_width(dots[i], i == p ? 20 : 9);
            lv_obj_set_style_bg_color(dots[i], i == p ? accent : lv_color_hex(0x364456), 0);
        }
        for (auto bar : bars) lv_obj_set_style_bg_color(bar, accent, 0);
    }
    if (mode != lastMode || lastText != text) {
        lv_label_set_text(title, rec ? (p == 3 ? "小 E 正在听" : "正在听写") : kPageNames[p]);
        lv_label_set_text(hint, rec ? "单击结束" : pending ? "正在识别" : !text.empty() ? text.c_str() :
            p == 0 ? "单击对话" : p == 1 ? "单击听写" : p == 2 ? "单击听写" : "单击提问");
        lv_label_set_text(detail, rec ? text.c_str() : pending ? "请稍候" : p == 0 ? "滚轮调音量" :
            preview() ? "单击切换" : p == 1 ? "双击小 E" : "左右滑动切页");
    }
    int amplitude = std::min(100, peak.exchange(0) / 35);
    for (int i=0; i<7; ++i) {
        int h = heights[i];
        if (rec) h = 14 + amplitude * (50 + ((now/100+i*3)%6)*10) / 100;
        lv_obj_set_height(bars[i], h);
        lv_obj_set_style_bg_opa(bars[i], 130 + (3-abs(i-3))*40, 0);
    }
    lastMode = mode;
    lastText = text;
}
}
