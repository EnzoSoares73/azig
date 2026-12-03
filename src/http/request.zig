const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const Fields = @import("fields.zig").Fields;
const ValueIterator = @import("fields.zig").ValueIterator;
const supported_versions = @import("../constants.zig").supported_versions;
const HttpError = @import("http_error.zig").HttpError;
const http_header = @import("header.zig");
const Params = @import("../routing/router.zig").Params;
const percent = @import("percent.zig");
const form = @import("form.zig");

pub fn GenericRequest(comptime RequestContext: type) type {
    return struct {
        method: []const u8,
        path: []const u8,
        version: []const u8,
        headers: Fields,
        query_params: Fields,
        path_params: Params,
        body: ?[]const u8,
        context: RequestContext,
        /// The body's media type without parameters, set when the route has `consumes`.
        content_type: ?[]const u8 = null,

        const Self = @This();

        pub fn init(allocator: mem.Allocator) Self {
            return Self{
                .body = null,
                .headers = Fields.init(allocator),
                .query_params = Fields.init(allocator),
                .path_params = .{},
                .method = undefined,
                .path = undefined,
                .version = undefined,
                .context = undefined,
            };
        }

        pub fn reset(self: *Self) void {
            self.headers.reset();
            self.query_params.reset();
            self.body = null;
            self.content_type = null;
            self.path_params = .{};
            self.method = undefined;
            self.path = undefined;
            self.version = undefined;
            self.context = undefined;
        }

        pub fn deinit(self: *Self) void {
            self.headers.deinit();
            self.query_params.deinit();
            self.* = undefined;
        }

        /// The first value of a header. `name` must be canonical (`Content-Length`, not
        /// `content-length`): the parser stores names that way.
        pub fn getHeader(self: *const Self, name: []const u8) ?[]const u8 {
            return self.headers.get(name);
        }

        /// Every value of a header, in order. `name` must be canonical, as in `getHeader`.
        pub fn getHeaders(self: *const Self, name: []const u8) ValueIterator {
            return self.headers.getAll(name);
        }

        pub fn bodyContentType(self: *const Self) HttpError![]const u8 {
            var values = self.getHeaders("Content-Type");
            // RFC 9110 §8.3: a body without a type may be treated as application/octet-stream.
            const value = values.next() orelse return "application/octet-stream";
            while (values.next()) |other| {
                if (!ascii.eqlIgnoreCase(mem.trim(u8, other, " \t"), mem.trim(u8, value, " \t")))
                    return HttpError.BadRequest;
            }
            return value;
        }

        pub fn parseForm(self: *const Self, arena: mem.Allocator, options: form.Options) (HttpError || mem.Allocator.Error)!form.FormData {
            const body = self.body orelse return .empty(arena);
            if (body.len == 0) return .empty(arena);
            return form.parse(arena, try self.bodyContentType(), body, options) catch |err| switch (err) {
                error.InvalidContentType, error.InvalidBody => HttpError.BadRequest,
                error.Unsupported => HttpError.UnsupportedMediaType,
                error.TooLarge => HttpError.PayloadTooLarge,
                error.OutOfMemory => error.OutOfMemory,
            };
        }

        /// Decodes a chunked body in place. `self.body` must hold exactly one complete chunked
        /// message (as delimited by `bodyLength`); anything after the last chunk is an error.
        pub fn parseChunkedBody(self: *Self) !void {
            const body = self.body orelse return;
            const out = @constCast(body);

            var pos: usize = 0;
            var cursor: usize = 0;
            while (true) {
                const chunk = (try nextChunk(body, pos)) orelse return HttpError.BadRequest;
                if (chunk.len == 0) {
                    if (chunk.next != body.len) {
                        return HttpError.BadRequest;
                    }
                    break;
                }

                // cursor <= chunk.start, so the copy never overwrites framing that is still unread.
                std.mem.copyForwards(u8, out[cursor..], body[chunk.start..][0..chunk.len]);
                cursor += chunk.len;
                pos = chunk.next;
            }
            self.body = body[0..cursor];
        }

        /// Returns how many of the bytes following the request head belong to this request's
        /// body (for a chunked body, including its framing), or null if `data` does not hold the
        /// whole body yet. Bytes after that belong to the next (pipelined) request.
        pub fn bodyLength(self: *Self, data: []const u8) !?usize {
            const content_length_header = self.getHeader("Content-Length");
            const transfer_encoding_header = self.getHeader("Transfer-Encoding");

            if (transfer_encoding_header) |transfer_encoding| {
                // A request must not have both (RFC 9112 §6.3); accepting it enables request smuggling.
                if (content_length_header != null) {
                    return HttpError.BadRequest;
                }
                if (!ascii.eqlIgnoreCase(transfer_encoding, "chunked")) {
                    return HttpError.BadRequest;
                }

                var pos: usize = 0;
                while (try nextChunk(data, pos)) |chunk| {
                    if (chunk.len == 0) {
                        return chunk.next;
                    }
                    pos = chunk.next;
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

        /// Parses the chunk starting at `pos`. Returns null if `data` doesn't hold all of it yet.
        fn nextChunk(data: []const u8, pos: usize) !?Chunk {
            const line_end = mem.indexOfPos(u8, data, pos, "\r\n") orelse return null;

            var size_str = data[pos..line_end];
            // Chunk extensions (";name=value") are allowed and ignored.
            if (mem.indexOfScalar(u8, size_str, ';')) |extension_start| {
                size_str = mem.trim(u8, size_str[0..extension_start], " \t");
            }
            if (size_str.len == 0) return error.InvalidCharacter;
            // std.fmt.parseInt also accepts signs and underscores, which are not valid here.
            for (size_str) |c| {
                if (!ascii.isHex(c)) return error.InvalidCharacter;
            }
            const size = try std.fmt.parseInt(usize, size_str, 16);

            const start = line_end + 2;

            if (size == 0) {
                // Last chunk: an optional trailer section, then an empty line.
                if (data.len < start + 2) return null;
                if (mem.eql(u8, data[start .. start + 2], "\r\n")) {
                    return .{ .start = start, .len = 0, .next = start + 2 };
                }
                const trailer_end = mem.indexOfPos(u8, data, start, "\r\n\r\n") orelse return null;
                return .{ .start = start, .len = 0, .next = trailer_end + 4 };
            }

            // Written to avoid overflowing on huge chunk sizes.
            const available = data.len - start;
            if (size > available or available - size < 2) return null;
            if (!mem.eql(u8, data[start + size ..][0..2], "\r\n")) {
                return HttpError.BadRequest;
            }
            return .{ .start = start, .len = size, .next = start + size + 2 };
        }

        /// Returns the length of the request head (request line + headers + the empty line),
        /// or null if the head is not complete yet.
        pub fn headLength(data: []const u8) ?usize {
            var pos: usize = 3;
            while (mem.indexOfScalarPos(u8, data, pos, '\n')) |lf| {
                if (data[lf - 1] == '\r' and data[lf - 2] == '\n' and data[lf - 3] == '\r') {
                    return lf + 1;
                }
                pos = lf + 1;
            }
            return null;
        }

        fn isValidMethod(method: []const u8, allowed_methods: []const []const u8) bool {
            for (allowed_methods) |allowed_method| {
                if (std.mem.eql(u8, method, allowed_method)) {
                    return true;
                }
            }
            return false;
        }

        pub fn parseRequest(self: *Self, request_raw: []u8, allowed_methods: []const []const u8) !void {
            const headers_start = try self.parseRequestLine(request_raw, allowed_methods);
            const body_start = try self.parseHeaders(request_raw, headers_start);
            if (body_start < request_raw.len) {
                self.body = request_raw[body_start..];
            }
        }

        /// Returns the offset of the first header line.
        fn parseRequestLine(self: *Self, request_raw: []u8, allowed_methods: []const []const u8) !usize {
            const method_end = mem.indexOfScalar(u8, request_raw, ' ') orelse return HttpError.BadRequest;
            self.method = request_raw[0..method_end];
            if (!isValidMethod(self.method, allowed_methods)) {
                return HttpError.MethodNotAllowed;
            }

            const path_start = method_end + 1;
            const path_end = mem.indexOfScalarPos(u8, request_raw, path_start, ' ') orelse return HttpError.BadRequest;
            try self.parseTarget(request_raw[path_start..path_end]);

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
        fn parseTarget(self: *Self, target: []u8) !void {
            const query_start = mem.indexOfScalar(u8, target, '?') orelse target.len;
            self.path = try percentDecode(target[0..query_start], .path);
            if (query_start == target.len) return;

            var query_iter = mem.splitScalar(u8, target[query_start + 1 ..], '&');
            while (query_iter.next()) |param_const| {
                const param = @constCast(param_const);
                if (mem.indexOfScalar(u8, param, '=')) |equals_pos| {
                    try self.query_params.append(
                        try percentDecode(param[0..equals_pos], .query),
                        try percentDecode(param[equals_pos + 1 ..], .query),
                    );
                } else if (param.len > 0) {
                    try self.query_params.append(try percentDecode(param, .query), "");
                }
            }
        }

        fn percentDecode(buf: []u8, comptime mode: percent.Mode) HttpError![]u8 {
            return percent.decode(buf, buf, mode) catch HttpError.BadRequest;
        }

        /// Parses the header lines from `start` up to the empty line; returns the offset after it.
        fn parseHeaders(self: *Self, request_raw: []u8, start: usize) !usize {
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

                capitalizeHeaderName(key);

                // These decide how the request is routed and framed, so a repeated value is
                // ambiguous (and a request smuggling vector).
                if (isSingletonHeader(key) and self.headers.get(key) != null) {
                    return HttpError.BadRequest;
                }
                try self.headers.append(key, value);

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

        fn capitalizeHeaderName(name: []u8) void {
            var capitalize = true;
            for (name) |*c| {
                if (capitalize and ascii.isAlphabetic(c.*)) {
                    c.* = ascii.toUpper(c.*);
                    capitalize = false;
                } else {
                    c.* = ascii.toLower(c.*);
                    capitalize = (c.* == '-');
                }
            }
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

        pub fn isKeepAlive(self: *Self) bool {
            const connection_header = self.getHeader("Connection");

            if (connection_header) |header| {
                if (!std.ascii.eqlIgnoreCase(header, "keep-alive")) {
                    return false;
                }
            }

            return true;
        }
    };
}
