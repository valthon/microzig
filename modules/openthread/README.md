# OpenThread

The module builds the OpenThread core and its pinned Mbed TLS dependency. Select
`ftd` for a device that can route or lead the network, or `mtd` for a minimal
end device. Both builds configure Thread 1.4.

Declare the OpenThread package as a lazy dependency in your application's
`build.zig.zon`. When building a Thread application, request the dependency
with the firmware target and optimization mode.

```zig
const thread = b.dependencyLazy("openthread", .{
    .target = firmware_target,
    .optimize = optimize,
    .role = .ftd,
}) catch return;
firmware.add_app_import("openthread", thread.module("openthread"), .{
    .depend_on_microzig = true,
});
```

Provide a radio that implements the enhanced IEEE 802.15.4 contract and
`set_accept_unaddressed`, a `ClockDevice`, a stable EUI-64, and a hardware
entropy source. Use `openthread.settings.Key` and
`openthread.settings.store_options(Flash, sector_count, config)` to configure
your key-value store type. Pass that type and the same settings config to
`Node`. The node owns the settings store and opens it on the supplied flash.

```zig
var node: openthread.Node(.{ .Settings = Store, .settings_config = config }) = undefined;
try node.init(.{
    .radio = radio,
    .clock = clock,
    .flash = flash,
    .entropy = fill_random,
    .eui64 = eui64,
    .fatal = handle_fatal,
});
```

The fatal callback takes an `openthread.FatalCause` and does not return. The
node disables the radio before reporting a radio, store, exhausted-counter, entropy, assertion,
or reset-request failure. Adding a setting to a full store returns
`OT_ERROR_NO_BUFS`.

Mbed TLS does the cryptography in software. The optional `aes` field of `Node.init` takes an AES-128
block function. The build options `sha256_block` and `p256_multiply` route SHA-256 blocks and P-256
multiplications to the functions that the image's root declares as
`pub const openthread_crypto: openthread.Crypto`. Where a function returns an error, software does
that operation. If the chip draws its first random numbers from a source that must be switched on,
pass the switch as `sar_entropy`.

Keep the node and flash backend at stable addresses. Run the OpenThread APIs
and `node.process()` in one foreground context. Set the active dataset and enable
IPv6 and Thread through `openthread.c`. Use `openthread.abi` for C structures
with bitfields. Process pending work when `node.wake()` reports it, or when
`node.next_deadline()` is reached on the supplied clock. The application's
sleep entry must handle notifications racing with sleep. To release a node,
disable Thread, IPv6, and the link before calling `node.deinit()`.

In a network with a border router, a node gives itself an address in each prefix that the network data
offers for it (SLAAC). That is the address at which the LAN reaches the node.

A router holds up to 10 children; `max_children` changes that, and the settings store grows with
it. Set `commissioner = true` on a device that admits joiners.

A node registers the groups it joins with the backbone router when they reach wider than the mesh
(`ff04::` and up), as in ESP-IDF. `multicast_registration = false` disables local registration even on a primary backbone router. Multicast from
outside the mesh then reaches the node only if it is the child of a router that registers for it.

`csl = false` leaves out coordinated sampled listening (CSL), the only user of the radio's timed
operations, for a radio that does not offer them, such as an ESP32-H2 that shares its radio with
Bluetooth LE. The node still reports Thread 1.4 and still serves sleepy children that poll for their
data. It cannot be the parent of a child that listens on a CSL schedule, nor be such a child.

A joiner discovers only networks that have its own PAN ID, unless that PAN ID is `0xffff`. A node
that was part of a network keeps its PAN ID when Thread stops, so joining a network with another
PAN ID by passphrase ends in `OT_ERROR_NOT_FOUND`. Before such a join, disable Thread and call
`otLinkSetPanId(instance, 0xffff)` (`panid 0xffff` on the command line), or do a factory reset.
Both erase the stored datasets. `otJoinerStart` also needs IPv6 enabled and Thread disabled.

`cli = true` adds OpenThread's command line. Call `openthread.cli.init(node.instance, write)` after
`node.init`, and pass each line to `openthread.cli.input_line`. It also compiles in OpenThread's log,
which the `log level` command controls, and the MAC filter. For complete nodes, see
`examples/nordic/nrf5x/src/openthread_cli.zig` and `examples/espressif/esp/src/openthread_cli.zig`.

The module imports the microzig of its image. A build that makes several images with the same
options passes a different `image` name for each, so that each gets a module of its own.

An image that already links `snprintf` and `vsnprintf`, as a vendor's radio library can, passes
`platform_printf = true`.

Host builds can set `multiple_instances = true` to run up to three instances
in the same foreground context. Before calling the C API directly, enter the
node's scope with `const scope = node.enter();` and `defer scope.leave();`.

On a POSIX host, run `zig build test` with OpenThread assertions enabled and
`zig build test -Doptimize=ReleaseFast` with them disabled. Run
`zig build check` for the freestanding ReleaseSmall link checks.

`src/radio_requirements.zig` lists what the radio adapter needs of a driver, with
and without CSL. A
port's host tests can check their driver against it, and can run the adapter
over the driver with the `radio_adapter` module, which the package adds when
`test_profile` is not zero. `port/espressif/esp` does both.

## Distribution

OpenThread v2026.12.0 is licensed under BSD-3-Clause. Its Mbed TLS 3.6.8
dependency is used under Apache-2.0. When distributing firmware, reproduce the
OpenThread copyright, conditions, and disclaimer in the product documentation
or accompanying materials. Include the Mbed TLS Apache-2.0 license and
applicable attribution notices. Retain notices in source distributions and
identify any modified files as required by the applicable license.
[OpenThread license](https://github.com/openthread/openthread/blob/v2026.12.0/LICENSE)
[Mbed TLS license](https://github.com/Mbed-TLS/mbedtls/blob/mbedtls-3.6.8/LICENSE)

The OpenThread notice reserves patent and other rights that its source license
does not grant. The Thread Group states that membership is required to ship
Thread technology. Shipping a product requires its own assessment of those
rights and of the Thread Group's certification and trademark requirements.
This package makes no certification claim and uses no Thread certification
mark. [OpenThread notice](https://github.com/openthread/openthread/blob/v2026.12.0/NOTICE)

For the Thread border router module, set `.border_router = true` and
`.border_router_services = true` on the OpenThread dependency. The latter
selects the platform socket APIs supplied by the module. `.discovery_proxy`
defaults to the value of `.border_router` and controls the DNS-SD discovery
proxy in the services build. `.service_heap_kib` sets the size of the OpenThread
heap of a services image, 48 KiB by default. The build refuses less than 28 KiB:
no device could register. 40 KiB hold a Matter device in five fabrics.
