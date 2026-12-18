/* ESP32-C3 TRM v1.4 §§3.3, 9.6. The region excludes the bootloader reservation. */
SECTIONS {
  .rtc.noinit ORIGIN(RTC_FAST) (NOLOAD) : ALIGN(16) {
    __c3_rtc_start = .;
    KEEP(*(.rtc.noinit.c3_sleep_record))
    KEEP(*(.rtc.noinit .rtc.noinit.*))
    . = ALIGN(16);
    __c3_rtc_end = .;
  } > RTC_FAST
}
__c3_rtc_layout = ORIGIN(RTC_FAST);
ASSERT(DEFINED(__c3_deep_sleep_startup), "C3 RTC layout requires the deep sleep HAL")
ASSERT(__c3_rtc_end <= ORIGIN(RTC_FAST) + LENGTH(RTC_FAST), "C3 retained RTC data exceeds its region")
