//! WebSocket framing (RFC 6455), server side: no I/O.

const std = @import("std");
const mem = std.mem;

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,

    fn isControl(self: Opcode) bool {
        return @backingInt(self) >= 0x8;
    }
};

pub const Message = union(enum) {
    text: []const u8,
    binary: []const u8,

    const Kind = std.meta.Tag(Message);

    pub fn of(kind: Kind, data: []const u8) Message {
        return switch (kind) {
            inline else => |tag| @unionInit(Message, @tagName(tag), data),
        };
    }

    /// Whatever its kind.
    pub fn bytes(self: Message) []const u8 {
        return switch (self) {
            inline else => |data| data,
        };
    }

    pub fn opcode(self: Message) Opcode {
        return switch (self) {
            .text => .text,
            .binary => .binary,
        };
    }

    pub fn validate(self: Message) error{InvalidUtf8}!void {
        if (self == .text and !std.unicode.utf8ValidateSlice(self.text)) return error.InvalidUtf8;
    }
};

pub const CloseCode = enum(u16) {
    normal = 1000,
    going_away = 1001,
    protocol_error = 1002,
    unsupported_data = 1003,
    invalid_payload = 1007,
    policy_violation = 1008,
    message_too_big = 1009,
    internal_error = 1011,
    try_again_later = 1013,
    _,

    pub fn isSendable(self: CloseCode) bool {
        return switch (@backingInt(self)) {
            1000...1003, 1007...1014, 3000...4999 => true,
            else => false,
        };
    }
};

pub const Close = struct {
    code: ?CloseCode = null,
    reason: []const u8 = "",
};

/// Slices are valid until the decoder's next call.
pub const Event = union(enum) {
    message: Message,
    ping: []const u8,
    pong: []const u8,
    close: Close,
};

pub const Error = error{ ProtocolError, InvalidUtf8, MessageTooBig } || mem.Allocator.Error;

pub fn closeCodeOf(err: Error) CloseCode {
    return switch (err) {
        error.ProtocolError => .protocol_error,
        error.InvalidUtf8 => .invalid_payload,
        error.MessageTooBig => .message_too_big,
        error.OutOfMemory => .internal_error,
    };
}

pub const max_control_len = 125;
const max_client_header_len = 14;
pub const max_server_header_len = 10;

const Header = struct {
    fin: bool,
    opcode: Opcode,
    mask: [4]u8,
    payload_len: u64,

    fn lengthOf(bytes: []const u8) usize {
        const extended: usize = switch (bytes[1] & 0x7f) {
            126 => 2,
            127 => 8,
            else => 0,
        };
        return 2 + extended + 4;
    }

    fn checkStart(bytes: []const u8) error{ProtocolError}!void {
        const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
        const has_reserved_bits = bytes[0] & 0x70 != 0;
        const is_masked = bytes[1] & 0x80 != 0;
        if (has_reserved_bits or !is_masked) return error.ProtocolError;
        switch (opcode) {
            .continuation, .text, .binary => {},
            .close, .ping, .pong => {
                const is_final = bytes[0] & 0x80 != 0;
                if (!is_final or bytes[1] & 0x7f > max_control_len) return error.ProtocolError;
            },
            _ => return error.ProtocolError,
        }
    }

    fn parse(bytes: []const u8) error{ProtocolError}!Header {
        const payload_len: u64 = switch (bytes[1] & 0x7f) {
            126 => mem.readInt(u16, bytes[2..4], .big),
            127 => mem.readInt(u64, bytes[2..10], .big),
            else => |len| len,
        };
        const is_minimal = switch (bytes[1] & 0x7f) {
            126 => payload_len > max_control_len,
            127 => payload_len > std.math.maxInt(u16) and payload_len <= std.math.maxInt(i64),
            else => true,
        };
        if (!is_minimal) return error.ProtocolError;
        return .{
            .fin = bytes[0] & 0x80 != 0,
            .opcode = @fromBackingInt(@as(u4, @truncate(bytes[0]))),
            .mask = bytes[bytes.len - 4 ..][0..4].*,
            .payload_len = payload_len,
        };
    }
};

pub const Decoder = struct {
    allocator: mem.Allocator,
    max_message_size: usize,

    header_buffer: [max_client_header_len]u8 = undefined,
    header_len: usize = 0,
    frame: ?Header = null,
    payload_read: u64 = 0,

    /// Null between messages.
    kind: ?Message.Kind = null,
    message: std.ArrayList(u8) = .empty,
    /// How much of a text message is known to be UTF-8.
    valid_len: usize = 0,
    control_buffer: [max_control_len]u8 = undefined,

    pub fn init(allocator: mem.Allocator, max_message_size: usize) Decoder {
        return .{ .allocator = allocator, .max_message_size = max_message_size };
    }

    pub fn deinit(self: *Decoder) void {
        self.message.deinit(self.allocator);
        self.* = undefined;
    }

    /// Consumes `input`. Null means it needs more. Errors are final.
    pub fn next(self: *Decoder, input: *[]const u8) Error!?Event {
        while (true) {
            if (self.frame == null) {
                const header = try self.readHeader(input) orelse return null;
                try self.startFrame(header);
            }
            if (!try self.readPayload(input)) return null;
            if (try self.finishFrame()) |event| return event;
        }
    }

    fn readHeader(self: *Decoder, input: *[]const u8) Error!?Header {
        if (self.header_len < 2) {
            self.fillHeader(input, 2);
            if (self.header_len < 2) return null;
            try Header.checkStart(self.header_buffer[0..2]);
        }
        const len = Header.lengthOf(&self.header_buffer);
        self.fillHeader(input, len);
        if (self.header_len < len) return null;
        self.header_len = 0;
        return try Header.parse(self.header_buffer[0..len]);
    }

    fn fillHeader(self: *Decoder, input: *[]const u8, len: usize) void {
        const bytes = take(input, len - self.header_len);
        @memcpy(self.header_buffer[self.header_len..][0..bytes.len], bytes);
        self.header_len += bytes.len;
    }

    fn startFrame(self: *Decoder, header: Header) Error!void {
        if (!header.opcode.isControl()) {
            if ((header.opcode == .continuation) != (self.kind != null)) return error.ProtocolError;
            if (self.kind == null) {
                self.message.clearRetainingCapacity();
                self.valid_len = 0;
                self.kind = if (header.opcode == .text) .text else .binary;
            }
            if (header.payload_len > self.max_message_size - self.message.items.len) return error.MessageTooBig;
        }
        self.frame = header;
        self.payload_read = 0;
    }

    /// Whether the payload is complete.
    fn readPayload(self: *Decoder, input: *[]const u8) Error!bool {
        const frame = self.frame.?;
        const missing = frame.payload_len - self.payload_read;
        const len: usize = @intCast(@min(missing, input.len));
        const out = if (frame.opcode.isControl())
            self.control_buffer[@intCast(self.payload_read)..][0..len]
        else
            try self.message.addManyAsSlice(self.allocator, len);
        unmask(out, take(input, len), frame.mask, self.payload_read);
        self.payload_read += len;
        if (!frame.opcode.isControl() and self.kind == .text) try self.validateText();
        return len == missing;
    }

    fn validateText(self: *Decoder) error{InvalidUtf8}!void {
        const unchecked = self.message.items[self.valid_len..];
        const len = unchecked.len - unfinishedLen(unchecked);
        if (!std.unicode.utf8ValidateSlice(unchecked[0..len]) or !canStartCharacter(unchecked[len..])) return error.InvalidUtf8;
        self.valid_len += len;
    }

    fn finishFrame(self: *Decoder) Error!?Event {
        const frame = self.frame.?;
        self.frame = null;
        if (frame.opcode.isControl()) {
            const payload = self.control_buffer[0..@intCast(frame.payload_len)];
            return switch (frame.opcode) {
                .ping => .{ .ping = payload },
                .pong => .{ .pong = payload },
                else => .{ .close = try parseClose(payload) },
            };
        }
        if (!frame.fin) return null;

        const kind = self.kind.?;
        self.kind = null;
        const data = self.message.items;
        if (kind == .text and self.valid_len < data.len) return error.InvalidUtf8;
        return .{ .message = .of(kind, data) };
    }
};

/// The length of a character cut short at the end of `bytes`.
fn unfinishedLen(bytes: []const u8) usize {
    var len: usize = 1;
    while (len <= @min(bytes.len, 3)) : (len += 1) {
        const byte = bytes[bytes.len - len];
        if (byte & 0xc0 == 0x80) continue;
        const full_len = std.unicode.utf8ByteSequenceLength(byte) catch return 0;
        return if (full_len > len) len else 0;
    }
    return 0;
}

/// Whether more bytes can make `unfinished` a character. Its third byte can be any continuation.
fn canStartCharacter(unfinished: []const u8) bool {
    if (unfinished.len == 0) return true;
    const min: u8, const max: u8 = switch (unfinished[0]) {
        0xe0 => .{ 0xa0, 0xbf },
        0xed => .{ 0x80, 0x9f },
        0xf0 => .{ 0x90, 0xbf },
        0xf4 => .{ 0x80, 0x8f },
        0xc2...0xdf, 0xe1...0xec, 0xee...0xef, 0xf1...0xf3 => .{ 0x80, 0xbf },
        else => return false,
    };
    return unfinished.len == 1 or (unfinished[1] >= min and unfinished[1] <= max);
}

fn take(input: *[]const u8, max: usize) []const u8 {
    const len = @min(max, input.len);
    defer input.* = input.*[len..];
    return input.*[0..len];
}

/// `offset` is where `in` starts in its frame's payload.
fn unmask(out: []u8, in: []const u8, mask: [4]u8, offset: u64) void {
    const block_len = 32;
    const Block = @Vector(block_len, u8);

    var key: [block_len]u8 = undefined;
    for (&key, 0..) |*byte, i| byte.* = mask[@intCast((offset + i) % mask.len)];

    var i: usize = 0;
    while (in.len - i >= block_len) : (i += block_len) {
        const block: Block = in[i..][0..block_len].*;
        out[i..][0..block_len].* = block ^ @as(Block, key);
    }
    for (out[i..], in[i..], key[0 .. in.len - i]) |*o, byte, k| o.* = byte ^ k;
}

fn parseClose(payload: []const u8) error{ ProtocolError, InvalidUtf8 }!Close {
    if (payload.len == 0) return .{};
    if (payload.len == 1) return error.ProtocolError;
    const code: CloseCode = @fromBackingInt(mem.readInt(u16, payload[0..2], .big));
    if (!code.isSendable()) return error.ProtocolError;
    const reason = payload[2..];
    if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;
    return .{ .code = code, .reason = reason };
}

pub fn encodeHeader(buffer: *[max_server_header_len]u8, opcode: Opcode, payload_len: usize) []const u8 {
    std.debug.assert(!opcode.isControl() or payload_len <= max_control_len);
    buffer[0] = 0x80 | @as(u8, @backingInt(opcode));
    if (payload_len <= max_control_len) {
        buffer[1] = @intCast(payload_len);
        return buffer[0..2];
    }
    if (payload_len <= std.math.maxInt(u16)) {
        buffer[1] = 126;
        mem.writeInt(u16, buffer[2..4], @intCast(payload_len), .big);
        return buffer[0..4];
    }
    buffer[1] = 127;
    mem.writeInt(u64, buffer[2..10], payload_len, .big);
    return buffer;
}

/// `reason` must be UTF-8, and is cut to fit.
pub fn encodeClose(buffer: *[max_control_len]u8, code: CloseCode, reason: []const u8) []const u8 {
    std.debug.assert(code.isSendable());
    mem.writeInt(u16, buffer[0..2], @backingInt(code), .big);
    var len = @min(reason.len, buffer.len - 2);
    if (len < reason.len) while (len > 0 and reason[len] & 0xc0 == 0x80) : (len -= 1) {};
    @memcpy(buffer[2..][0..len], reason[0..len]);
    return buffer[0 .. 2 + len];
}

const testing = std.testing;

const test_mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };

const TestFrame = struct {
    opcode: Opcode,
    payload: []const u8 = "",
    fin: bool = true,
    mask: [4]u8 = test_mask,

    fn appendTo(self: TestFrame, out: *std.ArrayList(u8)) !void {
        var buffer: [max_server_header_len]u8 = undefined;
        const header_len = encodeHeader(&buffer, if (self.opcode.isControl()) .binary else self.opcode, self.payload.len).len;
        buffer[0] = @as(u8, if (self.fin) 0x80 else 0) | @backingInt(self.opcode);
        buffer[1] |= 0x80;
        try out.appendSlice(testing.allocator, buffer[0..header_len]);
        try out.appendSlice(testing.allocator, &self.mask);
        for (self.payload, 0..) |byte, i| try out.append(testing.allocator, byte ^ self.mask[i % 4]);
    }
};

fn encodeFrames(frames: []const TestFrame) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    for (frames) |frame| try frame.appendTo(&out);
    return out.toOwnedSlice(testing.allocator);
}

const Transcript = struct {
    out: std.Io.Writer.Allocating = .init(testing.allocator),
    decoder: Decoder,
    done: bool = false,

    fn init(max_message_size: usize) Transcript {
        return .{ .decoder = .init(testing.allocator, max_message_size) };
    }

    fn deinit(self: *Transcript) void {
        self.out.deinit();
        self.decoder.deinit();
    }

    fn feed(self: *Transcript, bytes: []const u8) !void {
        const w = &self.out.writer;
        var input = bytes;
        while (!self.done) {
            const event = self.decoder.next(&input) catch |err| {
                try w.print("{t}\n", .{err});
                self.done = true;
                return;
            } orelse {
                try testing.expectEqual(0, input.len);
                return;
            };
            switch (event) {
                .message => |m| try w.print("{t} {s}\n", .{ m, m.bytes() }),
                .ping => |data| try w.print("ping {s}\n", .{data}),
                .pong => |data| try w.print("pong {s}\n", .{data}),
                .close => |close| {
                    try w.print("close {d} {s}\n", .{ if (close.code) |code| @backingInt(code) else 0, close.reason });
                    self.done = true;
                },
            }
        }
    }
};

fn expectDecoded(expected: []const u8, bytes: []const u8, max_message_size: usize) !void {
    for ([_]usize{ @max(bytes.len, 1), 1 }) |chunk_len| {
        var transcript: Transcript = .init(max_message_size);
        defer transcript.deinit();
        var chunks = mem.window(u8, bytes, chunk_len, chunk_len);
        while (chunks.next()) |chunk| try transcript.feed(chunk);
        try testing.expectEqualStrings(expected, transcript.out.written());
    }
}

fn expectFrames(expected: []const u8, frames: []const TestFrame) !void {
    const bytes = try encodeFrames(frames);
    defer testing.allocator.free(bytes);
    try expectDecoded(expected, bytes, 1024);
}

test "the masked text frame of RFC 6455 section 5.7" {
    try expectDecoded("text Hello\n", "\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58", 1024);
}

test "messages, empty ones included, follow each other" {
    try expectFrames("text a\nbinary \x00\xff\ntext \n", &.{
        .{ .opcode = .text, .payload = "a" },
        .{ .opcode = .binary, .payload = "\x00\xff" },
        .{ .opcode = .text },
    });
}

test "fragments make one message, with control frames between them" {
    try expectFrames("ping p\npong \ntext Hello\nbinary x\n", &.{
        .{ .opcode = .text, .payload = "Hel", .fin = false },
        .{ .opcode = .ping, .payload = "p" },
        .{ .opcode = .continuation, .fin = false },
        .{ .opcode = .pong },
        .{ .opcode = .continuation, .payload = "lo" },
        .{ .opcode = .binary, .payload = "x" },
    });
}

test "every payload length encoding is read back" {
    for ([_]usize{ 0, 1, 125, 126, 127, 65535, 65536, 70000 }) |len| {
        const payload = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(payload);
        for (payload, 0..) |*byte, i| byte.* = @truncate(i);
        const bytes = try encodeFrames(&.{.{ .opcode = .binary, .payload = payload }});
        defer testing.allocator.free(bytes);

        var decoder: Decoder = .init(testing.allocator, len);
        defer decoder.deinit();
        var input: []const u8 = bytes;
        const event = (try decoder.next(&input)).?;
        try testing.expectEqualSlices(u8, payload, event.message.bytes());
        try testing.expectEqual(0, input.len);
    }
}

test "malformed frames are protocol errors" {
    const cases = [_][]const u8{
        "\x81\x00", // unmasked
        "\xc1\x80", // RSV1
        "\xa1\x80", // RSV2
        "\x91\x80", // RSV3
        "\x83\x80", // reserved data opcode
        "\x8b\x80", // reserved control opcode
        "\x09\x80", // fragmented ping
        "\x89\xfe", // ping longer than 125 bytes
        "\x82\xfe\x00\x7d\x00\x00\x00\x00", // 125 in 16 bits
        "\x82\xff\x00\x00\x00\x00\x00\x00\xff\xff\x00\x00\x00\x00", // 65535 in 64 bits
        "\x82\xff\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", // most significant bit set
        "\x80\x80\x00\x00\x00\x00", // continuation of nothing
        "\x01\x80\x00\x00\x00\x00\x81\x80\x00\x00\x00\x00", // message inside a message
    };
    for (cases) |bytes| try expectDecoded("ProtocolError\n", bytes, 1024);
}

test "text must be UTF-8, checked across fragments" {
    try expectFrames("text \u{e9}\n", &.{
        .{ .opcode = .text, .payload = "\xc3", .fin = false },
        .{ .opcode = .continuation, .payload = "\xa9" },
    });
    try expectFrames("InvalidUtf8\n", &.{.{ .opcode = .text, .payload = "\xc3" }});
    try expectFrames("InvalidUtf8\n", &.{.{ .opcode = .text, .payload = "\xed\xa0\x80" }});
}

test "text fails at its first invalid byte" {
    // The frame declares 100 bytes, and most never arrive.
    const start = "\x81\xe4\x00\x00\x00\x00";
    for ([_][]const u8{ "ok\xff", "\xc0", "\xe0\x9f", "\xed\xa0", "\xf4\x90", "\xf5", "\xe2\x82x", "\x80" }) |text| {
        const bytes = try mem.concat(testing.allocator, u8, &.{ start, text });
        defer testing.allocator.free(bytes);
        try expectDecoded("", bytes[0 .. bytes.len - 1], 1024);
        try expectDecoded("InvalidUtf8\n", bytes, 1024);
    }
}

test "text is rejected as soon as nothing could complete it" {
    const interesting = [_]u8{ 'a', 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc1, 0xc2, 0xdf, 0xe0, 0xe1, 0xec, 0xed, 0xee, 0xef, 0xf0, 0xf1, 0xf3, 0xf4, 0xf5, 0xff };
    const canComplete = struct {
        fn f(buffer: *[7]u8, len: usize, more: usize) bool {
            if (std.unicode.utf8ValidateSlice(buffer[0..len])) return true;
            if (more == 0) return false;
            for ([_]u8{ 0x80, 0x90, 0xa0 }) |byte| {
                buffer[len] = byte;
                if (f(buffer, len + 1, more - 1)) return true;
            }
            return false;
        }
    }.f;
    for (0..interesting.len * interesting.len * interesting.len * interesting.len) |n| {
        var buffer: [7]u8 = undefined;
        var rest = n;
        for (buffer[0..4]) |*byte| {
            byte.* = interesting[rest % interesting.len];
            rest /= interesting.len;
        }
        const text = buffer[0..4].*;
        var decoder: Decoder = .init(testing.allocator, 100);
        defer decoder.deinit();
        var header: []const u8 = "\x81\xe4\x00\x00\x00\x00";
        _ = try decoder.next(&header);
        for (1..5) |len| {
            var input: []const u8 = text[len - 1 ..][0..1];
            const accepted = if (decoder.next(&input)) |_| true else |_| false;
            var attempt: [7]u8 = undefined;
            @memcpy(attempt[0..len], text[0..len]);
            try testing.expectEqual(canComplete(&attempt, len, 3), accepted);
            if (!accepted) break;
        }
    }
}

test "the size limit covers a whole message and needs only its header" {
    const exact = try encodeFrames(&.{
        .{ .opcode = .text, .payload = "abc", .fin = false },
        .{ .opcode = .ping, .payload = "not counted" },
        .{ .opcode = .continuation, .payload = "d" },
        .{ .opcode = .text, .payload = "efgh" },
    });
    defer testing.allocator.free(exact);
    try expectDecoded("ping not counted\ntext abcd\ntext efgh\n", exact, 4);
    try expectDecoded("ping not counted\nMessageTooBig\n", exact, 3);
    try expectDecoded("MessageTooBig\n", "\x82\xff\x7f\xff\xff\xff\xff\xff\xff\xff\x00\x00\x00\x00", 1024);
}

test "a declared length allocates nothing until the payload arrives" {
    var decoder: Decoder = .init(testing.failing_allocator, 1 << 30);
    defer decoder.deinit();
    var input: []const u8 = "\x82\xff\x00\x00\x00\x00\x20\x00\x00\x00\x00\x00\x00\x00";
    try testing.expectEqual(null, try decoder.next(&input));
    input = "x";
    try testing.expectError(error.OutOfMemory, decoder.next(&input));
}

test "close frames" {
    try expectFrames("close 0 \n", &.{.{ .opcode = .close }});
    try expectFrames("close 1000 bye\n", &.{.{ .opcode = .close, .payload = "\x03\xe8bye" }});
    try expectFrames("close 4999 \n", &.{.{ .opcode = .close, .payload = "\x13\x87" }});
    try expectFrames("ProtocolError\n", &.{.{ .opcode = .close, .payload = "\x03" }});
    try expectFrames("InvalidUtf8\n", &.{.{ .opcode = .close, .payload = "\x03\xe8\xff" }});
    for ([_]u16{ 0, 999, 1004, 1005, 1006, 1015, 1100, 2999, 5000, 65535 }) |code| {
        var payload: [2]u8 = undefined;
        mem.writeInt(u16, &payload, code, .big);
        try expectFrames("ProtocolError\n", &.{.{ .opcode = .close, .payload = &payload }});
    }
}

test "encodeHeader uses the shortest length" {
    var buffer: [max_server_header_len]u8 = undefined;
    try testing.expectEqualSlices(u8, "\x81\x05", encodeHeader(&buffer, .text, 5));
    try testing.expectEqualSlices(u8, "\x8a\x7d", encodeHeader(&buffer, .pong, 125));
    try testing.expectEqualSlices(u8, "\x82\x7e\x00\x7e", encodeHeader(&buffer, .binary, 126));
    try testing.expectEqualSlices(u8, "\x82\x7e\xff\xff", encodeHeader(&buffer, .binary, 65535));
    try testing.expectEqualSlices(u8, "\x82\x7f\x00\x00\x00\x00\x00\x01\x00\x00", encodeHeader(&buffer, .binary, 65536));
}

test "encodeClose cuts a long reason between code points" {
    var buffer: [max_control_len]u8 = undefined;
    try testing.expectEqualSlices(u8, "\x03\xe9", encodeClose(&buffer, .going_away, ""));
    try testing.expectEqualSlices(u8, "\x03\xf3oops", encodeClose(&buffer, .internal_error, "oops"));

    const fits: [123]u8 = @splat('x');
    try testing.expectEqualStrings(&fits, encodeClose(&buffer, .normal, &fits)[2..]);
    const cut: [122]u8 = @splat('x');
    try testing.expectEqualStrings(&cut, encodeClose(&buffer, .normal, cut ++ "\u{e9}")[2..]);
}

test "closeCodeOf only gives codes that may be sent" {
    for ([_]Error{ error.ProtocolError, error.InvalidUtf8, error.MessageTooBig, error.OutOfMemory }) |err| {
        try testing.expect(closeCodeOf(err).isSendable());
    }
}

test "fuzz: any bytes decode the same however they are split" {
    try testing.fuzz({}, struct {
        fn f(_: void, smith: *testing.Smith) !void {
            var buffer: [512]u8 = undefined;
            const bytes = buffer[0..smith.slice(&buffer)];

            var whole: Transcript = .init(64);
            defer whole.deinit();
            try whole.feed(bytes);

            var split: Transcript = .init(64);
            defer split.deinit();
            var rest: []const u8 = bytes;
            while (rest.len > 0) {
                const len = smith.valueRangeAtMost(u16, 1, @intCast(rest.len));
                try split.feed(take(&rest, len));
            }
            try testing.expectEqualStrings(whole.out.written(), split.out.written());
        }
    }.f, .{ .corpus = &.{"\x81\x85\x37\xfa\x21\x3d\x7f\x9f\x4d\x51\x58"} });
}

test "messages survive random fragments, masks and splits" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();

    for (0..500) |_| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(testing.allocator);
        var expected: std.Io.Writer.Allocating = .init(testing.allocator);
        defer expected.deinit();

        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            var message: [300]u8 = undefined;
            const data = message[0..random.uintAtMost(usize, message.len)];
            random.bytes(data);

            var rest: []const u8 = data;
            var opcode: Opcode = .binary;
            while (true) {
                const fragment = take(&rest, random.uintAtMost(usize, message.len));
                var mask: [4]u8 = undefined;
                random.bytes(&mask);
                try (TestFrame{ .opcode = opcode, .payload = fragment, .fin = rest.len == 0, .mask = mask }).appendTo(&bytes);
                if (rest.len == 0) break;
                opcode = .continuation;
                if (random.boolean()) {
                    try (TestFrame{ .opcode = .ping, .payload = "p", .mask = mask }).appendTo(&bytes);
                    try expected.writer.writeAll("ping p\n");
                }
            }
            try expected.writer.print("binary {s}\n", .{data});
        }

        var transcript: Transcript = .init(300);
        defer transcript.deinit();
        var rest: []const u8 = bytes.items;
        while (rest.len > 0) try transcript.feed(take(&rest, random.intRangeAtMost(usize, 1, 200)));
        try testing.expectEqualSlices(u8, expected.written(), transcript.out.written());
    }
}
