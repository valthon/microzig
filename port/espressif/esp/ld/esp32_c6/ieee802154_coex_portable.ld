/* Only portable 802.15.4 image-boot targets include this script. LLVM emits
 * jump tables and anonymous constants outside their functions' IRAM sections.
 * Keep this image's constants resident, including compiler-generated tables.
 * The app descriptor remains in its ordinary flash-mapped segment. */
SECTIONS
{
  .ram.ieee802154.const : ALIGN(16)
  {
    /* Keep task-side Wi-Fi management constants and the software AES tables
     * used by flash-resident WPA routines in the flash mapping. */
    *(EXCLUDE_FILE (*libnet80211.a:ieee80211_scan.o
                    *libnet80211.a:ieee80211_ioctl.o
                    *libnet80211.a:ieee80211_he.o
                    *libnet80211.a:ieee80211_hostap.o
                    *libnet80211.a:ieee80211_twt.o
                    *libnet80211.a:ieee80211_ftm.o
                    *libwpa_supplicant.a:aes-internal.c.obj) .rodata*)
    *(.srodata*)
  } > IRAM
}
