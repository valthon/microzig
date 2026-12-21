// The ESP backend's calls whose request structs have bitfields, which
// translate-c turns into opaque types (docs/design/zigbee-api.md table 7).
#include <ezbee/af.h>
#include <ezbee/zcl.h>

// Table 7, configure: one endpoint descriptor; `ezb_af_ep_config_t` carries
// the device version in a 4-bit field.
ezb_af_ep_desc_t microzig_zigbee_endpoint(uint8_t endpoint, uint16_t profile, uint16_t device_id, uint8_t version)
{
    ezb_af_ep_config_t config = {
        .ep_id = endpoint,
        .app_profile_id = profile,
        .app_device_id = device_id,
        .app_device_version = version & 0x0f,
    };
    return ezb_af_create_endpoint_desc(&config);
}

// Table 7, report: Report Attributes from the core's storage to one explicit
// destination, its confirmation carrying `context` (decision 4). A server
// attribute is reported to clients, a client attribute to servers.
ezb_err_t microzig_zigbee_report(const ezb_address_t *destination,
                                 uint8_t destination_endpoint,
                                 uint8_t source_endpoint,
                                 uint16_t cluster,
                                 bool to_client,
                                 uint16_t attribute,
                                 bool manufacturer_specific,
                                 uint16_t manufacturer,
                                 ezb_af_user_cnf_callback_t confirm,
                                 void *context)
{
    ezb_zcl_report_attr_cmd_t request = {0};
    request.cmd_ctrl.dst_addr = *destination;
    request.cmd_ctrl.dst_ep = destination_endpoint;
    request.cmd_ctrl.src_ep = source_endpoint;
    request.cmd_ctrl.cluster_id = cluster;
    request.cmd_ctrl.manuf_code = manufacturer_specific ? manufacturer : EZB_ZCL_STD_MANUF_CODE;
    request.cmd_ctrl.fc.manuf_specific = manufacturer_specific ? 1 : 0;
    request.cmd_ctrl.fc.direction = to_client ? 1 : 0;
    request.cmd_ctrl.fc.dis_default_rsp = 1;
    request.cmd_ctrl.cnf_ctx.cb = confirm;
    request.cmd_ctrl.cnf_ctx.user_ctx = context;
    request.payload.attr_id = attribute;
    return ezb_zcl_report_attr_cmd_req(&request);
}
