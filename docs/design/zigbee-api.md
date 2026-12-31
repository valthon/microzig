# Zigbee application API

Covers: modules/zigbee/src/zcl.zig, modules/zigbee/src/zcl/, modules/zigbee/src/device.zig, modules/zigbee/src/application.zig, modules/zigbee/src/testing.zig, modules/zigbee/src/esp_backend.zig, modules/zigbee/src/esp_backend/, modules/zigbee/src/root.zig, modules/zigbee/src/owner.zig, examples/espressif/esp/src/zigbee_node_example.zig

Status: portable layer implemented and host-tested; ESP backend implemented, its translations
host-tested, and run on ESP32-H2 and ESP32-C6 boards, where the API self-test passes with
either chip in either role
([#185](https://github.com/valthon/microzig/issues/185), AGENTS.md rule 8). The cells marked
T1–T8 rest on the ESP trial (table 9).

## Purpose

A Zig API for Zigbee applications: the device's endpoints, clusters and attributes declared as
Zig data, typed attribute access, ZCL commands in and out, commissioning, and network events. It
replaces direct use of the translated `ezb_*` calls
([zigbee.md, decision 2](zigbee.md#2-translated-c-api)), with MicroZig's naming and error
conventions and without C pointers, `callconv(.c)` callbacks or `void *` contexts in application
code.

The API is portable. Its types are the Zigbee Cluster Library's (ZCL), the Base Device
Behavior's (BDB) and the APS layer's, never a stack's: the ESP Zigbee core is its first backend,
and a later backend (ZBOSS on the nRF52840, or a Zig-native stack,
[zigbee.md](zigbee.md#options)) implements the same contract (table 7). The translated C API stays
available as `zigbee.c`, and the ESP backend leaves the core's extension points usable by it
(decision 6).

Not covered here, and reachable through `zigbee.c` meanwhile: OTA upgrade, Touchlink, Green Power,
ZDO requests (binding, discovery), finding and binding, scenes and groups beyond what the core does
on its own, attribute persistence across reboots, and per-attribute default reporting intervals.

## Code map

All paths are in `modules/zigbee/src/`. The files below other than `esp_backend.zig`,
`esp_backend/`, `root.zig` and `owner.zig` are portable: they import neither the `c` module nor an
ESP file. `root.zig` re-exports them alongside the ESP `Node`; `root.zig`, `owner.zig` and the platform files remain the ESP
package. The portable host-test module excludes those ESP package files and has no `c`
module.

- `zcl.zig`: `DataType`, `Status`, `Access`, `Attribute`, `Command`, `Cluster`, `Side`; the value
  types `String`, `Bytes`, `Utc`; `zcl.clusters` re-exported.
- `zcl/codec.zig`: ZCL wire encoding of values, command payloads and the ZCL frame header.
- `zcl/foundation.zig`: the global commands this layer builds or parses: Read Attributes
  Response, Write Attributes Response, Configure Reporting Response, Report Attributes, Default
  Response.
- `zcl/clusters.zig`: Basic, Power Configuration, Identify, On/Off, Level Control, Temperature
  Measurement, Relative Humidity Measurement.
- `device.zig`: `Device`, `Endpoint`, `ClusterInstance`; the comptime checks of table 6;
  `takes`, which commands the application takes (decision 3).
- `application.zig:Application(Backend, Handler, device)`: lifecycle, attribute access, sends,
  the commissioning policy, the event ring, and dispatch to the handler.
- `testing.zig:FakeBackend`: the contract of table 7 in memory, for host tests; it injects
  frames, confirmations, attribute changes and signals.
- `esp_backend.zig`, exported as `zigbee.esp.Backend`: the contract over `ezb_*`, routed through
  `owner.zig` as the platform layer is. `esp_backend/map.zig` holds its translations between the
  core's types and the contract's, which use no core function and so run in the host tests;
  `esp_backend/descriptors.zig` builds and registers the device's descriptors over the core
  calls it is given, so the host tests run it over a recording core; `esp_backend/glue.c` fills the two core structures with bitfields, which translated C cannot
  build.
- `root.zig` exports the above, and `Node` owns the backend as `node.backend`; `owner.zig` holds
  the backend's routing field.

```zig
const zigbee = @import("zigbee");
const zcl = zigbee.zcl;
const on_off = zcl.clusters.on_off;

const device: zigbee.Device = .{ .role = .router, .endpoints = &.{.{
    .id = 1,
    .profile = .home_automation,
    .device_id = 0x0100, // On/Off Light
    .servers = &.{
        zcl.clusters.basic.instance(.{ .manufacturer_name = .init("MicroZig"), .model_identifier = .init("light"), .power_source = .mains_single_phase }),
        zcl.clusters.identify.instance(.{}),
        on_off.instance(.{ .on_off = false }),
    },
    .clients = &.{},
}} };

const Light = struct {
    pub fn attribute_changed(light: *Light, app: *App, change: zigbee.AttributeChange) void {
        if (change.as(1, on_off.attributes.on_off)) |on| set_lamp(on);
    }
};
const App = zigbee.Application(zigbee.esp.Backend, Light, device);

// after node.init(...):
var app: App = .{};
try app.init(&node.backend, &light, .{ .stack = .{}, .commissioning = .{ .auto = .{} } });
while (true) {
    try app.process(); // node.process(), then the queued events to the handler
    sleep_until(app.next_deadline());
}
```

## Invariants

- **One context, outside the core.** Every `Application` call and every handler call runs in
  the foreground context that calls `process`. The backend's C callbacks only record events in
  `Application`'s event ring and answer the core; they fire inside `Node.process`, or inside a
  backend call the core answers synchronously (`set`, T2). The handler runs after `Node.process`
  returns, never inside a core callback, so a handler may call `set`, `send` and `commission`.
- **Declared, then fixed.** The device is a comptime value. `init` registers all of it, and
  nothing adds or removes an endpoint, cluster or attribute afterwards. Table 6's checks fail the
  build.
- **Typed at the declaration.** An attribute's Zig type follows from its ZCL data type (table 5);
  `get`, `set`, `AttributeChange.as` and command payloads are checked at comptime. Values and
  frames cross the contract in ZCL wire format only.
- **Keys are whole.** An attribute is named by (endpoint, cluster, side, attribute id,
  manufacturer code), a command by (endpoint, cluster, side, command id, manufacturer code).
- **Our own writes are not news.** `set` never produces an `attribute_changed` (T2 says how the
  ESP backend keeps this).
- **Bounded.** This layer allocates nothing. The event ring holds `Device.event_capacity`
  entries (default 24), each with a value or payload of at most `Device.max_payload_len` octets
  (default 64, at least the longest declared value). Table 3 says what happens when either bound
  is hit, per event.
- **Every send is answered.** `send` and `report` return a `SendId` and produce one `sent` per
  destination the request resolved to, each with `remaining`, the number still to come; the
  last has `remaining == 0`. `deinit` answers every outstanding destination with `.cancelled`
  before it returns. A call that returns an error produces none. If the first destination's
  submission is refused, nothing went out and the call returns `Failure`. Once any destination
  is accepted, the call returns its `SendId`; every subsequently refused destination produces
  `sent` with a local failure status and counts in `remaining` like an accepted destination.
  A send keeps its frame in its
  `sends` slot until its last confirmation, so no backend has to copy it.
- **This layer owns the frames it takes.** Every cluster-specific command on an application
  cluster is taken, never handed to the core's cluster logic. This layer answers it with the
  Default Response or the cluster's response, by the rule in table 6, echoing the request's TSN.
  When it cannot queue the command (ring full, payload over the bound) and table 6 allows a
  Default Response for the frame, it owes the peer one with `INSUFFICIENT_SPACE`, kept in `owed` (`Device.owed_capacity`, default 4) and sent
  at the end of `process`; with `owed` also full the frame is dropped and counted, and the peer's
  own retry or timeout applies.
- **Statuses keep their meaning.** `zcl.Status`, `zigbee.BdbStatus` and `zigbee.ApsStatus` hold
  the specifications' codes. A backend translates its own codes; one it cannot place becomes
  `.failure` with the original code kept in the event.

## Decisions

### 1. A comptime handler, run from an event ring

The application supplies a handler type; `Application` calls its declarations, when present:
`network`, `attribute_changed`, `command`, `zcl_response`, `report`, `sent`. A missing declaration
means ignore; a missing `command` answers `UNSUP_COMMAND`. Dispatch is resolved at comptime, as
`core/src/core/usb/configuration.zig` binds USB class handlers. `command` returns
`zcl.CommandResult`, a tagged union with `status: zcl.Status` and `responded: void`;
the latter is returned after it has sent the cluster's response with `respond`.
This keeps local control flow separate from the specification's status codes.

The backend's callbacks append to a bounded ring inside the `Application`, and `process` drains it
after the core's tasklets return. Calling the handler from inside the core's callbacks was the first
draft and was rejected: a handler's `set` or `send` would re-enter the core from its own callback.
Delivering through the ring is possible because this layer answers the commands it takes (decision
3): the core needs only "taken" or "not taken" synchronously, never the application's status.

### 2. Frames in ZCL wire format, sent through APS

Attribute values cross the contract as they appear in a Read Attributes Response. Commands go out
as whole ZCL frames (header and payload) built by `zcl/codec.zig` and handed to the backend's APS
data request (`ezb_apsde_data_request`). One send path serves every cluster, standard or not,
manufacturer-specific or not, and every global command. The ESP core's per-cluster senders
(`ezb_zcl_on_off_toggle_cmd_req`) take typed C structs, and its generic sender
`ezb_zcl_custom_cmd_req` accepts only cluster ids from 0x8000 (`custom.h`, `zcl_type.h`
`EZB_ZCL_CLUSTER_ID_MIN_CUSTOM`), so neither serves a portable send. Attribute values are converted
with the core's own `ezb_zcl_read_attr_value` and `ezb_zcl_write_attr_value`, so the backend holds
no knowledge of the core's in-memory layout (where `uint24` occupies four bytes).

### 3. Received frames: the core keeps its clusters, the application takes the rest

For each received frame and each of our endpoints it is for, the backend decides, by table 3,
whether `Application` takes it or the core processes it:

- A cluster-specific command on a cluster the endpoint declares with `.handled = .application`,
  or one the declaration lists as manufacturer-specific, is always taken: it goes to `command`,
  or to `owed` when it cannot be queued.
- Report Attributes and the global responses (Read Attributes, Write Attributes, Configure
  Reporting, Default Response) are copied to the ring and also left to the core, so its own
  requests still complete.
- Everything else is the core's: standard clusters it implements (On/Off, Level Control,
  Identify, Basic, Groups, Scenes), and global requests addressed to us (Read and Write
  Attributes, Configure Reporting, Discover), which it answers from its attribute storage.

The first rule is a function of the declaration alone, `takes(endpoint, cluster, direction,
manufacturer code, command)`, defined once from the comptime `Device` and used by both hooks
below. It reads no phase, ring or group state, so two calls with the same arguments always
agree.

**Where a frame is received (ESP).** A frame for several endpoints, sent to a group or to the
broadcast endpoint 0xff, reaches the core's raw ZCL hook once per endpoint, with that endpoint
as the destination and the endpoint's own profile in place of the frame's; the header carries
neither the group nor the 0xff (table 9b, R1–R3). Its true origin exists only in the APS data
indication, which the core hands to the application's APS indication handler
(`ezb_apsde_data_indication_handler_register`) once per frame, before any endpoint sees it. The
backend therefore uses the two hooks for two jobs:

1. **The APS indication handler delivers.** It runs once per frame. It reads the ZCL header
   from the ASDU with `zcl/codec.zig`, works out which of our declared endpoints the frame is
   for, by the core's own rule (R3):

   | APS destination | Our endpoints the frame is for |
   | --- | --- |
   | group `g` (address mode GROUP) | each declared endpoint for which `ezb_aps_group_table_is_endpoint_in_group(endpoint, g)` is true |
   | endpoint 0xff | every declared endpoint |
   | endpoint `e`, 1–240 | `e`, if declared |
   | any other endpoint (0 for ZDO, 241–254) | none |

   keeping only those whose profile equals the frame's profile, or all of them when the frame's
   profile is the wildcard 0xffff. For each endpoint left, a cluster-specific command that
   `takes` accepts, or a global frame of the second rule, goes to `Application` as one
   indication carrying the frame's origin (table 7: `Indication.origin`). The handler then
   returns false, so the core fans the frame out to its endpoints as before.
2. **The raw ZCL hook filters.** It delivers nothing. For each per-endpoint call it returns
   `takes(...)` for a cluster-specific command on a declared endpoint (true: the core skips
   that endpoint's processing, since `Application` received or owes it already), and false
   for everything else, after offering it to `raw_hook` (decision 6).

The two agree by construction. For a cluster-specific command, the handler delivers exactly
where `takes` holds and the filter skips the core exactly there; a global frame of the second
rule is delivered by the handler and always processed by the core; anything else is never
delivered and always processed. Neither hook keeps state about a frame, so no delivery has to
be matched back to its indication, and none is delivered twice.

The core looks up each endpoint of a fan-out only when that endpoint's delivery runs, the first
inside the indication and the rest from timers 0–10 ms apart (R3). The set the handler computed
is the frame's set on arrival, and that is the set `Application` receives. If a Groups command
or a `zigbee.c` call changes the group table in between, the core's later deliveries may cover
a different set; the filter's answer does not depend on it, so a newly added member is skipped
(the frame predates its membership), and a removed one is never called. The declared endpoints
cannot change after `init` (Invariants).

Frames the handler does not deliver, and frames it never sees:

- **ZDO and endpoint 0, other profiles:** no declared endpoint matches; the frame goes to the
  core untouched.
- **Duplicates and failed security:** the core rejects them before the handler runs (R2), so the
  handler sees only frames the core accepts.
- **Fragmented frames:** the handler sees the reassembled ASDU once (R2).
- **ASDU that is not a ZCL frame** (too short for its header): delivered nowhere, left to the
  core.
- **Empty ASDU:** when the core cannot allocate the handler's copy it still calls the handler,
  with no ASDU (R4). The backend counts it (`dropped_frames`) and returns false; the filter
  then drops any application command in it at each endpoint with no answer, as when the ring
  and `owed` are both full.
- **Inter-PAN frames** take a separate path in the core (`aps_handle_intrp_data_ind`) that never
  calls the APS indication handler (R2). Whether that path reaches the raw ZCL hook was not
  established; if it does, the filter drops an application command in it undelivered. Touchlink
  is out of scope (Purpose).
- **Our own frames looped back** (a group send with one of our endpoints in the group) arrive
  through the same handler and are delivered like any other, as they were through the raw hook.

Considered and rejected: recording the APS indication and matching each raw-hook delivery back
to it by content (sender, cluster, profile, TSN, command, payload). The raw hook sees the
endpoint's profile instead of a wildcard 0xffff, so such frames never match; two identical
commands to two groups that share endpoints can claim each other's records; and a bounded
record table must evict, which turns a late delivery of a frame to 0xff into an ordinary
unicast that draws a Default Response.

Attribute storage is the core's for every cluster. A `.handled = .application` cluster below
0x8000 must still be one the core can describe (it has a `ezb_zcl_*_create_cluster_desc`); its
commands are taken as above. A cluster from 0x8000 is described with
`ezb_zcl_custom_create_cluster_desc`. The backend registers its `check_value_cb`, which checks a
write against the declared range synchronously from the declaration alone, its `write_attr_cb`,
which queues `attribute_changed` for the written key, and its `cmd_disc_cb`, which lists the
commands the cluster declares from a comptime table. The core keeps one set of these handlers per
cluster id and role, and `cmd_disc_cb` is not told the endpoint, so a custom cluster declared on
several endpoints on one side must declare the same standard commands on each (table 6).

### 4. Sends are correlated by an id this layer chooses

`send` allocates a `SendId` and a ZCL transaction sequence number (TSN) from counters in
`Application`, and writes the TSN into the frame. The backend hands each APS confirmation to
`Application`, which matches it to an outstanding entry of `sends` and reports `sent` with the
`SendId`; a confirmation that matches none (one of the core's own frames, T3) is forwarded, not
reported. A backend whose core hands back a handle for each request (ZBOSS: the request's
buffer) confirms by `SendId`, which names one send by construction; so do a `report`
confirmation and a destination the backend refuses after the first. The ESP core's APS
confirmation hands back no handle, only the frame (`ezb_apsde_data_confirm_t` in `aps.h`:
destination, endpoints, cluster, profile, status and the ASDU), so the ESP backend confirms by
the frame's identity: (TSN, cluster, source endpoint, frame type, direction, manufacturer code,
command) and the destination. No two sends this layer remembers (outstanding or history) share
that identity with overlapping destinations, so a confirmation or a reply names at most one:
`send` picks a TSN that no remembered send holds, and `respond`, which must echo the request's
TSN, returns `Busy` when a remembered send has its identity and a destination that can be the
requester (the binding table, a group, a broadcast, or a unicast that may name the same device
and endpoint). A Default Response this layer sends is a global frame, so its confirmation never
matches a send, which is always cluster-specific. A send to the binding table is expanded by the backend into one APS
request per matching binding entry (`ezb_aps_bind_table_iterator_init`,
`ezb_aps_get_next_binding`), so it knows the destination count before the first confirmation (T4).

A Default Response or cluster response from a peer is reported by `zcl_response`, with the
`SendId` of the outstanding send it matches by (TSN, peer, cluster, opposite direction,
manufacturer code, command answered), or with none. For a Default Response the command answered is in its payload; for a cluster response it
is the request named by the response's `Command.response_to`, a field of the command
declarations. The core numbers its own frames from a counter of its own, so the match needs these
fields. `report` builds no frame: it expands the destination as `send` does (one request per
binding entry, so `remaining` and the ring reservation are known at the call) and calls the
core's report sender (`ezb_zcl_report_attr_cmd_req`) once per destination with an explicit
address and the `SendId` as the confirmation's `user_ctx`, so our reports and the core's
reporting engine share the core's TSN counter. The core may add other attributes configured for
consolidated reporting to the same frame (`zcl_general_cmd.h`). A ZCL request the
application sends to the same peer and cluster through `zigbee.c` can still collide with one of
ours; that is the escape hatch's limit. Every response this layer sends echoes the request's TSN.

### 5. Commissioning policy in the library

`Options.commissioning` is `.manual` or `.auto` (table 8). `.auto` runs the BDB start sequence
and retries that the ESP SDK examples and the role examples of
[#214](https://github.com/valthon/microzig/pull/214) hand-roll: initialize on start, then form and
steer (coordinator), steer (router or end device), or reopen the network for a restored
coordinator, with the retry interval and permit-join confirmation timeout of table 5b. In
`.manual`, the application's `commission` calls make every step. Both modes report the same
`network` events.

### 6. The ESP backend shares the core's single registrations

The core keeps one action handler (`ezb_zcl_core_action_handler_register`, "only one callback
handler can be registered at a time"), one raw frame hook and one APS indication handler
(`ezb_apsde_data_indication_handler_register` replaces the previous one); the backend owns all
three. It forwards every action id it does not consume to `action_hook`, every raw frame it does
not take to `raw_hook`, every APS confirmation that matches no send to `confirm_hook`, and every
APS indication to `indication_hook` before it delivers anything. `indication_hook` has the
core's own meaning: true consumes the frame, so neither `Application` nor the core sees it (the
core does not fan it out, so the raw hook never runs for it); false lets the backend deliver
and the core fan out as usual. The four are
optional fields of `zigbee.esp.Backend.Options`, which `Application.Options.backend` holds, so
the portable `application.zig` never names a C type: an explicit, ESP-only escape hatch for code
that still uses `zigbee.c`. The app-signal handler list allows many
handlers (`ezb_app_signal_add_handler`); the backend's returns false for every signal it does not
consume, so the application's own C handlers still see them.

### 7. Stack setup is a declared option, applied in the core's order

`Options.stack` holds what the examples set between `ezb_core_init` and `ezb_dev_start`: table
sizes (`ezb_config_memory`), primary and secondary channel masks, distributed security, and the
end device's timeout and keep-alive interval. The device type follows `Device.role`, and `rx_on_when_idle`
follows `Device.sleepy`. `Application.init` applies them between `ezb_core_init` (done by
`Node.init`) and `ezb_dev_start`, as `core.h` and `bdb.h` require, in the SDK examples' order
(memory, device type, rx-on-when-idle, end device timeout, keep-alive, channels, security), then
registers the device and the handlers and calls `ezb_dev_start(false)`.
The minimum join quality is not a `Stack` field. Its default accepts only parents heard at
-49 dBm or better (zigbee-esp.md), so the examples call `zigbee.c.ezb_nwk_set_min_join_lqi(20)`
between `Node.init` and `Application.init`. `ezb_core_init` restores the default (in the 2.1.1
archives its `nwk_init` is the setter's only other writer), so the call follows every `Node.init`.
An end device raises `parent_lost` only after its keep-alives have failed for the whole timeout
(`app_signals.h`, `ZDO_SIGNAL_PARENT_LOST`), and then again at every failed keep-alive while
the parent stays silent: the bench self-test shows one signal per failed keep-alive through an
outage. Nothing marks the parent answering again: after
an outage the end device kept its address and resumed polling, with no rejoin and no network
event. `Application` therefore does not coalesce them, since it could not tell a second outage
from the first: each `process` call that drains the flag delivers one `network.parent_lost`
(table 3), and an application that counts outages takes a run of them, up to the next frame it
receives or the next send the parent confirms, as one. The keep-alive interval is a sleepy end device's
long poll interval (`compat/nwk/esp_zigbee_nwk.h` maps one to the other). The core's default is a
quarter of its default timeout (`nwk.h`), and in the 2.1.1 archives that timeout is 256 minutes, so
the default interval is 64 minutes. The core sets it in `ezb_core_init` and again when the device type
changes, so the keep-alive follows the device type; `ezb_nwk_set_ed_timeout` does not change it. A parent holds a frame for a sleepy child only for its MAC transaction
persistence time (`mac.h`, `ezb_mac_get_transaction_persistence_time`), 7.68 s by default in the same
archives, so at the default interval the child loses nearly every frame sent to it. Setup therefore
refuses, at comptime, a sleepy end device without `end_device_keep_alive_ms`, and an end device that
sets `end_device_timeout` without it. An application that must notice parent loss within seconds sets
both. `Device.role` is checked at comptime against the module's `role`
build option (`zczr` holds coordinator and router, `zed` the end device).

## Design tables

This layer has no ISR and no hardware. Its shared state is between the application's calls, the
backend's synchronous callbacks from inside `Node.process`, and the handler, all in one context.

### 1. Phases

| Phase | Backend doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `uninitialized` | nothing; `Node` initialized by the application | declaration | `init` | application |
| `starting` | device registered, `ezb_dev_start` called, BDB initialization pending or running | `init` | BDB initialization succeeded: `running`; `deinit` | backend signal |
| `running` | stack started; on a network or not (`network_info`) | `starting` | `deinit` | application |
| `in_core` (inside `Node.process`) | the core runs; backend callbacks fire | `process` | `Node.process` returns | backend |
| `dispatching` (inside `process`, after `in_core`) | handler running | `process` draining the ring | ring empty | `Application` |
| `deinitialized` | `ezb_core_deinit` done; `Node.deinit` is the application's next step | `deinit` | `init` after a new `Node.init` | application |

`in_core` and `dispatching` are sub-phases of `starting` and `running`. A handler call in
`dispatching` takes the cell of the parent phase in table 4.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| attribute values | backend core: `set`, remote writes, cluster logic | `get`, the core | one context |
| `phase` | `init`, the start signal, `deinit` | every call | one context |
| `ring` (events, copied payloads) | backend callbacks (`in_core`, or inside `set` per T2) | `process` (`dispatching`) | one context; read only in `dispatching` |
| `flags` (signals of table 3 marked "flag") | backend callbacks | `process`, before the ring, in table 3's row order | one context |
| `owed` (failure Default Responses: peer, cluster, command, TSN) | backend callbacks | `process`, after `dispatching` | one context; full: frame dropped and counted |
| `ring_drops` per event kind | backend callbacks | `status` | one context |
| `setting` (attribute key `set` is writing) | `set` | backend change callback, which drops a match before it appends to the ring | one context; T2 |
| `policy` (stopped, step, `submit_at`, `permit_confirm_by` in `now_ms`, whether the network opened since the policy's steer) | the policy, from events in `dispatching` | `process`, `next_deadline` | one context |
| `request` (one recorded `commission` call) | `commission` | `process` after `dispatching` | one context; a request, never the BDB state |
| `sends` (`SendId`, TSN, cluster, direction, manufacturer code, command, source endpoint, destinations left, the frame) | `send`, `report`, confirmation callbacks | backend, `deinit` | one context; `Device.send_capacity` entries (default 4, below 256 so TSNs stay distinct); full: `send` returns `Busy` |
| `next_send_id` | `send`, `report`; `init` restarts it | same | one context; wraps |
| `next_tsn` | `send` (responses echo the request's TSN; `report` uses the core's) | `send` | one context; wraps |
| handler instance | application | `Application` | stable address until `deinit` |

### 3. Events × phases

Columns `starting` and `running` are those of the parent phase when the event arrives in
`in_core`. In `uninitialized` and `deinitialized` no backend callback is registered, so every
event is impossible there.

| Event (backend callback) | `starting` | `running` | Ring full | Payload over the bound |
| --- | --- | --- | --- | --- |
| start signal (ESP `ZDO_SIGNAL_SKIP_STARTUP`) | `.auto`: record `initialize`; `.manual`: `network.ready` | after our `factory_reset`, when the reset's `left` has not already brought it: `network.ready`; `.auto` records nothing (policy stopped) | never queued: a flag | n/a |
| BDB initialization result (`DEVICE_FIRST_START`, `DEVICE_REBOOT`) | success: to `running`, `network.started{factory_new}`; failure: `network.commissioning_failed` | after our own `initialize` (table 8): `network.started{factory_new}` or `.commissioning_failed`, phase stays `running` | flag, not ring | n/a |
| formation, steering result | impossible | `network.formed`, `.joined`, `.commissioning_failed` | flag, not ring | n/a |
| permit-join status | ignored | `network.permit_join{seconds}`; in `.auto`, a non-zero one meets the coordinator's expectation and cancels the policy's own permit join, queued or due (table 8) | latest value kept | n/a |
| our leave (`ZDO_SIGNAL_LEAVE`), parent lost | ignored | `network.left`, `.parent_lost`; after our `factory_reset`, `network.ready` follows `left` (T7: no start signal comes) | flag | n/a |
| our accepted leave failed (ESP: the Mgmt_Leave_req's result) | ignored | `network.commissioning_failed` for `leave`; the policy stays as the accepted leave left it | flag | n/a |
| device announce, child leave (`LEAVE_INDICATION`) | ignored | `network.device_announced`, `.child_left` | dropped, counted | n/a |
| attribute changed by others (`SET_ATTR_VALUE_CB_ID`, which names the attribute without a manufacturer code; `write_attr_cb` for clusters from 0x8000, with the code), as its whole key (attribute identity under "Settled by the ESP backend") | queued | queued | latest per attribute kept | key queued; value read on dispatch |
| frame for an application command (ESP: APS indication, once per endpoint it is for) | taken, `owed` `FAILURE` when the Default Response rule of table 6 allows one; `owed` is sent without the phase check of table 4, and a refused send is dropped and counted | taken, queued | taken, `owed` `INSUFFICIENT_SPACE` when table 6 allows, counted | taken, `owed` `INSUFFICIENT_SPACE` when table 6 allows, counted |
| Report Attributes, global response (ESP: APS indication, once per endpoint it is for) | queued, left to the core | queued, left to the core | dropped, counted | dropped, counted |
| raw ZCL frame, one endpoint of the core's fan-out (ESP) | `takes` true: core skips it, nothing delivered; else `raw_hook`, then the core | same | n/a: delivers nothing | n/a |
| APS indication without an ASDU (ESP: core heap exhausted) | counted in `dropped_frames`, left to the core | same | n/a | n/a |
| APS confirmation of our send | queued | queued | never dropped: a slot per destination is reserved at `send` | n/a |
| APS confirmation matching no send | `confirm_hook` | `confirm_hook` | n/a | n/a |
| other signal or action id | forwarded (decision 6) | forwarded | n/a | n/a |

Application commands are checked in this order: phase, capacity (ring and payload bound),
then payload decoding at dispatch. Thus `starting` owes `FAILURE`, capacity rejection owes
`INSUFFICIENT_SPACE`, and table 6's `MALFORMED_COMMAND` applies to successfully queued
commands whose payload fails to decode, cluster responses included. A Report Attributes or global
response whose payload does not parse as one or more of its records is not queued: it is left to
the core and never reaches the handler.

`send` refuses with `Busy` unless the ring can hold one confirmation per destination on top of
the slots already reserved, and with `TooManyDestinations` when the destinations alone exceed
`event_capacity`; a comptime check requires `event_capacity` to exceed
`Options.stack.binding_table_size` (default 16, as in #214; zero, the core's own default, is
refused so the check compares known sizes), so a `.bound` send can always succeed once the ring drains. In `process`, flags
are dispatched before ring entries. `attribute_changed` carries the key and the value read when
dispatched, which is always the current value. On a peer's Write Attributes the ESP core raises
the action after it has stored the value and does not read `out.result` (R6); the backend answers
SUCCESS. What checks a peer's write before it is stored is the peer-write rule under "Settled by
the ESP backend". Messages whose `info.status` is not SUCCESS are dropped.

### 4. Entry points × phases

| Call | `uninitialized` | `starting` | `running` | `in_core` | `deinitialized` |
| --- | --- | --- | --- | --- | --- |
| `init` | run | `Busy` | `Busy` | impossible | run on a re-initialized `Node` (a successful `init` zeroes the counters; a failed one keeps them), else `Busy` |
| `process` | no-op | run | run | impossible | no-op |
| `next_deadline` | null | min of node and policy | same | impossible | null |
| `get` | `NotStarted` | run | run | impossible | `NotStarted` |
| `set` | `NotStarted` | run | run | impossible | `NotStarted` |
| `send`, `report`, `respond` | `NotStarted` | `NotOnNetwork` | run when on a network, else `NotOnNetwork`; `Busy` when `sends` or the ring reservation is full, or (`respond`) when a remembered send has the response's identity (decision 4) | impossible | `NotStarted` |
| `commission` | `NotStarted` | table 8 | table 8 | impossible | `NotStarted` |
| `network_info` | null | null | the network, or null | impossible | null |
| `status` | zeros | run | run | impossible | last values |
| `deinit` | no-op | run | run | impossible | no-op |

`in_core` is impossible in every row because the backend calls no application code there. In
`dispatching`, each call takes its parent phase's cell, except `init`, `process` and `deinit`,
which return `Busy`. `respond` is valid only inside `command`, for the request being handled,
and returns `NoRequest` elsewhere.

Error sets: `get` returns `NotStarted` or `UnsupportedAttribute`; `set` returns `NotStarted`,
`UnsupportedAttribute`, `InvalidValue` (outside the declared range) or `Failure` (any other
status from the backend, logged with its code); `send`, `report` and `respond` return
`NotStarted`, `NotOnNetwork`, `Busy`, `TooManyDestinations`, `NoRequest` (`respond` only) or
`InvalidPayload` (`send` and `respond`: payload encoding refused, with history preserved), or
`Failure` (the backend refused the request; for `respond`, also a requester with neither a
usable short address nor an IEEE address).

### 5. ZCL data types

ZCL revision 8 (`07-5123-08`), Data Types. Types without a row are refused at comptime.
`DataType` and `Status` are non-exhaustive enums, so an unknown code from a peer still decodes.

| ZCL type (id) | Zig type | Wire |
| --- | --- | --- |
| `bool` (0x10) | `bool` | 1 octet, 0 or 1; 0xff is invalid |
| `map8`..`map64` (0x18–0x1f) | `packed struct(uN)` or `uN` | N/8 octets, little-endian |
| `uint8`..`uint64` (0x20–0x27) | `u8`, `u16`, `u24`..`u64` | N/8 octets, little-endian |
| `int8`..`int64` (0x28–0x2f) | `i8`..`i64` | N/8 octets, little-endian, two's complement |
| `enum8`, `enum16` (0x30, 0x31) | non-exhaustive `enum(u8)`, `enum(u16)` | 1 or 2 octets |
| `semi`, `single`, `double` (0x38–0x3a) | `f16`, `f32`, `f64` | IEEE 754, little-endian |
| `octstr`, `string` (0x41, 0x42) | `zcl.Bytes(n)`, `zcl.String(n)`, n ≤ 254 | length octet, then data; 0xff length is invalid |
| `octstr16`, `string16` (0x43, 0x44) | `zcl.Bytes(n)`, `zcl.String(n)` | length in 2 octets |
| `UTC` (0xe2) | `zcl.Utc` | 4 octets, seconds since 2000-01-01 |
| `clusterId`, `attribId` (0xe8, 0xe9) | `u16` | 2 octets |
| `EUI64` (0xf0) | `u64` | 8 octets, little-endian |
| `key128` (0xf1) | `[16]u8` | 16 octets |

A declared range (`min`, `max`) excludes the sentinels that several defaults are ("unknown",
"use another attribute"), so an integer or floating-point attribute's value is valid when it lies within its
range or equals its default; an attribute without a range takes every value of its type. NaN, the
non-value of the floating-point types (the ESP core's `zcl_type.h` defines
`EZB_ZCL_VALUE_SINGLE_NONE` and `EZB_ZCL_VALUE_DOUBLE_NONE` as NaN, and `pm2_5_measurement_desc.h`
declares PM2.5 MeasuredValue with a NaN default and a range of 0 to 1000), lies inside no range:
an attribute with a range takes NaN, of any sign or payload, only when its default is NaN.
Infinities meet the bounds by order. A NaN bound is refused at build time. `set`, the custom
cluster's peer-write check and a declared initial value all apply this rule.

### 5b. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| retry after a refused request or a failed BDB step | 1 s | ESP Zigbee SDK v2.1.1 examples (`alarm_timer_schedule(..., 1000)`), #214 `Commissioning.retry_ms` | policy |
| permit-join confirmation timeout | 3 s after the request is accepted or steering completes | #214 `Commissioning.permit_join_timeout_ms` | policy |
| permit-join window on a restored coordinator | 180 s, an option | SDK `on_off_light.c` `ezb_bdb_open_network(180)` | policy |
| policy clock | `Backend.now_ms`, `u32`, wraps after 49.7 days | ESP `ezb_plat_milli_alarm_get_now` | every deadline compares by wrapping subtraction |
| policy deadlines in `next_deadline` | converted to the `ClockDevice` clock as the radio's are | `root.zig:next_deadline` | a sleepy device wakes for a retry |

### 6. Spec and build-time rules

| Rule | Source | Checked by |
| --- | --- | --- |
| Endpoint ids are 1–240 and unique | Zigbee PRO R23, application framework | comptime; compile-error test |
| A cluster appears at most once per endpoint and side | ZCL 8, cluster client and server | comptime; compile-error test |
| Attribute and command keys are unique on the whole key | ZCL 8, manufacturer-specific extensions | comptime |
| Every mandatory attribute of a declared cluster has a value or a default | the cluster's chapter | comptime |
| Every cluster carries its Cluster Revision (0xfffd) from its definition | ZCL 8, global attributes | comptime: `Cluster.revision` is required |
| A value fits its declared type; a string its declared length | ZCL 8, Data Types | comptime for declarations (compile-error test); codec on receipt |
| A value lies within its declared range or equals its default; NaN only where no range is declared or the default is NaN; a bound is not NaN | ZCL 8, Data Types; ESP `zcl_type.h` | comptime for declarations; `set`; `check_value_cb` |
| Multi-octet values are little-endian | ZCL 8, Data Types | codec tests |
| A command shorter than its fields is answered `MALFORMED_COMMAND` | ZCL 8, command processing | codec and `Application` tests |
| A manufacturer-specific element carries its code in the frame control and header | ZCL 8, frame format | codec tests |
| A Default Response goes to a command we take when its status is an error, or when the request did not set Disable Default Response; never to a Default Response; never after a cluster response; never when `Indication.origin` is a group or a broadcast address; a unicast to the broadcast endpoint is a unicast for this rule, so each endpoint that takes it answers (as the ESP core and ZBOSS do) | ZCL 8, Default Response command and frame control; ZCL `075123r02ZB` 2.4.12.2 | `Application` tests |
| Device role matches the build's core archive | zigbee-esp.md decision 6 | comptime |
| Custom cluster ids for `ezb_zcl_custom_create_cluster_desc` are ≥ 0x8000 | ESP `custom.h` | comptime in the ESP backend |
| ESP backend: no two declared attributes share endpoint, cluster, side and id, and none carries manufacturer code 0x0000 (attribute identity under "Settled by the ESP backend") | ESP `custom.h` `ezb_zcl_custom_cluster_check_value_t`; `zcl_common.h` `ezb_zcl_set_attr_value_message_t`; `zcl_type.h` `EZB_ZCL_STD_MANUF_CODE` | comptime in the ESP backend; compile-error test; `configure` for an attribute the core created |
| ESP backend: below cluster 0x8000, no attribute peers can write declares a range, is a boolean, or is a string; an attribute the core created has the declared type and takes the declared access (peer writes under "Settled by the ESP backend") | R6; ESP `custom.h` `ezb_zcl_custom_cluster_check_value_t`; `zcl_desc.h` `ezb_zcl_attr_desc_get_type`, `ezb_zcl_attr_desc_set_access` | comptime in the ESP backend; compile-error test; `configure` for an attribute the core created |
| ESP backend: a cluster from 0x8000 declared on one side of several endpoints lists the same standard commands, in each direction, on every one (descriptors under "Settled by the ESP backend") | R6; ESP `custom.h` `ezb_zcl_custom_cluster_handlers_t`, `ezb_zcl_custom_cluster_disc_cmd_t` | comptime in the ESP backend; compile-error test |
| `get`, `set`, `report` name an attribute the endpoint declares with a value; `send` a command of a cluster the endpoint declares on the sending side | this design | comptime; compile-error test |
| `report` names a reportable attribute | ZCL 8, attribute access | comptime; compile-error test |
| A command's longest encoding fits `Device.max_payload_len`; send/respond require the frame header plus the command's own longest payload to fit 255 bytes | table 3's bound | comptime; compile-error test |
| `Stack.binding_table_size` is non-zero and below `Device.event_capacity`; `router_permit_join` only for a router; `end_device_keep_alive_ms` only for an end device, shorter than `end_device_timeout` when both are set, and required for a sleepy end device and for an end device that sets `end_device_timeout` | table 3; table 8; decision 7 | comptime; compile-error test |

### 7. Backend contract

Every call runs in the foreground; callbacks run only inside `Node.process`. ESP names are the
core 2.1.1 headers'. ZBOSS names marked † are from `ncs-zigbee` v2.0.0's ZCL headers; the rest
are the ZBOSS API names that backend's own design will check against its headers.

| Contract | Meaning | ESP core | ZBOSS |
| --- | --- | --- | --- |
| `configure(stack, device)` | stack setup in order, then register the device | decision 7; `ezb_af_*`, `ezb_zcl_*_create_cluster_desc`, `ezb_zcl_custom_*` | `ZB_AF_REGISTER_DEVICE_CTX` over tables generated from `Device` |
| `start()` | begin BDB | `ezb_dev_start(false)` | `zboss_start_no_autostart` |
| `commission(request)` | submit one request | `ezb_bdb_start_top_level_commissioning`, `ezb_bdb_open_network`, `ezb_bdb_close_network`, `ezb_bdb_reset_via_local_action`; `leave` as `ezb_zdo_nwk_mgmt_leave_req` to our own address | `bdb_start_top_level_commissioning`, `zb_bdb_close_network`, `zb_bdb_reset_via_local_action`, `zb_zdo_mgmt_leave_req` |
| `read_attribute(key, out)` | wire-format value | `ezb_zcl_get_attr_desc`, `ezb_zcl_attr_desc_get_value`, `ezb_zcl_write_attr_value` | `zb_zcl_get_attr_desc_manuf_a`† |
| `write_attribute(key, wire)` | local write, reported per the reporting table | `ezb_zcl_read_attr_value`, `ezb_zcl_set_attr_value(..., false)` | `zb_zcl_set_attr_val_manuf`† |
| `send(frame, destination, tsn)` | one APS data request per resolved destination; first submission refused: `Failure`, no events; after any acceptance: return `SendId`, with a local-failure `sent` for each refused destination, counted in `remaining` | `ezb_apsde_data_request`; bindings via `ezb_aps_bind_table_iterator_init`, `ezb_aps_get_next_binding` | `zb_apsde_data_request` |
| `report(key, destination, send_id)` | Report Attributes from the core's storage | `ezb_zcl_report_attr_cmd_req`, `user_ctx` = `SendId` | `zb_zcl_send_report_attr_command` |
| `network_info()` | role, short address, PAN, extended PAN, channel | `ezb_get_short_address`, `ezb_get_panid`, `ezb_get_extended_panid`, `ezb_get_current_channel` | `zb_get_short_address`, `zb_get_pan_id`, `zb_get_extended_pan_id`, `zb_get_current_channel` |
| `now_ms()` | policy clock | `ezb_plat_milli_alarm_get_now` | `ZB_TIMER_GET` (beacon intervals) converted to milliseconds with `ZB_TIME_BEACON_INTERVAL_TO_MSEC` |
| event: signal | table 3 rows 1–7 | `ezb_app_signal_add_handler`; the leave's failure from `ezb_zdo_nwk_mgmt_leave_req`'s callback | `zboss_signal_handler` |
| event: attribute changed | key only | action `SET_ATTR_VALUE_CB_ID`; custom clusters' `write_attr_cb` | device callback `ZB_ZCL_SET_ATTR_VALUE_CB_ID`, and `ZB_ZCL_SET_MODIFY_ATTR_VALUE_CB`† for remote writes |
| event: received frame, taken or not | one indication per our endpoint the frame is for: the whole ZCL frame, the source, the endpoint, the cluster, and `origin` | delivered from `ezb_apsde_data_indication_handler_register` (once per frame, returns false); `ezb_zcl_raw_command_handler_register` only filters, true where `takes` holds (decision 3) | `zb_af_set_data_indication` (true consumes); origin from the indication's APS frame control and destination address |
| event: APS confirmation | the request's `SendId` where the core hands back a handle; else TSN, cluster, source endpoint, frame type, direction, manufacturer code, command (read from the confirmed ASDU); destination, APS status | `ezb_apsde_data_confirm_handler_register` (T3), by the ASDU | the request buffer's callback, by `SendId` |
| event: custom write check | synchronous, from the declaration | `check_value_cb` | `zb_zcl_add_cluster_handlers`† check-value |

DRIVER_DESIGN.md §7, for this contract:

- **Correlation:** decision 4.
- **Buffer lifetime:** the backend copies a received frame or value into the ring before its
  callback returns; the handler's view is valid until it returns. On ESP the ASDU the APS
  indication handler sees is the core's temporary copy, freed when the handler returns (R4), so
  each per-endpoint indication's payload is copied into its ring entry inside the handler. A
  sent frame stays in its `sends` slot until its last confirmation, whether or not the backend
  copies it.
- **Event completeness:** one ring entry per occurrence for frames and confirmations; attribute
  changes coalesce to the latest per key (table 3).
- **Notification:** none: `process` drains the ring until empty each time.
- **Argument rules:** a group destination has no endpoint; a broadcast uses endpoint 0xff unless
  given; `.bound` ignores the destination endpoint. The profile id is the source endpoint's.
  Frames rely on network-layer security, which the stack always applies; APS security
  (`SECURITY_ENABLED`) is not set, because it needs an application link key with each peer. A
  unicast sets APS acknowledgement (`ACK_TX`); a group or broadcast cannot. The radius is the stack default (0).
- **Unavailable:** table 4.
- **Same meaning across backends:** the statuses are the specifications'; a `sent` status is the
  APS confirm status, which means end-to-end delivery for a unicast (acknowledged) and only
  local transmission for a group or broadcast.

### 8. Commissioning

| Request | `.manual` | `.auto`, `starting` | `.auto`, `running` |
| --- | --- | --- | --- |
| `initialize` | submit | `Busy` (the policy's) | `Busy`, or submit while the policy is stopped (restarts it) |
| `form` (coordinator only, else `Unsupported`) | submit | `Busy` | `Busy` while the policy has a step pending, else submit |
| `steer` | submit | `Busy` | as `form` |
| `permit_join{seconds}`, `close_network` | submit | `Busy` | submit; replaces a pending policy permit join |
| `leave{rejoin}`, `factory_reset` | submit | `Busy` | submit; cancels the policy's pending step; with `rejoin = false` or `factory_reset`, the policy stops until the application's next `initialize`, `form` or `steer` |

In `.manual`, `starting` accepts only `initialize`; other requests return `Busy` until
`network.started`. A request waits in `request` until the end of `process`; a second request
before then returns `Busy`. A submit the core refuses is reported as
`network.commissioning_failed{refused}`.

The `.auto` policy, by event:

| Event | Coordinator | Router | End device |
| --- | --- | --- | --- |
| start signal | initialize | initialize | initialize |
| initialized, factory-new | form | steer | steer |
| initialized, restored | permit join for the option's window | permit join when the option is set | none |
| formed | steer | n/a | n/a |
| steering done | expect a non-zero permit-join status within 3 s, else permit join; one that arrived after the policy submitted `steer`, with no zero status after it, already meets the expectation | none | none |
| non-zero permit-join status, by any route | meets the expectation; cancels the policy's own permit join, queued or due | cancels the policy's own permit join | n/a |
| any failure or refused submit | retry the same step after 1 s; a failure while that retry is queued changes nothing | same | same |
| success of the step the policy waits on, while its retry is queued (another route finished it) | the step is done: its retry is dropped and the policy goes on as for its own success | same | same |
| `left` while the policy runs: unexpected, after our `leave{rejoin = true}`, or after the application restarted the policy that our `leave{rejoin = false}` or `factory_reset` stopped | initialize | initialize | initialize |
| `left` while the policy is stopped (our `leave{rejoin = false}` or `factory_reset` stopped it when requested) | none | same | same |
| `network.started` after our own `initialize` in `running` | as "initialized" above | same | same |
| `parent_lost` | n/a | n/a | none; the core rejoins (T6) |

One step is pending at a time; the submit happens at the end of `process`, after the ring is
drained. A new step replaces the permit-join expectation of an earlier steering: its own outcome
decides what follows.

### 9. ESP trial

A probe image on the ESP32-H2 and C6, before the ESP backend, settles these. Each row says what
the design does for each outcome.

| | Question | If yes | If no |
| --- | --- | --- | --- |
| T1 | Does the raw hook see every received ZCL frame before the core, including those for the core's clusters? | decision 3 as written | every use of the raw hook (application commands, reports, global responses) moves to `ezb_apsde_data_indication_handler_register`, parsed by `zcl/codec.zig`; the backend owns that single registration and forwards what it does not take, as in decision 6 |
| T2 | Does `ezb_zcl_set_attr_value` raise `SET_ATTR_VALUE_CB_ID` synchronously, or not at all? | `setting` drops it | if raised later: the backend records (key, value) at `set` and drops the next matching change |
| T3 | Does registering the APS confirm handler leave the core's own ZCL sends (and their `user_ctx` confirmations, which `report` uses) working? | as written | send through `ezb_zcl_custom_cmd_req` for clusters ≥ 0x8000 and the per-cluster senders for the starter set, from a comptime table, with `SendId` as the confirmation's `user_ctx` |
| T4 | Does a send with explicit destinations, expanded from the binding table, reach the same peers as the core's own bound send? | as written | send with the core's bound mode and count confirmations per binding entry |
| T5 | Does the core suppress Default Responses to broadcast or group requests? | match it | do not send them; suppress the core's responses too |
| T6 | Does an end device rejoin on its own after parent loss? | nothing in the policy | the policy steers after `parent_lost` |
| T7 | Does `ezb_bdb_reset_via_local_action` raise `ZDO_SIGNAL_LEAVE` and then `ZDO_SIGNAL_SKIP_STARTUP`? | table 3's start-signal cell for `running` after `factory_reset` | the backend reports `left` itself when the call returns, `network.ready` follows that `left`, and the policy waits for the application's `initialize` |
| T8 | Does a write to a custom cluster raise both `write_attr_cb` and `SET_ATTR_VALUE_CB_ID`? | the backend keeps one, by cluster id, so the change is queued once | both stay registered |

Results, ESP Zigbee core 2.1.1 on an ESP32-H2 and an ESP32-C6, each in both roles:

| | Answer | The design does |
| --- | --- | --- |
| T1 | yes: the raw hook saw every frame of the corpus, before the core | the raw hook decides what the core skips; delivery has since moved to the APS indication handler, which alone sees a frame's group and broadcast endpoint (decision 3, table 9b) |
| T2 | not at all: no `SET_ATTR_VALUE_CB_ID` for a local set, at once or later | `setting` drops nothing; it stays as the guard should a later core raise it |
| T3 | yes | as written |
| T4 | yes | as written |
| T5 | for a group or a broadcast address, yes; for a unicast to the broadcast endpoint, no (R5) | this layer never answers a group or broadcast-address request (table 6), which matches the core; for a unicast to the broadcast endpoint this layer answers too, as the core does (see "Default Response to a unicast sent to the broadcast endpoint") |
| T6 | yes: the end device rejoined and re-announced without an application request; one run did not show the rejoin within its window. In the API self-test's repeated outages the restarted parent kept the child, and the end device resumed polling with its address, without a rejoin | nothing in the policy |
| T7 | no: the call raises `ZDO_SIGNAL_LEAVE`, and no `ZDO_SIGNAL_SKIP_STARTUP` follows | the backend reports `left` from that signal, `network.ready` follows that `left`, and the policy waits for the application's `initialize` |
| T8 | yes | the backend keeps one, by cluster id |

Two setup rules came out of bringing the probe up, and bind the ESP backend:

- The core creates a cluster descriptor for one role per call. A mask with both
  `EZB_ZCL_CLUSTER_SERVER` and `EZB_ZCL_CLUSTER_CLIENT` stops the core on an assertion, so a
  cluster declared on both sides gets two descriptors.
- `ezb_dev_start` writes the ZCL reporting and attribute records (dataset keys
  `EZB_DATASETS_KEY_ZCL_REPORTING_INFO` and `EZB_DATASETS_KEY_ZCL_ATTR_INFO`) for the clusters it
  registers. The example dataset limits reserve none, which is a `store` fatal, so a node that
  registers ZCL clusters reserves records for both keys.

### 9b. ESP core receive path

Decision 3, the peer-write rule and descriptor ownership rest on these facts, read from the disassembly of the ESP
Zigbee core 2.1.1 archives (function names are the archives' symbols). They are not header
contracts: a core update re-checks them before the backend's version pin moves.

| | Fact | Where |
| --- | --- | --- |
| R1 | The raw ZCL hook's header names the endpoint being delivered to and that endpoint's profile, not the frame's destination endpoint (0xff) or a wildcard profile (0xffff); `ezb_zcl_cmd_hdr_t` has no group field | `af_data_indication_delivery` writes the endpoint's id and profile into the indication around `af_endpoint_data_indication` and restores them after; `zcl/zcl_common.h` |
| R2 | A received APS data frame passes, in order: the group check (a group frame for a group none of our endpoints is in is dropped), receive security, then for an unfragmented frame the APS acknowledgement and duplicate rejection, or for a fragmented one reassembly into one ASDU; only then `aps_handle_data`, which calls the application's APS indication handler first and the core's fan-out only if it returns false. Inter-PAN frames take another path that never calls the handler; looped-back own frames enter at `aps_handle_data` | `nwk_nlde_data_indication` (APS side): `aps_is_in_group`, `aps_process_receive_security`, `aps_handle_datagram` (`aps_send_ack`, `aps_check_duplicates`, `aps_handle_data`) or `aps_handle_fragment` → `aps_reasm_ent_input` → `aps_handle_data`; `aps_handle_data`: `aps_apsde_user_data_indication`, then `aps_apsde_data_indication` → `af_data_indication`; `nwk_intrp_data_indication` → `aps_handle_intrp_data_ind` → `af_intrp_data_indication`; `aps_send_msg_loopback` → `aps_handle_data` |
| R3 | The fan-out delivers to one endpoint per step: a group frame to the next endpoint in the group, a frame to 0xff to the next registered endpoint, any other frame to its endpoint once. An endpoint whose profile differs from the frame's is skipped unless the frame's profile is 0xffff; so a unicast with a foreign profile reaches no endpoint. The first step runs inside the indication; for a group or 0xff frame each later step runs from a timer re-armed 0–10 ms ahead, and looks the next endpoint up only when it runs | `af_data_indication` → `af_data_indication_delivery`: `aps_group_table_find` and `af_group_table_get_next_endpoint_desc`, `af_device_get_next_endpoint_desc`, or `af_get_ep_desc`; profile comparison; `af_endpoint_data_indication`; `random_add_jitter(0, 10)`, `milli_timer_start` |
| R4 | The handler gets a copy of the ASDU (the whole ZCL frame) that is freed when it returns. A group frame's `dst_address` is in GROUP mode with the group; otherwise it is the network destination, and `dst_endpoint` is the frame's, 0xff included. If the copy cannot be allocated the handler is still called, with `asdu_length` 0 | `aps_apsde_user_data_indication` (the ezb wrapper): `mm_alloc_notrap`, `zmsg_read_bytes`, the handler, `mm_free`; on allocation failure a warning and a zero length; `ezb_aps_group_table_is_endpoint_in_group` reads the same group table (`aps_group_table_is_endpoint_in_group`) |
| R5 | The core's own Default Response is left out only when the network destination is a broadcast address (above 0xfff7), which a group frame's is; a unicast to endpoint 0xff is answered from each endpoint whose cluster the core handles | `zcl_packet_setup_default_response` |
| R6 | A peer's Write Attributes (0x02) is checked per record against the descriptor's type (`INVALID_DATA_TYPE`) and write access (`READ_ONLY`); the value then goes to the check handler of the cluster's template, which for a cluster below 0x8000 is the core's own and passes any attribute id it does not define (the On/Off one checks only 0x0000, 0x4000 and 0x4003), and for a custom cluster is `check_value_cb`; then the template's write hook, the store (a string's storage is reallocated to the peer's length), and last the SET_ATTR_VALUE action, whose `out.result` is not read. A template is added only for a cluster id and role that have none. Write Attributes Undivided (0x03) and No Response (0x05) reach no handler: the general-command dispatch returns 0x81 (`UNSUP_COMMAND`) for them, and nothing is written | `zcl_general_cmd_handler`; `zcl_general_write_attr_handler`: `check_write_attr_filed`, `zcl_set_attr_value` (`check_access` set: `zcl_cluster_template_find`, the template's check and write hooks, `zcl_attr_desc_set_value`), `zcl_message_notify_attr_value`; `on_off_cluster_srv_check_value_handler`; `zcl_attr_desc_set_value` (`mm_realloc`); `ezb_zcl_custom_cluster_handlers_register` → `zcl_cluster_template_add` |
| R7 | Freeing a descriptor is deep: a device frees its endpoints, an endpoint (through the free hook its constructor sets) its clusters, a cluster its attributes. An add to a parent fails only before it links the child (a null argument or a duplicate id), so the child is still the caller's. A failed device registration removes the device from the application's list again, so it is still the caller's; it does not undo the setup of endpoints set up before the failure. A registered device is freed by core deinit. `ezb_zcl_custom_cluster_desc_add_manuf_attr` creates an attribute and does not free it when the add fails | `af_free_device_desc` → `af_free_endpoint_desc` → `zcl_ep_free` → `zcl_free_cluster_desc` → `zcl_free_attr_desc`; `af_device_add_endpoint_desc`, `af_endpoint_add_cluster_desc`, `zcl_cluster_add_attr_desc`; `af_device_desc_register`: `af_add_app_device_desc`, `af_device_setup`, `af_remove_app_device_desc`; `af_device_desc_deinit`; `ezb_zcl_custom_cluster_desc_add_manuf_attr` → `ezb_zcl_create_attr_desc`, `ezb_zcl_cluster_add_attr_desc` |

Two more behaviours of the core, observed in a decrypted capture of the API self-test (coordinator
and sleepy end device, each chip in each role), not read from the archives:

- The core's Write Attributes Response leaves Disable Default Response clear, and the core that
  receives it answers with a `SUCCESS` Default Response. The self-test's Write Attributes goes
  through the core's sender with the bit clear; the end device's core builds the response, since
  this layer leaves every global request to the core; and the coordinator's core sends the
  Default Response, since this layer copies a global response to the ring and leaves it to the
  core too, and never answers a global command. Neither frame is this layer's.
- A unicast to endpoint 0xff with profile 0xffff also reaches the core's Green Power endpoint 242
  (R3: the wildcard profile matches every endpoint), which answers a cluster it does not have
  with a Default Response from endpoint 242, profile 0xa1e0, status `UNSUPPORTED_CLUSTER`
  (0xc3). The sender's `Application` does not deliver it: the answer goes to the HA endpoint that
  sent the frame but carries profile 0xa1e0, and the ESP backend resolves a received frame's
  endpoints by the core's rule (R3), which keeps none whose profile differs from the frame's.

## Settled by the portable layer

The host-tested implementation fixed these points the sections above leave open.

**Declaration and lifecycle.**

- The bounds are fields of `Device`: `max_payload_len`, `event_capacity`, `send_capacity`,
  `owed_capacity`. `init` takes its options at comptime, so the stack checks of table 6 fail the
  build. `Application` has a default value (`var app: App = .{}`). `init`, `process` and
  `deinit` return `Busy` when called from inside the handler, as table 4 says; `init` also
  returns `Failure` when the backend's `configure` or `start` fails, and leaves the
  application `uninitialized`.
- The package root exports the options type as `zigbee.ApplicationOptions`, because `Node`
  already has an `Options`; the backend contract's types are under `zigbee.backend`.

**Backend contract (table 7), as Zig.** A backend type provides `Options`, `supports(role)`
(comptime), `configure(comptime device, stack, options, sink)`, `start`, `deinit`, `process`,
`next_deadline`, `now_us`, `now_ms`, `network_info`, `commission(request) error{Refused}`,
`read_attribute(key, out) error{UnsupportedAttribute}!usize`, `write_attribute(key, wire)
zcl.Status`, `destination_count(source_endpoint, cluster, destination)`, `send(SendRequest)
error{Refused}` and `report(ReportRequest) error{Refused}`. Its events go through a `Sink`, a
context and four callbacks: `signal`, `attribute_changed(key)`, `frame(indication) bool` (true:
taken) and `confirm(confirmation) bool` (true: one of ours; false: forward it).
`takes(endpoint, cluster, direction, manufacturer, command)` (decision 3) is a comptime
function of the `Device` in `device.zig`, which `Application` and a backend's generated device
plan both call, so the two cannot drift. The ESP backend does not use `frame`'s return value to
answer the core: its APS indication handler always returns false, and its raw hook answers
`takes`.

- A frame for several of our endpoints (a group frame, or one to the broadcast endpoint) is
  delivered once per declared endpoint it is for, each time with that endpoint, never 0xff.
  `Indication.origin` says how the frame was addressed, from what the backend received, never
  inferred from the endpoint: `.unicast` with `broadcast_endpoint` (true when the frame was sent
  to endpoint 0xff), `.group` with the group, or `.broadcast` with the network broadcast address
  and `broadcast_endpoint`. It replaces the earlier `group` and `broadcast` fields, which could
  not tell a broadcast address from the broadcast endpoint. The Default Response rule of table 6
  and `owed` read only `origin`.
- A Default Response this layer sends has no `SendId`; the backend copies its frame before `send`
  returns, and its confirmation matches nothing.
- A destination refused after the first is reported by the backend as a confirmation with
  `Outcome.refused`, by the request's `SendId`, so `remaining` counts it.
- `BdbStatus` and `ApsStatus` are non-exhaustive, with `failure = 0xff` for a backend code that
  has no place; the code is kept beside the status.

**Sends and responses.**

- A `.bound` send that resolves to no destination returns `Failure`.
- A `sends` slot stays as history after its last confirmation, until reused (oldest first), so a
  late Default Response or cluster response still finds its `SendId`. A response matches a send
  by TSN, cluster, the endpoint that sent it, opposite direction, manufacturer code and the
  command it answers. For a unicast the peer must be the destination, at the endpoint sent to
  unless that was the broadcast endpoint; an IEEE source identity is required to match an IEEE
  destination, and a short destination that carries an IEEE address also admits a peer that
  names that IEEE address. Two unicast destinations overlap whenever some peer at an endpoint
  both admit could be admitted by both: a short and an IEEE address always; two IEEE addresses
  when equal; two short addresses when equal, or when either carries an IEEE address, since a
  short address can pass to another device and a peer at one's short address can name the
  other's IEEE address. A broadcast (or a short address in the broadcast range) admits any peer at the
  endpoint sent to, or at any endpoint for 0xff; a group or the binding table admits any peer.
- A Default Response does not say whether the command it answers was cluster-specific. This
  layer sends only cluster-specific commands, so a Default Response to one of the core's own
  global frames (a report, a read response) with the same TSN, cluster, endpoints, direction,
  manufacturer code and command id as a remembered send is attributed to that send; the core's
  TSN counter is not exposed, so this layer cannot keep the two apart.
- A `SendId` names a send only in the session (`init` to `deinit`) that issued it: `init` starts
  the counter and `sends` again, so an id kept from an earlier session can name a send of the
  current one. An application that tracks sends across a restart drops their ids before `init`.
- TSNs and `SendId`s skip values held by a remembered slot when they wrap. When `respond`
  reuses the oldest history slot, that slot's identity is forgotten first, so it does not block
  the response.
- There is no global-command `send`; Read Attributes and Configure Reporting requests to a peer
  stay with `zigbee.c`.

**Received commands.**

- A command on an application cluster that the cluster does not declare is answered
  `UNSUP_COMMAND` without calling the handler, as is every command when the handler has no
  `command`.
- A cluster response arriving on an application cluster goes to `zcl_response`, and is answered
  by a `SUCCESS` Default Response when Disable Default Response is clear and table 6 allows a
  Default Response for its origin (a unicast, the broadcast endpoint included). One whose payload does not decode is answered
  `MALFORMED_COMMAND` instead and does not reach `zcl_response`.
- `command` returning `.responded` without a successful `respond` is answered `FAILURE`.
- `respond` sets Disable Default Response on the response.
- A response or Default Response goes to the requester's short address, or to its IEEE address
  when the short address is in the broadcast range (a backend names a sender whose short
  address it does not know by 0xfffe and its IEEE address); one with neither is not sent.
- A Default Response this layer cannot send or cannot address is counted (`refused_responses`),
  not retried.

**Attribute changes.** One pending bit per declared attribute coalesces changes: a key already
queued is not queued again, and a change that finds the ring full is delivered after the ring
drains (`attribute_overflows`). `set` drops the change it causes by key while it runs.

**Counters.** `dropped_commands` counts commands rejected for capacity (each owed
`INSUFFICIENT_SPACE`); a command owed `FAILURE` in `starting` is not counted there.
`unanswered_commands` counts commands whose Default Response found `owed` full.

**Commissioning.**

- A refused submit becomes a flag and is reported in the next `process`.
- `next_deadline` returns the current time while flags, a request, ring entries or owed
  responses are pending.
- A permit-join status of zero seconds does not satisfy the coordinator's expectation after
  steering; the policy opens the network when the 3 s pass.
- In `.auto`, an application `initialize`, `form` or `steer` becomes the policy's pending step
  (so its result drives the policy as the policy's own would) and restarts a stopped policy;
  `permit_join`, `close_network`, `leave` and `factory_reset` use the request slot.
- A `permit_join` or `close_network` request also cancels a pending permit-join expectation.
- After an accepted `factory_reset`, `network.ready` follows the next `left` or start signal in
  `running`, once; an `initialize`, `form` or `steer` accepted before then cancels it.
- In `.auto`, a `factory_reset` or `leave{rejoin = false}` cancels the policy's pending step when it is requested; a `leave{rejoin = true}` cancels it only once the backend accepts the leave, so a refused one leaves the step to retry.
- In `.auto`, the policy reacts to an event before the handler sees it, so a `commission` call
  from `network` acts on that reaction: a `leave`, `factory_reset`, `permit_join` or
  `close_network` cancels or replaces it, and an `initialize`, `form` or `steer` finds its step
  pending and returns `Busy`. A stopped policy stays stopped through a `left` it did not expect.

## Settled by the ESP backend

The ESP backend fixed these points the sections above leave open.

**Ownership and routing.**

- `Node` owns the backend (`node.backend`), valid once `Node.init` succeeds; the backend's
  `process` and `next_deadline` are the node's, and `now_us` is the node's alarm clock. The core's
  context-free callbacks find it through `owner.zig`'s `backend` field, which `configure` sets
  and `deinit` clears before it removes the signal handler and calls `ezb_core_deinit`.
- After `Application.deinit` the backend refuses `configure` (`Busy`) until `Node.deinit` and
  `Node.init` have run again: `deinit` ends the core session (`ezb_core_deinit`), and `Node.init`
  starts the next (`ezb_core_init`).
- A failed `Application.init` ends the core session the same way, so a retry needs `Node.deinit`
  and `Node.init` first and is refused (`Busy`) without them. The core has no call that
  unregisters a device or undoes a setting (`af.h`, `core.h`); `ezb_core_deinit` is the only one
  that releases them. A failed `configure` calls it itself, after clearing the routing; adding the
  signal handler is its last call that can fail, so no handler is left to remove. A custom
  cluster's handler registration that fails inside the device's registration fails `configure`
  too (descriptors, below). A failed
  `start` leaves the device registered, and `Application.init` calls `deinit`.
- `zigbee.esp.Backend.Options.tables` holds the core's table sizes, zero keeping the core's
  default; the binding tables' sizes come from `Stack.binding_table_size`.

**Signals.** The backend's signal handler returns true for the signals that drive the
commissioning policy (`SKIP_STARTUP`, `DEVICE_FIRST_START`, `DEVICE_REBOOT`, `FORMATION`,
`STEERING`), so no other handler acts on them too, and false for the rest. `ZDO_SIGNAL_LEAVE` is
`left` whatever its leave type. BDB codes past the specification's (the core's `CANCELLED` and
later) and APS codes `ApsStatus` does not name are `failure`, with the code kept. A
Mgmt_Leave_req that the core accepts and then fails (its callback's error, or a response status
other than SUCCESS) gives the application `commissioning_failed` for `leave` with `failure` and the
core's code (`error.h`; a ZDP status in the core's ZDP category), and leaves the policy as the
accepted leave left it; `left` comes only from the signal. A `leave` or `factory_reset` while the core is not on a network is refused (the core would accept either and raise nothing), so the application gets `commissioning_failed` with `refused`. A refused `factory_reset` or `leave{rejoin = false}` leaves the policy stopped, as table 8 has it for these requests, until the application calls `initialize`; a refused `leave{rejoin = true}` leaves the policy's pending step in place, since that step is cancelled only when the backend accepts the leave.

**Descriptors.**

- A cluster below 0x8000 must be one the core has a descriptor constructor for; any other fails
  the build. A cluster from 0x8000 is a custom descriptor whose handlers are registered when the
  core initializes it: inside `ezb_af_device_desc_register`, where `zcl_ep_setup` calls the
  cluster's `init_func` and ignores its outcome. The backend records a failed
  `ezb_zcl_custom_cluster_handlers_register` (the core cannot allocate the template) and fails
  `configure`, so no device runs without its clusters' checks, write notifications and command
  lists.
- Every declared value is set on the descriptor: an attribute the core created takes the
  declared value and access, and must have the declared type; others are added with the
  declared type and access. A string attribute is
  created at its declared capacity, then set, because the core sizes its storage from the first
  value; a string the core created is replaced the same way.
- For a custom cluster, `check_value_cb` checks a peer's write against the declaration (its
  size, its decoding, which refuses a boolean other than 0 or 1 and a string past its capacity,
  and the declared range), Discover Commands lists the declared standard commands of each
  direction, and
  `process_cmd_cb` returns `UNSUP_COMMAND` for a command the raw hook did not take. Its attribute changes come
  only from `write_attr_cb` (T8); the action path skips clusters from 0x8000.
- The core keeps the first handlers registered for a custom cluster id and role (R6), and
  `cmd_disc_cb` (`custom.h`, `ezb_zcl_custom_cluster_disc_cmd_t`) names no endpoint, so a custom
  cluster declared on one side of several endpoints must list the same standard commands in each
  direction on all of them; the build fails otherwise, naming the cluster and both endpoints. The
  other handlers name the endpoint or answer alike for all, and differing attributes stay
  allowed. Vendor-specific commands are not listed and may differ.
- Registration frees what it still owns when a step fails (R7; `zcl_desc.h` and `af.h` forbid
  freeing a descriptor once added or registered). Until it is added, an attribute, cluster or
  endpoint is freed when its add or a later step of its own fails; the device is freed on any
  failure up to and including `ezb_af_device_desc_register`. Attributes are created and added
  through `zcl_desc.h` rather than `custom.h`'s add functions, which leak the attribute when the
  add fails. A registered device is the core's, freed by `ezb_core_deinit`.
- **Peer writes.** A peer's write must meet the declaration, as `set` does. For a custom cluster
  `check_value_cb` sees it first. Below 0x8000 nothing of ours does: the core checks the
  descriptor's type and access, then calls its own check handler for the cluster, which passes
  attribute ids it does not define, stores the value, and raises SET_ATTR_VALUE only after (R6).
  `custom.h` registers handlers for custom clusters, and the core adds no second template for a
  cluster id and role that have one, so there is no hook before the store. The backend therefore
  enforces what the core checks and refuses the rest at build time: an attribute the core created
  must have the declared type (`configure` fails otherwise) and takes the declared read, write,
  report and scene bits (`ezb_zcl_attr_desc_set_access`), keeping the core's own bits; and below
  0x8000 no attribute peers can write may declare a range (`min` or `max`), be a boolean, or be a
  string, since the core stores any octet for a boolean and stores a peer's string unchecked:
  reallocated to the peer's length, and with the invalid-length marker (0xff or 0xffff) that the
  portable codec refuses. These fail the build with
  the attribute named. Such an attribute can be declared read-only, or moved to a custom
  cluster. The rule covers standard attributes too, for example Level Control's
  `on_transition_time`, Basic's `device_enabled` and `location_description`. The core's own
  checks of its attributes (On/Off's `start_up_on_off`, for one) still apply on top. Write
  Attributes Undivided and No Response write nothing (R6).
- **Attribute identity.** The backend keeps the whole key (invariants) wherever the core carries
  the manufacturer code: reads look the descriptor up by it (`ezb_zcl_get_attr_desc`, whose
  `manuf_code` must match exactly, `zcl_desc.h`), writes pass it (`ezb_zcl_set_attr_value`,
  `zcl_common.h`), reports send it, and `write_attr_cb` hands it over (`custom.h`,
  `ezb_zcl_custom_cluster_write_attr_t`). Two callbacks name an attribute by endpoint, cluster,
  role and id alone: `check_value_cb` (`custom.h`, `ezb_zcl_custom_cluster_check_value_t`) and the
  SET_ATTR_VALUE action (`zcl_common.h`, `ezb_zcl_set_attr_value_message_t`, whose
  `ezb_zcl_attribute_t` has no code). The backend does not guess between two attributes there:
  a device that declares two attributes with the same endpoint, cluster, side and id fails the
  build, as does one that declares manufacturer code 0x0000, which is the core's code for a
  standard attribute (`zcl_type.h`, `EZB_ZCL_STD_MANUF_CODE`). `configure` fails when a
  descriptor the core created already holds a standard attribute with the id of a declared
  manufacturer-specific one, which no comptime check can see. The portable layer and
  `FakeBackend` keep allowing such declarations; another backend whose callbacks carry the code
  needs no such rule.

**Received frames** (decision 3, table 9b).

- The indication's ASDU is the whole ZCL frame, so the backend hands it over as it is, with no
  rebuild and no length limit of its own; `Application` applies `max_payload_len`. The source
  carries the IEEE address when the core's address table holds it. A sender the indication
  names by its IEEE address alone, unknown to the address table, has short address 0xfffe and
  that IEEE address, so replies to it go out in EXT mode.
- `origin` comes from the APS indication: GROUP-mode `dst_address` is `.group`; a short
  `dst_address` above 0xfff7 is `.broadcast` with that address; anything else is `.unicast`.
  `broadcast_endpoint` is `dst_endpoint == 0xff`.
- Every indication of one frame is appended to the ring inside the one handler call, in ascending
  numeric endpoint id (not declaration order), before the core processes the first endpoint. Frames reach the handler in arrival order,
  so the deliveries of two frames never interleave, as the core's timed fan-out lets them.
- An indication with no ASDU (R4) is counted only when its destination names one of our
  endpoints by the set above: the backend hands `Application` one indication with an empty
  frame, for the lowest such endpoint, and `Application` counts it once in `dropped_frames`. One
  for no endpoint of ours is left to the core uncounted.
- Each per-endpoint indication is judged alone: with the ring nearly full, the first endpoints
  of a frame can be queued and the rest rejected (and owed `INSUFFICIENT_SPACE` only where table
  6 allows a Default Response).
- The raw hook's filter reads only the declaration, which `configure` fixes and `deinit`
  removes with the core session, so it answers the same before and after a phase change.

**Sends.**

- A `.bound` send expands to the binding-table entries whose source address, endpoint and
  cluster are ours.
- A Default Response is copied into a small pool of the backend and released on its
  confirmation, matched by frame bytes, source endpoint, cluster and destination. No two copies
  are kept that one confirmation could name (the same bytes, source endpoint and cluster, and
  equal destinations or a short and an IEEE address at one endpoint, which the core's address
  table can map to each other), so a confirmation never releases a copy still in flight. With
  the pool full, or such a copy in flight, the send is refused, which `Application` counts in
  `refused_responses`.
- The core may name a peer in a confirmation by the other kind of address than the request used,
  and a short address in the broadcast range is a broadcast, so the backend offers the
  confirmation under each name the core's address table gives, most direct first, until one
  matches a send.
- `report` uses the core's Report Attributes sender with Disable Default Response set, and carries
  the `SendId` in the confirmation's `user_ctx`.
- A group send goes out as a network broadcast to the devices with rx-on-when-idle (0xfffd, as
  `ztp.h` names that address), so a sleepy end device receives neither it nor a broadcast to
  0xfffd: in the trial of table 9 the sleepy end device received the coordinator's unicast
  request and neither its group nor its 0xfffd one, while the coordinator received all three of
  the sleepy end device's. A broadcast to every device (0xffff, `Destination.broadcast`'s default)
  does reach a sleepy child: the bench self-test's sleepy end device applied it, and a capture
  shows its parent relaying it as an indirect, acknowledged unicast after the child's next poll.

## Prior art

Versions read: ESP Zigbee SDK v2.1.1 (headers and `examples/`); ESPHome 2026.12.1
(`esphome/components/zigbee/`, the newest release, which includes 2026.11's changes); Nordic
`ncs-zigbee` v2.0.0 (ZBOSS 5.0.5.2, Zigbee 4.0); zigpy 2.5.2; Zephyr `main` (no Zigbee stack;
Nordic ships Zigbee only as the `ncs-zigbee` add-on). Zigbee 4.0, as the CSA announced it, is Core
R23.2, BDB 3.1 and a Device Type Library 1.0, and names no new ZCL revision; a public search found
none after revision 8, which this design targets.

- **In this tree.** `core/src/core/usb/configuration.zig` binds descriptors to handlers at compile
  time: the model for decision 1. [`kv-store.md`](kv-store.md) chose a comptime backend contract
  over a vtable because the geometry is fixed at build time; this contract is comptime because the
  device is. `modules/zigbee/src/owner.zig` routes the core's context-free C callbacks to one active
  node; the ESP backend reuses it, and the APS indication handler of decision 3 is routed the
  same way. Decision 6's pattern for the core's single registrations (own it, forward what is
  not ours to an option) is extended to that handler rather than invented again. The
  [OpenThread](openthread.md) package exposes only translated C, which this design moves Zigbee
  past. #214's `Commissioning` state machine is the source of the
  policy's timeouts.
- **ESP Zigbee SDK v2.1.1.** Applications build descriptors at run time, register one global
  action callback that receives `void *` messages by id, and dispatch attribute changes on the
  cluster id alone. Its custom-cluster example (`data_stream_server.c`) sends its Default Response
  itself, as this layer does for the frames it takes, here by the full rule of table 6 (the example
  skips error responses when Disable Default Response is set). We keep its split of work and
  replace the run-time descriptors, the untyped messages and the cluster-only dispatch. For
  received frames the SDK offers the raw ZCL hook, whose header (`ezb_zcl_cmd_hdr_t`) has a
  destination address and endpoint but no group and no record of a 0xff destination, and the
  APS indication handler, which its console component registers to log every frame and return
  false (`esp-zigbee-console`, `cli_cmd_aps.c`); decision 3 uses the second the same way, as an
  observer that leaves the core's fan-out in place.
- **ZBOSS (`ncs-zigbee` v2.0.0).** Attribute tables (`zb_zcl_attr_t`) point at application-owned
  storage, declared by macro chains; one device callback reports changes and command-semantic
  events and takes a status. A ZBOSS backend can emit its tables from `Device` at comptime. We avoid
  what bit it: Cluster Revision defaults to 1 unless declared (table 6 requires it),
  `ZB_ZCL_SET_ATTRIBUTE` drops the status (`set` returns it), its sample keeps a cluster id in a
  `u8`, and remote writes arrive through a separate hook (table 7). Its ZCL layer keeps the
  frame's addressing in the parsed command info, and its Default Response check
  (`ZB_ZCL_CHECK_IF_SEND_DEFAULT_RESP`, ZBOSS 3.3.0.7 API reference) reads the network
  destination's broadcast bit and the APS delivery mode from it: origin travels with the frame
  rather than being recovered. By those inputs, the same check answers a unicast to endpoint
  0xff, since neither marks it.
- **ESPHome 2026.12.1.** YAML entities become endpoints and attributes on ESP32-C6/H2 (over
  `esp-zigbee-lib`) and nRF52 (over ZBOSS); clashing clusters or attributes on one endpoint are an
  error, as in table 6. It leaves reporting to the stack's engine and the coordinator's Configure
  Reporting, and marshals the stack task's callbacks to its main loop through a queue, as decision
  1 does in one context. Its forced report goes to a fixed 0x0000 endpoint 1; `report` here takes
  a destination or the binding table.
- **zigpy 2.5.2.** Clusters as data: attribute definitions (id, type, access, mandatory,
  manufacturer code) and command definitions with payload schemas and direction; `Status` and the
  data types as open enums. `zcl.Attribute` and `zcl.Command` take this shape. Its legacy map keyed
  by attribute id alone cannot hold a standard and a manufacturer-specific attribute with the same
  id; this design keys by the whole tuple. A received frame is one `ZigbeePacket` whose `dst` is
  an address with its mode (`AddrMode.Group`, `NWK`, `IEEE` or `Broadcast`) and whose `dst_ep`
  is the frame's own (`zigpy/types/named.py`, dev branch): the radio library reports origin once
  per frame with its addressing, which is what `Indication.origin` carries here.
- **Device types.** Zigbee 4.0 moves device types into the Device Type Library, separate from the
  ZCL. `Endpoint.device_id` is a plain number here; device-type templates are left out.

## Shared patterns

- [Zigbee on ESP](zigbee-esp.md): the platform layer, `Node.process` as the one context, the heap.
- [Base driver interfaces](base-interfaces.md): portable contracts that ports implement, with host
  tests in `drivers/`.

## Test plan

- Host (`zig build test` in `modules/zigbee`): the codec and foundation frames against the
  specification's encodings for every row of table 5, malformed and truncated input; each comptime
  check of table 6 as a compile-error test; `Application` over `FakeBackend` for every cell of
  tables 3, 4 and 8, the Default Response rule, ring-full and over-bound cases, `SendId`
  correlation with out-of-order confirmations and multi-destination sends, `respond` refused
  for each destination that can overlap a remembered send of the same identity, response
  matching on every identity field and destination kind, `deinit` cancelling
  sends, the policy's retries across the `u32` millisecond wrap, and each event the policy waits
  for arriving early, late or by another route (a permit-join status before or after steering
  completes, or while the policy's permit join is queued; a success while its step's retry is
  queued; a `left` after the application restarted a stopped policy). A build check compiles the
  portable files without the `c` module. The ESP backend's translations: the attribute records
  it registers and the attribute-identity rule (also as compile-error tests for the firmware
  target), the signal and status mapping, the end device timeout codes, addresses and send targets, the names a
  confirmation's address can stand for; the receive path of decision 3 over a fake group table:
  the endpoint set for unicast, 0xff and group destinations with matching, foreign and 0xffff
  profiles, `origin` for each kind of `dst_address`, the filter equal to `takes` for every
  declared command, an empty or non-ZCL ASDU, `indication_hook` consuming a frame, a cluster response unicast to 0xff
  drawing one `SUCCESS` Default Response per endpoint, and a frame for endpoints declared out of
  numeric order with ring room for only one indication (the lower id is queued); descriptor
  registration over a recording core that fails each call in turn, and an attribute the core
  created with another type or with a vendor record's id, each leaving no descriptor unowned and
  none freed twice; and the custom-command rule. A
  compile-only check builds the backend for the firmware target over a device with a custom
  cluster on both sides, every send destination and every commissioning request; the examples
  build the rest against the core archives.
- Board (through the bench queue): the trial of table 9; then an On/Off light and a switch on this
  API join an ESP SDK coordinator, the switch toggles the light through a binding, and a sleepy
  temperature sensor reports. For the receive path: a node with two endpoints sharing two groups
  receives the same application command to each group and reports each delivery once with its
  group; a frame to 0xff with the wildcard profile reaches both endpoints; a core-handled cluster
  (On/Off) still answers group and 0xff frames on both endpoints; and a capture shows no Default
  Response from this layer to group or broadcast-address frames, and one Default Response per
  endpoint that takes a unicast to 0xff.

## Default Response to a unicast sent to the broadcast endpoint

Settled (Claude's ruling, from the evidence below): such a frame is a unicast for the Default
Response rule of table 6, and each endpoint that takes it answers by that rule. The ESP core
answers from each endpoint whose cluster it handles (R5), and ZBOSS's check, by its inputs, does
the same. The only ZCL text found publicly is revision 2 (`075123r02ZB`, 2008): 2.4.12.2
generates a Default Response when "a device receives a unicast command", discards without one a
command in error "through a broadcast or multicast transmission", and says nothing of endpoint
0xff; 2.6.2 has the APS sub-layer direct a frame for the broadcast endpoint "to each active
endpoint". ZCL 8's wording was not checked (the CSA's copy refused automated download). Answering
keeps a node consistent across application and core-handled clusters; one frame draws up to one
answer per declared endpoint.

## Open questions

- Default reporting intervals per attribute for sleepy sensors.
- Attribute persistence across reboots (the ESP core's `PERSISTENT` access bit has no ZCL meaning).
- Command-semantic events for the core's clusters (Off With Effect, Identify effects, Basic Reset
  to Factory Defaults): today they reach `zigbee.c` through `action_hook`.
- Finding and binding, ZDO binding requests, OTA, Touchlink and Green Power: later designs.
