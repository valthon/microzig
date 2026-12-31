/* Only portable 802.15.4 coexistence targets include this. It goes inside a
 * SECTIONS block, for the ESP32-C6 after ieee802154_coex_strings.ld. */
  /* Keep Zig jump tables and anonymous constants resident. */
  .ram.ieee802154.const : ALIGN(16)
  {
    /* Keep task-side Wi-Fi management constants and the software AES tables
     * used by flash-resident WPA routines in the flash mapping. From
     * ieee80211_input.o on, the members place no code in RAM and no
     * RAM-resident section refers to their constants, so only
     * flash-resident code reads them. OpenThread runs from flash as a
     * whole. */
    *(EXCLUDE_FILE (*libopenthread-core.a:*
                    *libnet80211.a:ieee80211_scan.o
                    *libnet80211.a:ieee80211_ioctl.o
                    *libnet80211.a:ieee80211_he.o
                    *libnet80211.a:ieee80211_hostap.o
                    *libnet80211.a:ieee80211_twt.o
                    *libnet80211.a:ieee80211_ftm.o
                    *libnet80211.a:ieee80211_input.o
                    *libnet80211.a:ieee80211_timer.o
                    *libnet80211.a:wl_offchan.o
                    *libnet80211.a:ieee80211_phy.o
                    *libnet80211.a:ieee80211_supplicant.o
                    *libnet80211.a:ieee80211_nvs.o
                    *libpp.a:hal_debug.o
                    *libregulatory.a:esp_wifi_regulatory.c.obj
                    *libwpa_supplicant.a:aes-internal.c.obj) .rodata*)
    *(.srodata*)
  } > IRAM
