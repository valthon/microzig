//! The ESP backend's descriptor registration (docs/design/zigbee-api.md
//! table 7, configure): the device, endpoint, cluster and attribute
//! descriptors for one declared device, built through `Core`, the core's
//! descriptor calls. The backend passes the `ezb_*` functions; the host tests
//! pass a recording fake, so every failure point runs without the core archive.
const c = @import("c");
const dev = @import("../device.zig");
const map = @import("map.zig");

/// `Core` declares, with the `ezb_*` signatures (`af.h`, `zcl_desc.h`,
/// `zcl_common.h`): `create_device_desc`, `free_device_desc`,
/// `device_add_endpoint_desc`, `device_desc_register`, `create_endpoint_desc`
/// (endpoint, profile, device id, version), `free_endpoint_desc`,
/// `endpoint_add_cluster_desc`, `create_cluster_desc` (comptime cluster id and
/// side), `free_cluster_desc`, `cluster_get_attr_desc`,
/// `cluster_remove_attr_desc`, `create_attr_desc`, `free_attr_desc`,
/// `cluster_add_attr_desc`, `attr_desc_get_type`, `attr_desc_get_access`,
/// `attr_desc_set_access`, `attr_desc_set_value`, `read_attr_value`, and
/// `log_failure(comptime format, args)`.
///
/// Ownership (table 9b, R7): each descriptor is the backend's from its
/// `create_*` until an add to its parent or the device's registration
/// succeeds, and only then the parent's or the stack's; a free frees the
/// descriptor and every one added to it. So a failure frees the outermost
/// descriptor still the backend's, and nothing else.
pub fn Registration(comptime Core: type, comptime device: dev.Device) type {
    const records = map.records(device);
    const slot_len = blk: {
        var len: usize = 8;
        for (records) |record| len = @max(len, record.len);
        break :blk len;
    };

    return struct {
        /// The values handed to the core at registration, in case it keeps
        /// the pointer rather than a copy.
        var storage: [records.len][slot_len]u8 align(8) = undefined;

        /// On failure nothing of the device stays allocated: a failed
        /// `ezb_af_device_desc_register` leaves the device unregistered (R7).
        pub fn register() error{Failure}!void {
            const device_desc = Core.create_device_desc() orelse return error.Failure;
            errdefer Core.free_device_desc(device_desc);
            comptime var first: usize = 0;
            inline for (device.endpoints) |ep| {
                const endpoint_desc = try build_endpoint(ep, first);
                check(Core.device_add_endpoint_desc(device_desc, endpoint_desc)) catch {
                    Core.free_endpoint_desc(endpoint_desc);
                    return error.Failure;
                };
                inline for (comptime dev.instances(ep)) |ci| first += ci.values.len;
            }
            try check(Core.device_desc_register(device_desc));
        }

        /// One endpoint with every declared cluster added, or nothing left allocated.
        fn build_endpoint(comptime ep: dev.Endpoint, comptime first: usize) error{Failure}!c.ezb_af_ep_desc_t {
            const endpoint_desc = Core.create_endpoint_desc(ep.id, @backingInt(ep.profile), ep.device_id, ep.device_version) orelse return error.Failure;
            errdefer Core.free_endpoint_desc(endpoint_desc);
            comptime var index = first;
            inline for (comptime dev.instances(ep)) |ci| {
                const cluster_desc = try build_cluster(ci, index);
                index += ci.values.len;
                check(Core.endpoint_add_cluster_desc(endpoint_desc, cluster_desc)) catch {
                    Core.free_cluster_desc(cluster_desc);
                    return error.Failure;
                };
            }
            return endpoint_desc;
        }

        /// One cluster descriptor with every declared value set, or nothing
        /// left allocated. One descriptor per role: a mask with both roles
        /// stops the core on an assertion (table 9).
        fn build_cluster(comptime ci: dev.ClusterInstance, comptime first: usize) error{Failure}!c.ezb_zcl_cluster_desc_t {
            const cluster_desc = Core.create_cluster_desc(ci.cluster.id, ci.side) orelse return error.Failure;
            errdefer Core.free_cluster_desc(cluster_desc);
            inline for (first..first + ci.values.len) |index| try add_value(cluster_desc, records[index], &storage[index]);
            return cluster_desc;
        }

        /// Sets a declared value on the descriptor: an attribute the core
        /// created takes the value and the declared access, and must have
        /// the declared type; others are added with the declared type and
        /// access. A string is created at its declared capacity, then set.
        /// An attribute descriptor added to `cluster_desc` is the cluster's,
        /// freed with it.
        fn add_value(cluster_desc: c.ezb_zcl_cluster_desc_t, comptime record: map.Record, slot: *align(8) [slot_len]u8) error{Failure}!void {
            const manufacturer = record.key.manufacturer orelse c.EZB_ZCL_STD_MANUF_CODE;
            // `check_identity` at run time: a standard attribute the core
            // created with a manufacturer-specific record's id, undeclared,
            // would share its name in the callbacks without a code.
            if (record.key.manufacturer != null and Core.cluster_get_attr_desc(cluster_desc, record.key.attribute, c.EZB_ZCL_STD_MANUF_CODE) != null) {
                Core.log_failure("cluster 0x{x:0>4} attribute 0x{x:0>4}: the core has a standard attribute with this id", .{ record.key.cluster, record.key.attribute });
                return error.Failure;
            }
            var value: [slot_len]u8 align(8) = undefined;
            if (!Core.read_attr_value(&value, record.initial.ptr, record.data_type)) return error.Failure;
            if (Core.cluster_get_attr_desc(cluster_desc, record.key.attribute, manufacturer)) |existing| {
                if (record.placeholder == null) {
                    // The core checks a peer's write against its descriptor's
                    // type and access, not the declaration's.
                    const core_type = Core.attr_desc_get_type(existing);
                    if (core_type != record.data_type) {
                        Core.log_failure("cluster 0x{x:0>4} attribute 0x{x:0>4}: declared type 0x{x:0>2}, the core's is 0x{x:0>2}", .{ record.key.cluster, record.key.attribute, record.data_type, core_type });
                        return error.Failure;
                    }
                    try check(Core.attr_desc_set_access(existing, map.core_access(Core.attr_desc_get_access(existing), record.access)));
                    return check(Core.attr_desc_set_value(existing, &value));
                }
                // The core's own string storage may be shorter than ours.
                if (Core.cluster_remove_attr_desc(cluster_desc, record.key.attribute, manufacturer)) |removed| Core.free_attr_desc(removed);
            }
            const first = record.placeholder orelse record.initial;
            if (!Core.read_attr_value(slot, first.ptr, record.data_type)) return error.Failure;
            // A custom cluster's attributes too: `custom.h`'s add functions
            // are this create and add, and keep the created descriptor when
            // the add fails (R7).
            const attr_desc = Core.create_attr_desc(record.key.attribute, record.data_type, record.access, manufacturer, slot) orelse return error.Failure;
            check(Core.cluster_add_attr_desc(cluster_desc, attr_desc)) catch {
                Core.free_attr_desc(attr_desc);
                return error.Failure;
            };
            if (record.placeholder == null) return;
            const added = Core.cluster_get_attr_desc(cluster_desc, record.key.attribute, manufacturer) orelse return error.Failure;
            try check(Core.attr_desc_set_value(added, &value));
        }

        fn check(result: c.ezb_err_t) error{Failure}!void {
            if (result != c.EZB_ERR_NONE) {
                Core.log_failure("ESP Zigbee setup error {d}", .{result});
                return error.Failure;
            }
        }
    };
}
