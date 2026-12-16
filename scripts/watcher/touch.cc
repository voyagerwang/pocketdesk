/**
 * [INPUT]: Watcher 的独立 I2C1、SPD2010 触点和已初始化的共用液晶复位线。
 * [OUTPUT]: 抬手区分横向翻页、下滑返回和中心轻触确认，串口仅报告驱动与手势。
 * [POS]: 触控失败不阻塞原有旋钮和小智启动，不复位液晶屏。
 * [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
 */
#include "config.h"
#include "driver/i2c_master.h"
#include "esp_lcd_panel_io.h"
#include "esp_lcd_touch_spd2010.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "esp_rom_sys.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include <cstdlib>

extern void watcherPage(int);
extern bool watcherPress(bool);
// 组件按旧驱动语义读取所需的设备句柄，由这里注入。
extern "C" i2c_master_dev_handle_t watcherTouchDevice;
static esp_lcd_touch_handle_t touch;

static bool setupTouch() {
    i2c_master_bus_config_t busConfig{};
    busConfig.i2c_port = BSP_TOUCH_I2C_NUM;
    busConfig.sda_io_num = BSP_TOUCH_I2C_SDA;
    busConfig.scl_io_num = BSP_TOUCH_I2C_SCL;
    busConfig.clk_source = I2C_CLK_SRC_DEFAULT;
    busConfig.glitch_ignore_cnt = 7;
    busConfig.flags.enable_internal_pullup = true;
    i2c_master_bus_handle_t bus;
    if (i2c_new_master_bus(&busConfig, &bus) != ESP_OK) return false;
    if (i2c_master_probe(bus, ESP_LCD_TOUCH_IO_I2C_SPD2010_ADDRESS, 100) != ESP_OK) return false;

    i2c_device_config_t devConfig{};
    devConfig.dev_addr_length = I2C_ADDR_BIT_LEN_7;
    devConfig.device_address = ESP_LCD_TOUCH_IO_I2C_SPD2010_ADDRESS;
    devConfig.scl_speed_hz = 100000;
    // 保持 ACK 检查：关掉后芯片无响应也会「读成功」，读到的是总线上的垃圾数据，
    // 反而掩盖真实故障。
    if (i2c_master_bus_add_device(bus, &devConfig, &watcherTouchDevice) != ESP_OK) return false;

    esp_lcd_panel_io_i2c_config_t ioConfig = ESP_LCD_TOUCH_IO_I2C_SPD2010_CONFIG();
    // 读已由 watcherTouchDevice 按旧驱动语义完成，panel_io 只承载写命令。
    ioConfig.scl_speed_hz = 100000;
    esp_lcd_panel_io_handle_t io;
    if (esp_lcd_new_panel_io_i2c(bus, &ioConfig, &io) != ESP_OK) return false;
    esp_lcd_touch_config_t config{};
    config.x_max = DISPLAY_WIDTH;
    config.y_max = DISPLAY_HEIGHT;
    config.rst_gpio_num = GPIO_NUM_NC;
    config.int_gpio_num = GPIO_NUM_NC;
    return esp_lcd_touch_new_i2c_spd2010(io, &config, &touch) == ESP_OK;
}

void watcherTouchStart() {
    xTaskCreate([](void*) {
        if (!setupTouch()) {
            ESP_LOGW("pd_touch", "unavailable");
            vTaskDelete(nullptr);
            return;
        }
        ESP_LOGI("pd_touch", "ready");
        bool down = false;
        int x0 = 0, y0 = 0, dx = 0, dy = 0;
        uint32_t failures = 0;
        for (;;) {
            vTaskDelay(pdMS_TO_TICKS(25));
            uint16_t x, y;
            uint8_t count = 0;
            if (esp_lcd_touch_read_data(touch) != ESP_OK) {
                down = false;
                if (++failures % 200 == 1) ESP_LOGW("pd_touch", "read failed x%u", (unsigned)failures);
                continue;
            }
            esp_lcd_touch_point_data_t point{};
            if (esp_lcd_touch_get_data(touch, &point, &count, 1) == ESP_OK && count) {
                x = point.x; y = point.y;
                if (!down) { down = true; x0 = x; y0 = y; ESP_LOGI("pd_touch", "down %u,%u", x, y); }
                dx = x - x0;
                dy = y - y0;
            } else if (down) {
                down = false;
                ESP_LOGI("pd_touch", "up dx=%d dy=%d", dx, dy);
                if (abs(dx) > 65 && abs(dx) > abs(dy)) watcherPage(dx < 0 ? 1 : -1);
                else if (dy > 65) watcherPage(0);
                else if (abs(dx) < 18 && abs(dy) < 18 && abs(x0-206) < 100 && abs(y0-206) < 100) {
                    watcherPress(false);
                } else continue;
                ESP_LOGI("pd_touch", "swipe");
            }
        }
    }, "pd_touch", 4096, nullptr, 3, nullptr);
}
