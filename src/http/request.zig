const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const Fields = @import("fields.zig").Fields;
const View = @import("fields.zig").View;
const supported_versions = @import("../constants.zig").supported_versions;
const HttpError = @import("http_error.zig").HttpError;
const http_header = @import("header.zig");
const Params = @import("../routing/router.zig").Params;
const percent = @import("percent.zig");
const form = @import("form.zig");
const cookie = @import("cookie.zig");

pub const Request = struct {
    method: std.http.Method,
    path: []const u8,
    version: []const u8,
    headers: View = .{ .eql = http_header.eqlCanonical },
    query_params: View = .{},
    path_params: View = .{},
    body: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    /// Freed once the response has been sent.
    arena: mem.Allocator = undefined,

    pub fn getCookie(self: *const Request, name: []const u8) ?[]const u8 {
        var it = self.getCookies(name);
        return it.next();
    }

    pub fn getCookies(self: *const Request, name: []const u8) cookie.Iterator {
        return .{ .headers = self.headers.getAll("Cookie"), .name = name };
    }

    /// Tries every value, so a planted cookie with the same name can't hide the real one.
    pub fn getSignedCookie(self: *const Request, io: std.Io, signer: cookie.Signer, name: []const u8) mem.Allocator.Error!?[]const u8 {
        const now = std.Io.Clock.real.now(io).toSeconds();
        var it = self.getCookies(name);
        while (it.next()) |signed| {
            if (try cookie.verify(self.arena, signer, now, name, signed)) |value| return value;
        }
        return null;
    }

    pub fn parseForm(self: *const Request, options: form.Options) (HttpError || mem.Allocator.Error)!form.FormData {
        const body = self.body orelse return .empty(self.arena);
        if (body.len == 0) return .empty(self.arena);
        return form.parse(self.arena, try bodyContentType(self), body, options) catch |err| switch (err) {
            error.InvalidContentType, error.InvalidBody => HttpError.BadRequest,
            error.Unsupported => HttpError.UnsupportedMediaType,
            error.TooLarge => HttpError.PayloadTooLarge,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
};

pub const Slot = struct {
    request: Request = .{ .method = undefined, .path = undefined, .version = undefined },
    headers: Fields,
    query_params: Fields,
    path_params: Params = .{},
    chunks: ChunkReader = .{},
};

pub fn slotOf(self: *Request) *Slot {
    return @fieldParentPtr("request", self);
}

pub fn init(allocator: mem.Allocator) Slot {
    return .{
        .headers = .initWith(allocator, http_header.eqlCanonical),
        .query_params = .init(allocator),
    };
}

pub fn reset(slot: *Slot) void {
    slot.headers.reset();
    slot.query_params.reset();
    slot.path_params = .{};
    slot.chunks = .{};
    slot.request = .{ .method = undefined, .path = undefined, .version = undefined };
}

pub fn deinit(slot: *Slot) void {
    slot.headers.deinit();
    slot.query_params.deinit();
    slot.* = undefined;
}

pub fn syncFields(self: *Request) void {
    const slot = slotOf(self);
    self.headers = slot.headers.view();
    self.query_params = slot.query_params.view();
    self.path_params = .{ .list = slot.path_params.items() };
}

pub fn bodyContentType(self: *const Request) HttpError![]const u8 {
    var values = self.headers.getAll("Content-Type");
    // RFC 9110 §8.3.
    const value = values.next() orelse return "application/octet-stream";
    while (values.next()) |other| {
        if (!ascii.eqlIgnoreCase(mem.trim(u8, other, " \t"), mem.trim(u8, value, " \t")))
            return HttpError.BadRequest;
    }
    return value;
}

/// Decodes in place. `self.body` must hold exactly one complete chunked message.
pub fn parseChunkedBody(self: *Request) !void {
    const body = self.body orelse return;
    const out = @constCast(body);

    var chunks: ChunkReader = .{};
    var cursor: usize = 0;
    while (true) {
        const chunk = (try chunks.next(body)) orelse return HttpError.BadRequest;
        if (chunk.len == 0) {
            if (chunk.next != body.len) {
                return HttpError.BadRequest;
            }
            break;
        }

        std.mem.copyForwards(u8, out[cursor..], body[chunk.start..][0..chunk.len]);
        cursor += chunk.len;
    }
    self.body = body[0..cursor];
}

/// How many bytes of `data` belong to this request's body, null if it is still incomplete. Can be
/// called again with more of the same body.
pub fn bodyLength(self: *Request, data: []const u8) !?usize {
    const content_length_header = self.headers.get("Content-Length");
    const transfer_encoding_header = self.headers.get("Transfer-Encoding");

    if (transfer_encoding_header) |transfer_encoding| {
        // Accepting both enables request smuggling (RFC 9112 §6.3).
        if (content_length_header != null) {
            return HttpError.BadRequest;
        }
        if (!ascii.eqlIgnoreCase(transfer_encoding, "chunked")) {
            return HttpError.BadRequest;
        }

        while (try slotOf(self).chunks.next(data)) |chunk| {
            if (chunk.len == 0) {
                return chunk.next;
            }
        }
        return null;
    }

    if (content_length_header) |header| {
        if (header.len == 0) return HttpError.BadRequest;
        for (header) |c| {
            if (!ascii.isDigit(c)) return HttpError.BadRequest;
        }
        const content_length = std.fmt.parseInt(usize, header, 10) catch return HttpError.BadRequest;
        return if (data.len >= content_length) content_length else null;
    }

    return 0;
}

const Chunk = struct {
    start: usize,
    len: usize,
    /// For the last chunk, the end of the trailer section.
    next: usize,
};

/// Resumable: `next` continues where it stopped once more data arrives.
const ChunkReader = struct {
    pos: usize = 0,
    line: ?struct { size: usize, end: usize } = null,
    /// The line or trailer section being read has no end before this offset.
    searched: usize = 0,

    fn next(self: *ChunkReader, data: []const u8) !?Chunk {
        if (self.line == null) {
            // The "\r" may have been the last byte searched.
            const line_end = mem.findPos(u8, data, @max(self.pos, self.searched -| 1), "\r\n") orelse {
                self.searched = data.len;
                return null;
            };
            self.line = .{ .size = try parseChunkSize(data[self.pos..line_end]), .end = line_end + 2 };
            self.searched = line_end + 2;
        }
        const size = self.line.?.size;
        const start = self.line.?.end;

        if (size == 0) {
            if (data.len < start + 2) return null;
            if (mem.eql(u8, data[start .. start + 2], "\r\n")) {
                return .{ .start = start, .len = 0, .next = start + 2 };
            }
            const trailer_end = mem.findPos(u8, data, @max(start, self.searched -| 3), "\r\n\r\n") orelse {
                self.searched = data.len;
                return null;
            };
            return .{ .start = start, .len = 0, .next = trailer_end + 4 };
        }

        // Written to avoid overflowing on huge chunk sizes.
        const available = data.len - start;
        if (size > available or available - size < 2) return null;
        if (!mem.eql(u8, data[start + size ..][0..2], "\r\n")) {
            return HttpError.BadRequest;
        }
        self.* = .{ .pos = start + size + 2 };
        return .{ .start = start, .len = size, .next = self.pos };
    }
};

fn parseChunkSize(line: []const u8) !usize {
    var size_str = line;
    if (mem.findScalar(u8, size_str, ';')) |extension_start| {
        size_str = mem.trim(u8, size_str[0..extension_start], " \t");
    }
    if (size_str.len == 0) return error.InvalidCharacter;
    // parseInt also accepts signs and underscores.
    for (size_str) |c| {
        if (!ascii.isHex(c)) return error.InvalidCharacter;
    }
    return std.fmt.parseInt(usize, size_str, 16);
}

/// null if the head is incomplete. The first `searched` bytes are known not to complete it.
pub fn headLength(data: []const u8, searched: usize) ?usize {
    var pos: usize = @max(3, searched);
    while (mem.findScalarPos(u8, data, pos, '\n')) |lf| {
        if (data[lf - 1] == '\r' and data[lf - 2] == '\n' and data[lf - 3] == '\r') {
            return lf + 1;
        }
        pos = lf + 1;
    }
    return null;
}

pub fn parseRequest(self: *Request, request_raw: []u8) !void {
    defer syncFields(self);
    const headers_start = try parseRequestLine(self, request_raw);
    const body_start = try parseHeaders(self, request_raw, headers_start);
    if (body_start < request_raw.len) {
        self.body = request_raw[body_start..];
    }
}

fn parseRequestLine(self: *Request, request_raw: []u8) !usize {
    const method_end = mem.findScalar(u8, request_raw, ' ') orelse return HttpError.BadRequest;
    self.method = std.meta.stringToEnum(std.http.Method, request_raw[0..method_end]) orelse return HttpError.MethodNotAllowed;

    const path_start = method_end + 1;
    const path_end = mem.findScalarPos(u8, request_raw, path_start, ' ') orelse return HttpError.BadRequest;
    try parseTarget(self, request_raw[path_start..path_end]);

    const version_start = path_end + 1;
    const version_end = mem.findScalarPos(u8, request_raw, version_start, '\r') orelse return HttpError.BadRequest;
    self.version = request_raw[version_start..version_end];
    for (supported_versions) |supported_version| {
        if (mem.eql(u8, self.version, supported_version)) break;
    } else {
        return HttpError.HttpVersionNotSupported;
    }
    return version_end + 2;
}

fn parseTarget(self: *Request, target: []u8) !void {
    const query_start = mem.findScalar(u8, target, '?') orelse target.len;
    self.path = try percentDecode(target[0..query_start], .path);
    if (query_start == target.len) return;

    var query_iter = mem.splitScalar(u8, target[query_start + 1 ..], '&');
    while (query_iter.next()) |param_const| {
        const param = @constCast(param_const);
        if (mem.findScalar(u8, param, '=')) |equals_pos| {
            try slotOf(self).query_params.append(
                try percentDecode(param[0..equals_pos], .query),
                try percentDecode(param[equals_pos + 1 ..], .query),
            );
        } else if (param.len > 0) {
            try slotOf(self).query_params.append(try percentDecode(param, .query), "");
        }
    }
}

fn percentDecode(buf: []u8, comptime mode: percent.Mode) HttpError![]u8 {
    return percent.decode(buf, buf, mode) catch HttpError.BadRequest;
}

fn parseHeaders(self: *Request, request_raw: []u8, start: usize) !usize {
    var i = start;
    var has_host_header = false;
    while (i < request_raw.len) {
        if (i + 1 < request_raw.len and request_raw[i] == '\r' and request_raw[i + 1] == '\n') {
            i += 2;
            break;
        }

        const line_end = mem.findScalarPos(u8, request_raw, i, '\r') orelse return HttpError.BadRequest;
        if (line_end + 1 >= request_raw.len or request_raw[line_end + 1] != '\n') {
            return HttpError.BadRequest;
        }
        const colon_pos = mem.findScalar(u8, request_raw[i..line_end], ':') orelse return HttpError.BadRequest;

        // Not trimmed: whitespace before the colon must be rejected (RFC 9112 §5.1).
        const key = request_raw[i .. i + colon_pos];
        if (!http_header.isValidName(key)) {
            return HttpError.BadRequest;
        }
        const value = mem.trim(u8, request_raw[i + colon_pos + 1 .. line_end], " \t");

        http_header.canonicalize(key);

        // Repeating these is a request smuggling vector.
        const headers = &slotOf(self).headers;
        if (isSingletonHeader(key) and headers.get(key) != null) {
            return HttpError.BadRequest;
        }
        try headers.append(key, value);

        if (mem.eql(u8, key, "Host")) {
            has_host_header = isValidHost(value);
        }

        i = line_end + 2;
    }

    if (!has_host_header) {
        return HttpError.BadRequest;
    }
    return i;
}

fn isSingletonHeader(name: []const u8) bool {
    return std.mem.eql(u8, name, "Host") or
        std.mem.eql(u8, name, "Content-Length") or
        std.mem.eql(u8, name, "Transfer-Encoding");
}

fn isValidHost(host: []const u8) bool {
    const is_ipv6 = mem.startsWith(u8, host, "[");
    const name_len = if (is_ipv6)
        (mem.findScalar(u8, host, ']') orelse return false) + 1
    else
        mem.findScalar(u8, host, ':') orelse host.len;
    const name = host[0..name_len];
    const suffix = host[name_len..];
    if (suffix.len > 0 and (suffix[0] != ':' or !isValidPort(suffix[1..]))) return false;

    if (is_ipv6) {
        _ = std.Io.net.IpAddress.parseLiteral(name) catch return false;
    } else {
        std.Io.net.HostName.validate(name) catch return false;
    }
    return true;
}

fn isValidPort(port: []const u8) bool {
    // parseInt also accepts signs and underscores.
    for (port) |c| {
        if (!ascii.isDigit(c)) return false;
    }
    const p = std.fmt.parseInt(u16, port, 10) catch return false;
    return p > 0;
}

pub fn isKeepAlive(self: *Request) bool {
    const connection_header = self.headers.get("Connection");

    if (connection_header) |header| {
        if (!std.ascii.eqlIgnoreCase(header, "keep-alive")) {
            return false;
        }
    }

    return true;
}
