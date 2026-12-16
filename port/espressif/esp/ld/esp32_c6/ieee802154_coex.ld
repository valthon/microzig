/* Claim the portable coexistence archive leaves before flash text. */
SECTIONS
{
  .ram.ieee802154.coex : ALIGN(16)
  {
    *(.text.esp_coex_ieee802154_*_pti_set .text.coex_ieee802154_pti_get .text.coex_pti_get)
    *(.text.hal_set_IEEE802154_*_pti)
    *(.text.esp_coex_ieee802154_coex_break_notify .text.hal_ieee802154_coex_break_notify)
    *(.text.wifi_log)
    /* Foreground dispatch, configuration and lifecycle run with flash
     * available. Slot 29 enters dispatch_interrupt directly. */
    *(.text.hal.radio.ieee802154.wire.frame.fcs)
    *(.text.hal.radio.ieee802154.portable_mac.park_route_fault
      .text.hal.radio.ieee802154.portable_mac.process_bits
      .text.hal.radio.ieee802154.portable_mac.ParkSample.quiet
      .text.hal.radio.ieee802154.portable_mac.Executor*.capture_park_evidence
      .text.hal.radio.ieee802154.portable_mac.Executor*.restore_in_time)
    *(.text.interrupt_encoding.type_from_bits
      .text.__zig_is_named_enum_value_interrupt_encoding.Type)
    /* Checked BLE mbuf pool alignment helpers. */
    *(.text.mem.alignForward* .text.mem.alignBackward* .text.mem.isValidAlignGeneric*
      .text.math.isPowerOfTwo*)
    *(.text.debug.no_panic.* .text.no_panic.*
      .text.riscv32_common.fence .text.riscv32_common.interrupt.globally_enabled)
    *(.text.hal.radio.callback_context.in_isr .text.hal.rtos.in_isr
      .text.hal.radio.coex.is_in_isr
      .text.hal.radio.osi.is_from_isr .text.hal.radio.osi.task_yield_from_isr
      .text.hal.radio.osi.wifi_int_disable .text.hal.radio.osi.wifi_int_restore
      .text.hal.radio.osi.pair_queue_send .text.hal.radio.osi.queue_send_from_isr
      .text.hal.radio.osi.queue_msg_waiting .text.hal.radio.osi.task_ms_to_tick
      .text.hal.radio.coex.SemaphoreCallbacks*.give_from_isr
      .text.hal.radio.coex.SemaphoreCallbacks*.take_from_isr
      .text.hal.radio.ble.controller.Core*.push
      .text.hal.radio.ble.controller.Core*.receive_*
      .text.hal.radio.ble.controller.Core*.blob_putchar)
    *(.adv_fast_execute_code_iram1 .adv_fast_execute_code_iram1.*)
    *(.text.r_ble_hci_trans_buf_free .text.r_os_mbuf_copydata .text.r_os_mbuf_free_chain
      .text.r_ble_ll_utils_calc_window_widening .text.r_ble_lll_sleep_rm_timer
      .text.r_ble_phy_sleep_related_etm_check .text.r_ble_rtc_wake_up_cpu_*
      .text.r_hal_timer_start_at .text.r_hal_timer_stop
      .text.r_os_mbuf_free.part.*
      .text.r_ble_ll_mem_memblock_*_cb .text.r_ble_ll_mem_msys_alloc_check
      .text.r_ble_ll_mem_msys_update*
      .text.r_os_mbuf_ctrl_mbuf_cnt_decrease
      .text.r_ble_ll_customize_peer_sca_get .text.r_ble_lll_sleep_rtc_workaround_is_enabled)
    /* The BLE heap layout places the shared radio heap and its vtable before
     * this fragment. Keep the IRQ allocation route and its optional helpers here. */
    *(.text.hal.radio.shared_heap.callback_allocator* .text.hal.radio.shared_heap.route*
      .text.mem.Allocator.noAlloc .text.mem.Allocator.noFree .text.mem.Alignment.*)
    *(.text.coex_schm_status_bit_set .text.coex_schm_status_bit_clear
      .text.coex_schm_status_change .text.coex_schm_is_loop_allowed .text.coex_schm_change_phase)
    *(.text.ieee802154_txon_delay_set .text.coex_hw_timer_*)
    *(.text.coex_wifi_request .text.coex_status_get .text.coex_event_duration_get .text.coex_core_event_duration_get)
    *(.text.hal.radio.osi.coex_wifi_request .text.hal.radio.osi.coex_wifi_release
      .text.hal.radio.osi.coex_status_get .text.hal.radio.osi.coex_pti_get .text.hal.radio.osi.coex_event_duration_get)
    *(.text.hal.radio.reset_permitted* .text.hal.radio.ieee802154_admission.Admission.reset_permitted*)
  } > IRAM
}
