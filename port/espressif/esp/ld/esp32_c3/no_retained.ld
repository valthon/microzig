SECTIONS {
  .rtc_retained_requires_opt_in (INFO) : {
    KEEP(*(.rtc.noinit .rtc.noinit.*))
  }
}
ASSERT(SIZEOF(.rtc_retained_requires_opt_in) == 0,
       "C3 RTC data requires with_c3_deep_sleep on the image boot target")
