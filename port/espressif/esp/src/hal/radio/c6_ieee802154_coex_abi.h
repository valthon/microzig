#include <stdbool.h>
#include <stdint.h>

/* ESP-IDF v6.1.1 esp_phy/include/esp_private/btbb.h and
 * esp_phy/src/phy_common.c, ieee802154/driver/esp_ieee802154_dev.c. */
void bt_bb_v2_init_cmplx(int print_version);
void phy_param_track_tot(bool en_wifi, bool en_ble_154);
uint32_t bt_bb_get_cur_rx_info(void);
void ieee802154_txon_delay_set(void);

/* ESP-IDF v6.1.1 bt/controller/esp32c6/bt.c. */
void coex_hw_timer_set(uint8_t idx, uint8_t src, uint8_t pti, uint32_t latency, uint32_t periodic);
void coex_hw_timer_enable(uint8_t idx);
void coex_hw_timer_disable(uint8_t idx);

typedef struct {
    uint32_t magic;
    uint32_t version;
    void (*wifi_sleep)(bool sleep);
    int (*priority)(bool *low, bool *high);
    void (*schm_status_bit_set)(uint32_t type, uint32_t status);
    void (*schm_status_bit_clear)(uint32_t type, uint32_t status);
} c6_ble_coex_funcs_t;

#define C6_BLE_COEX_MAGIC 0xfadebeadU
#define C6_BLE_COEX_VERSION 0x00010006U
