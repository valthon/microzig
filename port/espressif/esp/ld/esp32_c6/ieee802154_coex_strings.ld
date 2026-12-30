  /* The pinned archives also emit non-log strings for assertions and
   * tables. Retain every string pool referenced by resident code/data,
   * except formats passed only to wifi_log. Keep its own formats and
   * pp_post's failure format so the masked walk needs no exception. */
  .ram.ieee802154.strings : ALIGN(4)
  {
    /* Unqualified pools have resident table or code relocations. */
    *libpp.a:*(.rodata.str1.4)
    /* RF lifecycle functions also mask interrupts. Their whole-function
     * closure includes PHY calibration and gain tracking diagnostics. */
    *libphy.a:*(.rodata.str1.4
                .rodata.phy_rfpll_cap_correct_new.str1.4 .rodata.rfpll_chgp_cal.str1.4
                .rodata.get_rfcal_rxiq_data_new.str1.4 .rodata.pbus_rx_dco_cal_1step_new.str1.4
                .rodata.rxiq_get_mis_new.str1.4 .rodata.set_rx_gain_cal_iq_new.str1.4
                .rodata.gen_rx_gain_table_new.str1.4 .rodata.phy_cal_param_track.str1.4
                .rodata.phy_rfpll_cap_track_new.str1.4 .rodata.txpwr_cal_track.str1.4
                .rodata.rfcal_pwrctrl_new.str1.4 .rodata.rfcal_txcap_loop.str1.4
                .rodata.txdc_cal_init_new.str1.4 .rodata.txdc_cal_pwdet.str1.4
                .rodata.txiq_cover_new.str1.4 .rodata.bt_get_tx_gain_new.str1.4)
    *libcoexist.a:*(.rodata.str1.4)
    *libwpa_supplicant.a:*(.rodata.str1.4)
    *libnet80211.a:ieee80211.o(.rodata.str1.4)
    *libnet80211.a:ieee80211_ht.o(.rodata.str1.4)
    *libnet80211.a:ieee80211_api.o(.rodata.str1.4)
    *libnet80211.a:wl_cnx.o(.rodata.str1.4)
    *libnet80211.a:ieee80211_sta.o(.rodata.str1.4)
    *libpp.a:pp.o(.rodata_wlog_warning.64)
    *libpp.a:pm.o(.rodata_wlog_info.15)
    *libpp.a:pp.o(.rodata_wlog_warning.25)
    *libpp.a:pm_beacon_offset.o(.rodata_wlog_error.8)
    *libpp.a:hal_he_common.o(.rodata_wlog_warning.13 .rodata_wlog_warning.14 .rodata_wlog_warning.16)
    *libpp.a:*(.rodata.lmacProcessTxopSuccess.str1.4 .rodata.pp_default_event_handler.str1.4
               .rodata.rcGetAmpduSched.str1.4)
    *libnet80211.a:*(.rodata.wifi_log.str1.4 .rodata.ieee80211_add_htcap_body.str1.4
                     .rodata.cnx_connect_to_bss.str1.4 .rodata.ieee80211_send_setup.str1.4
                     .rodata.ht_recv_action_ba_addba_response.str1.4 .rodata.sta_recv_assoc.str1.4
                     .rodata.ieee80211_sta_new_state.str1.4)
  } > IRAM

  .flash.vendor_strings : ALIGN(4)
  {
    *libpp.a:*(.rodata.*.str1.4 .rodata_wlog_*.*)
    *libnet80211.a:*(.rodata.*.str1.4 .rodata_wlog_*.*)
    *libphy.a:*(.rodata.*.str1.4)
    *libcoexist.a:*(.rodata.*.str1.4)
    *libwpa_supplicant.a:*(.rodata.*.str1.4)
    . = ALIGN(ALIGNOF(.flash.rodata));
  } > IROM

  /* Keep orphan unwind tables in the mapped segment even when the
   * ordinary flash rodata section is empty (BLE Debug images). */
  .eh_frame_hdr : { *(.eh_frame_hdr) } > IROM
  .eh_frame : { *(.eh_frame) . = ALIGN(ALIGNOF(.flash.rodata)); } > IROM

