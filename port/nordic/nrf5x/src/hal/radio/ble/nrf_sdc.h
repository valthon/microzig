#include <mpsl.h>
#include <mpsl_clock.h>
#include <mpsl_ecb.h>
#include <mpsl_temp.h>
// mpsl_timeslot.h is deferred until BLE and IEEE 802.15.4 coexistence support.
#include <sdc.h>
#include <sdc_hci.h>
#include <sdc_hci_cmd_controller_baseband.h>
#include <sdc_hci_cmd_info_params.h>
#include <sdc_hci_cmd_le.h>
#include <sdc_hci_cmd_link_control.h>
#include <sdc_hci_cmd_status_params.h>
#include <sdc_hci_evt.h>
#include <sdc_soc.h>

// Zig 0.17.1 generates an `addresses` method alias for the HCI command.
// Rename the flexible array member during translation to avoid that collision.
#define addresses static_addresses
#include <sdc_hci_vs.h>
#undef addresses
