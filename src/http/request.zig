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
    /// Read-only. Names are matched case-insensitively.
    headers: View = .{ .eql = http_header.eqlCanonical },
    /// Read-only, percent-decoded.
    query_params: View = .{},
    /// Read-only.
    path_params: View = .{},
    body: ?[]const u8 = null,
    /// The body's media type without parameters, set when the route has `consumes`.
    content_type: ?[]const u8 = null,
    /// The request's arena, freed once the response has been sent. Set before any handler or
    /// middleware runs.
    arena: mem.Allocator = undefined,

    /// The first value of a cookie. Names are case-sensitive.
    pub fn getCookie(self: *const Request, name: []const u8) ?[]const u8 {
        var it = self.getCookies(name);
        return it.next();
    }

    /// Every value of a cookie, in order: browsers send one per path and domain it was set for,
    /// the most specific path first.
    pub fn getCookies(self: *const Request, name: []const u8) cookie.Iterator {
        return .{ .headers = self.headers.getAll("Cookie"), .name = name };
    }

    /// The first value of a cookie that `signer` signed and that hasn't expired, decoded into
    /// the request's arena. Every value is tried, so a cookie planted with the same name (by a subdomain, for
    /// instance) can't hide the real one.
    pub fn getSignedCookie(self: *const Request, io: std.Io, signer: cookie.Signer, name: []const u8) mem.Allocator.Error!?[]const u8 {
        const now = std.Io.Clock.real.now(io).toSeconds();
        var it = self.getCookies(name);
        while (it.next()) |signed| {
            if (try cookie.verify(self.arena, signer, now, name, signed)) |value| return value;
        }
        return null;
    }

    /// The body as a form, allocated in the request's arena.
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

/// A pooled request, with the storage behind its read-only fields.
pub const Slot = struct {
    request: Request = .{ .method = undefined, .path = undefined, .version = undefined },
    headers: Fields,
    query_params: Fields,
    path_params: Params = .{},
    /// How far `bodyLength` has read a chunked body.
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

/// Points the request's read-only lists at their storage again, after it changed.
pub fn syncFields(self: *Request) void {
    const slot = slotOf(self);
    self.headers = slot.headers.view();
    self.query_params = slot.query_params.view();
    self.path_params = .{ .list = slot.path_params.items() };
}

pub fn bodyContentType(self: *const Request) HttpError![]const u8 {
    var values = self.headers.getAll("Content-Type");
    // RFC 9110 §8.3: a body without a type may be treated as application/octet-stream.
    const value = values.next() orelse return "application/octet-stream";
    while (values.next()) |other| {
        if (!ascii.eqlIgnoreCase(mem.trim(u8, other, " \t"), mem.trim(u8, value, " \t")))
            return HttpError.BadRequest;
    }
    return value;
}

/// Decodes a chunked body in place. `self.body` must hold exactly one complete chunked
/// message (as delimited by `bodyLength`); anything after the last chunk is an error.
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

        // cursor <= chunk.start, so the copy never overwrites framing that is still unread.
        std.mem.copyForwards(u8, out[cursor..], body[chunk.start..][0..chunk.len]);
        cursor += chunk.len;
    }
    self.body = body[0..cursor];
}

/// Returns how many of the bytes following the request head belong to this request's
/// body (for a chunked body, including its framing), or null if `data` does not hold the
/// whole body yet. Bytes after that belong to the next (pipelined) request. After null, call it
/// again with more of the same body; a chunked one continues where it stopped.
pub fn bodyLength(self: *Request, data: []const u8) !?usize {
    const content_length_header = self.headers.get("Content-Length");
    const transfer_encoding_header = self.headers.get("Transfer-Encoding");

    if (transfer_encoding_header) |transfer_encoding| {
        // A request must not have both (RFC 9112 §6.3); accepting it enables request smuggling.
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
    /// Offset of the chunk data.
    start: usize,
    /// Length of the chunk data; 0 for the last chunk.
    len: usize,
    /// Offset right after this chunk. For the last chunk, the end of the message
    /// (after the trailer section, which is ignored).
    next: usize,
};

/// Walks the chunks of a body that may still be arriving. `next` can be called again with more of
/// the same body: it continues where it stopped, so slow or tiny chunks are not parsed repeatedly.
const ChunkReader = struct {
    /// Offset of the chunk being read.
    pos: usize = 0,
    /// Its size line, once complete.
    line: ?struct { size: usize, end: usize } = null,
    /// The line or trailer section being read has no end before this offset.
    searched: usize = 0,

    /// The next chunk, or null if `data` doesn't hold all of it yet. Not to be called after the
    /// last chunk.
    fn next(self: *ChunkReader, data: []const u8) !?Chunk {
        if (self.line == null) {
            // The "\r" may have been the last byte searched.
            const line_end = mem.indexOfPos(u8, data, @max(self.pos, self.searched -| 1), "\r\n") orelse {
                self.searched = data.len;
                return null;
            };
            self.line = .{ .size = try parseChunkSize(data[self.pos..line_end]), .end = line_end + 2 };
            self.searched = line_end + 2;
        }
        const size = self.line.?.size;
        const start = self.line.?.end;

        if (size == 0) {
            // Last chunk: an optional trailer section, then an empty line.
            if (data.len < start + 2) return null;
            if (mem.eql(u8, data[start .. start + 2], "\r\n")) {
                return .{ .start = start, .len = 0, .next = start + 2 };
            }
            const trailer_end = mem.indexOfPos(u8, data, @max(start, self.searched -| 3), "\r\n\r\n") orelse {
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
    // Chunk extensions (";name=value") are allowed and ignored.
    if (mem.indexOfScalar(u8, size_str, ';')) |extension_start| {
        size_str = mem.trim(u8, size_str[0..extension_start], " \t");
    }
    if (size_str.len == 0) return error.InvalidCharacter;
    // std.fmt.parseInt also accepts signs and underscores, which are not valid here.
    for (size_str) |c| {
        if (!ascii.isHex(c)) return error.InvalidCharacter;
    }
    return std.fmt.parseInt(usize, size_str, 16);
}

/// Returns the length of the request head (request line + headers + the empty line),
/// or null if the head is not complete yet.
pub fn headLength(data: []const u8) ?usize {
    return headLengthFrom(data, 0);
}

/// Like `headLength`, when the first `searched` bytes are known not to hold a complete head.
pub fn headLengthFrom(data: []const u8, searched: usize) ?usize {
    var pos: usize = @max(3, searched);
    while (mem.indexOfScalarPos(u8, data, pos, '\n')) |lf| {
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

/// Returns the offset of the first header line.
fn parseRequestLine(self: *Request, request_raw: []u8) !usize {
    const method_end = mem.indexOfScalar(u8, request_raw, ' ') orelse return HttpError.BadRequest;
    self.method = std.meta.stringToEnum(std.http.Method, request_raw[0..method_end]) orelse return HttpError.MethodNotAllowed;

    const path_start = method_end + 1;
    const path_end = mem.indexOfScalarPos(u8, request_raw, path_start, ' ') orelse return HttpError.BadRequest;
    try parseTarget(self, request_raw[path_start..path_end]);

    const version_start = path_end + 1;
    const version_end = mem.indexOfScalarPos(u8, request_raw, version_start, '\r') orelse return HttpError.BadRequest;
    self.version = request_raw[version_start..version_end];
    for (supported_versions) |supported_version| {
        if (mem.eql(u8, self.version, supported_version)) break;
    } else {
        return HttpError.HttpVersionNotSupported;
    }
    return version_end + 2;
}

/// Splits the target into path and query parameters, percent-decoding both in place.
fn parseTarget(self: *Request, target: []u8) !void {
    const query_start = mem.indexOfScalar(u8, target, '?') orelse target.len;
    self.path = try percentDecode(target[0..query_start], .path);
    if (query_start == target.len) return;

    var query_iter = mem.splitScalar(u8, target[query_start + 1 ..], '&');
    while (query_iter.next()) |param_const| {
        const param = @constCast(param_const);
        if (mem.indexOfScalar(u8, param, '=')) |equals_pos| {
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

/// Parses the header lines from `start` up to the empty line; returns the offset after it.
fn parseHeaders(self: *Request, request_raw: []u8, start: usize) !usize {
    var i = start;
    var has_host_header = false;
    while (i < request_raw.len) {
        if (i + 1 < request_raw.len and request_raw[i] == '\r' and request_raw[i + 1] == '\n') {
            i += 2;
            break;
        }

        const line_end = mem.indexOfScalarPos(u8, request_raw, i, '\r') orelse return HttpError.BadRequest;
        if (line_end + 1 >= request_raw.len or request_raw[line_end + 1] != '\n') {
            return HttpError.BadRequest;
        }
        const colon_pos = mem.indexOfScalar(u8, request_raw[i..line_end], ':') orelse return HttpError.BadRequest;

        // No trimming of the name: whitespace before the colon must be rejected
        // (RFC 9112 §5.1), otherwise proxies and this server may disagree on the headers.
        const key = request_raw[i .. i + colon_pos];
        if (!http_header.isValidName(key)) {
            return HttpError.BadRequest;
        }
        const value = mem.trim(u8, request_raw[i + colon_pos + 1 .. line_end], " \t");

        http_header.canonicalize(key);

        // These decide how the request is routed and framed, so a repeated value is
        // ambiguous (and a request smuggling vector).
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
    if (std.Io.net.IpAddress.parseLiteral(host)) |_| {
        return true;
    } else |_| {
        var iterator = std.mem.splitScalar(u8, host, ':');
        if (iterator.next()) |hostname| {
            if (!isValidDomain(hostname)) return false;
            if (iterator.next()) |port| {
                return isValidPort(port);
            }
            return true;
        }
        return false;
    }
}

fn isValidPort(port: []const u8) bool {
    if (port.len == 0) return false;
    const p = std.fmt.parseInt(u16, port, 10) catch return false;
    return p > 0;
}

fn isValidDomain(domain: []const u8) bool {
    if (domain.len == 0 or domain.len > 253) {
        return false;
    }

    var labels = std.mem.splitScalar(u8, domain, '.');
    var label_count: usize = 0;

    while (labels.next()) |label| {
        label_count += 1;

        if (label.len == 0 or label.len > 63) {
            return false;
        }

        if (label[0] == '-' or label[label.len - 1] == '-') {
            return false;
        }

        for (label) |c| {
            if (!ascii.isAlphanumeric(c) and c != '-') {
                return false;
            }
        }
    }

    return label_count > 0;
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
