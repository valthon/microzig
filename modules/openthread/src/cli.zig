//! OpenThread's command line interpreter over a pair of byte streams. It is a singleton, like the node.
const c = @import("c");

pub const Write = *const fn (text: []const u8) void;

/// `OPENTHREAD_CONFIG_CLI_MAX_LINE_LENGTH`, which counts the terminator.
pub const max_line_len = 640 - 1;

var output: Write = undefined;

extern fn microzig_ot_cli_init(instance: *c.otInstance) void;
extern fn microzig_ot_cli_input(line: [*:0]u8) void;

/// Call after `Node.init`. `write` takes the replies. It runs in the foreground, inside `input_line`
/// and `Node.process`, so it must not block for longer than the node can go without being processed.
pub fn init(instance: *c.otInstance, write: Write) void {
    output = write;
    microzig_ot_cli_init(instance);
}

/// Run one command, without its line ending. The interpreter edits `line` in place.
pub fn input_line(line: [:0]u8) void {
    microzig_ot_cli_input(line.ptr);
}

export fn microzig_ot_cli_write(text: [*]const u8, length: usize) void {
    output(text[0..length]);
}
