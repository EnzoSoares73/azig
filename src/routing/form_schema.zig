const std = @import("std");
const mem = std.mem;
const sv = @import("schema_validator");
const form = @import("../http/form.zig");
const negotiation = @import("../http/negotiation.zig");

pub const File = form.File;
pub const Issue = sv.Issue;

const multipart_type = form.multipart_type;
const urlencoded_type = form.urlencoded_type;
const default_limits: form.Options = .{};

pub const FileConfig = struct {
    required: bool = true,
    max_size: ?usize = null,
    /// Media ranges the declared `Content-Type` of the file must match, such as `image/*`.
    types: []const []const u8 = &.{},
};

pub const FilesConfig = struct {
    required: bool = true,
    max_count: ?usize = null,
    max_size: ?usize = null,
    types: []const []const u8 = &.{},
};

const FieldAttributes = std.builtin.Type.Struct.FieldAttributes;

const FileField = struct {
    multiple: bool,
    required: bool,
    max_count: ?usize,
    max_size: ?usize,
    types: []const []const u8,
};

pub fn FormFile(comptime config: FileConfig) type {
    checkTypes(config.types);
    return struct {
        pub const form_file: FileField = .{
            .multiple = false,
            .required = config.required,
            .max_count = null,
            .max_size = config.max_size,
            .types = config.types,
        };
        pub const Type = File;
    };
}

pub fn FormFiles(comptime config: FilesConfig) type {
    checkTypes(config.types);
    return struct {
        pub const form_file: FileField = .{
            .multiple = true,
            .required = config.required,
            .max_count = config.max_count,
            .max_size = config.max_size,
            .types = config.types,
        };
        pub const Type = []const File;
    };
}

fn checkTypes(comptime types: []const []const u8) void {
    for (types) |range| {
        if (!negotiation.isMediaRange(range))
            @compileError("\"" ++ range ++ "\" in types is not a type/subtype, type/* or */* without parameters");
    }
}

fn isFile(comptime V: type) bool {
    return @hasDecl(V, "form_file");
}

pub const FormConfig = struct {
    required: bool = true,
    max_parts: u16 = default_limits.max_parts,
    max_part_header_size: u32 = default_limits.max_part_header_size,
};

/// The file field a plain struct's field of type `F` stands for, or null for a text field.
fn plainFile(comptime F: type, comptime has_default: bool) ?FileField {
    const optional = @typeInfo(F) == .optional;
    const X = if (optional) @typeInfo(F).optional.child else F;
    if (X != File and X != []const File) return null;
    return .{
        .multiple = X != File,
        .required = !optional and !has_default,
        .max_count = null,
        .max_size = null,
        .types = &.{},
    };
}

/// The default value of a field of `T`, or null.
fn defaultOf(comptime T: type, comptime name: []const u8) @FieldType(T, name) {
    const attrs = @typeInfo(T).@"struct".field_attrs[std.meta.fieldIndex(T, name).?];
    return attrs.defaultValue(@FieldType(T, name)) orelse return null;
}

/// The fields of a form, by how they are sent.
const Fields = struct {
    text: []const []const u8 = &.{},
    files: []const NamedFile = &.{},
};

const NamedFile = struct { name: []const u8, field: FileField };

fn isPlain(comptime definition: anytype) bool {
    return @TypeOf(definition) == type;
}

fn checkDefinition(comptime definition: anytype) void {
    if (!isPlain(definition)) return;
    const ok = @typeInfo(definition) == .@"struct" and !@typeInfo(definition).@"struct".is_tuple and !@hasDecl(definition, "fromValue");
    if (!ok) @compileError("Form takes a plain struct or a literal of validators, like .{ .name = sv.String(.{}) }, got " ++ @typeName(definition));
}

fn fieldsOf(comptime definition: anytype) Fields {
    const info = @typeInfo(if (isPlain(definition)) definition else @TypeOf(definition)).@"struct";
    var out: Fields = .{};
    for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        const file: ?FileField = if (isPlain(definition))
            plainFile(F, attrs.default_value_ptr != null)
        else if (isFile(@field(definition, name))) @field(definition, name).form_file else null;
        if (file) |field| {
            out.files = out.files ++ &[_]NamedFile{.{ .name = name, .field = field }};
        } else {
            out.text = out.text ++ &[_][]const u8{name};
        }
    }
    return out;
}

/// The schema of the text fields `names` of a plain struct.
fn PlainText(comptime T: type, comptime names: []const []const u8) type {
    const info = @typeInfo(T).@"struct";
    var types: [names.len]type = undefined;
    var attrs: [names.len]FieldAttributes = undefined;
    var i: usize = 0;
    for (info.field_types, info.field_attrs) |F, a| {
        if (plainFile(F, a.default_value_ptr != null) != null) continue;
        types[i] = F;
        attrs[i] = a;
        i += 1;
    }
    const S = sv.Derive(@Struct(.auto, null, names, &types, &attrs), .{});
    for (names) |name| {
        const V = @field(S.schema_fields, name);
        const Item = if (@hasDecl(V, "ItemValidator")) V.ItemValidator else V;
        if (!@hasDecl(Item, "fromText"))
            @compileError("Form field '" ++ name ++ "' of " ++ @typeName(T) ++
                " can't be read from a form; use numbers, bool, []const u8, enums, slices of those, azig.File or []const azig.File");
    }
    return S;
}

/// The schema of the text fields `names` of a literal of validators.
fn LiteralText(comptime definition: anytype, comptime names: []const []const u8) type {
    var types: [names.len]type = undefined;
    var attrs: [names.len]FieldAttributes = undefined;
    for (names, &types, &attrs) |name, *T, *a| {
        T.* = type;
        a.* = .{ .@"comptime" = true, .default_value_ptr = &@field(definition, name) };
    }
    const Definition = @Struct(.auto, null, names, &types, &attrs);
    return sv.Schema(Definition{}, .{});
}

/// What a literal of validators parses into: `TextValue`'s fields and the files, as declared.
fn LiteralValue(comptime definition: anytype, comptime TextValue: type) type {
    const names = @typeInfo(@TypeOf(definition)).@"struct".field_names;
    var types: [names.len]type = undefined;
    var attrs: [names.len]FieldAttributes = undefined;
    for (names, &types, &attrs) |name, *T, *a| {
        const V = @field(definition, name);
        if (isFile(V)) {
            T.* = if (V.form_file.required) V.Type else ?V.Type;
            a.* = if (V.form_file.required) .{} else .{ .default_value_ptr = &@as(?V.Type, null) };
        } else {
            T.* = @FieldType(TextValue, name);
            a.* = .{};
        }
    }
    return @Struct(.auto, null, names, &types, &attrs);
}

/// A form body schema for `Body`. `definition` is a plain struct, whose files are `File` or
/// `[]const File` fields, or a literal with schema-validator validators for text fields, and
/// `FormFile` and `FormFiles` for files.
pub fn Form(comptime definition: anytype, comptime config: FormConfig) type {
    checkDefinition(definition);
    const fields = fieldsOf(definition);
    const Text = if (isPlain(definition)) PlainText(definition, fields.text) else LiteralText(definition, fields.text);

    return struct {
        pub const form_schema = true;
        pub const required = config.required;
        pub const Type = if (isPlain(definition)) definition else LiteralValue(definition, Text.Type);
        /// Files can only be sent as multipart.
        pub const media_types: []const []const u8 = if (fields.files.len > 0)
            &.{multipart_type}
        else
            &.{ multipart_type, urlencoded_type };

        pub fn accepts(comptime media_type: []const u8) bool {
            for (media_types) |m| {
                if (std.ascii.eqlIgnoreCase(m, media_type)) return true;
            }
            return false;
        }

        pub const Outcome = struct {
            value: ?Type,
            issues: []const Issue,
            malformed: bool = false,
        };

        pub const Error = error{ InvalidContentType, Unsupported, TooLarge, OutOfMemory };

        /// `content_type` must already be one of `media_types`.
        pub fn parseLeaky(arena: mem.Allocator, content_type: []const u8, body: []const u8) Error!Outcome {
            const data = form.parse(arena, content_type, body, .{
                .max_parts = config.max_parts,
                .max_part_header_size = config.max_part_header_size,
            }) catch |err| switch (err) {
                error.InvalidBody => return .{ .value = null, .issues = try malformedIssues(arena, content_type), .malformed = true },
                else => |e| return e,
            };

            var issues: std.ArrayList(Issue) = .empty;
            const text = try Text.parseFieldsLeaky(arena, data.fields.items());
            try checkText(arena, &data, fields.text, text.issues(), &issues);
            inline for (fields.files) |file| try checkFiles(arena, &data, file.name, file.field, &issues);
            if (issues.items.len > 0) return .{ .value = null, .issues = issues.items };

            var out: Type = undefined;
            const text_value = text.value().?;
            inline for (fields.text) |name| @field(out, name) = @field(text_value, name);
            inline for (fields.files) |file| @field(out, file.name) = try fileValue(arena, &data, Type, file);
            return .{ .value = out, .issues = &.{} };
        }
    };
}

fn malformedIssues(arena: mem.Allocator, content_type: []const u8) ![]const Issue {
    const media = negotiation.matchContentType(&form.media_types, content_type) catch multipart_type;
    const issues = try arena.alloc(Issue, 1);
    issues[0] = .{ .code = .{ .custom = try std.fmt.allocPrint(arena, "must be valid {s}", .{media}) } };
    return issues;
}

/// Adds the issues `found` in the text fields `names`, and those of the ones sent as files.
fn checkText(arena: mem.Allocator, data: *const form.FormData, comptime names: []const []const u8, found: []const Issue, issues: *std.ArrayList(Issue)) !void {
    for (found) |issue| {
        if (!sentAsFileInstead(data, names, issue)) try issues.append(arena, issue);
    }
    inline for (names) |name| {
        if (data.file(name) != null) try issues.append(arena, fieldIssue(name, .{ .custom = "must not be a file" }));
    }
}

/// schema-validator reports a text field sent as a file as missing; `checkText` reports
/// `must not be a file` instead.
fn sentAsFileInstead(data: *const form.FormData, comptime names: []const []const u8, issue: Issue) bool {
    if (issue.code != .required or issue.segments.len != 1) return false;
    const field = switch (issue.segments[0]) {
        .field => |f| f,
        .index => return false,
    };
    inline for (names) |name| {
        if (mem.eql(u8, field, name)) return data.file(name) != null;
    }
    return false;
}

/// The value of the field `file` of `T`, once `checkFiles` has passed.
fn fileValue(arena: mem.Allocator, data: *const form.FormData, comptime T: type, comptime file: NamedFile) !@FieldType(T, file.name) {
    if (!file.field.multiple) {
        if (file.field.required) return data.file(file.name).?;
        return data.file(file.name) orelse comptime defaultOf(T, file.name);
    }
    var list: std.ArrayList(File) = .empty;
    var it = data.files(file.name);
    while (it.next()) |f| try list.append(arena, f);
    if (!file.field.required and list.items.len == 0) return comptime defaultOf(T, file.name);
    return list.items;
}

fn fieldIssue(comptime name: []const u8, code: sv.Code) Issue {
    return .{ .segments = &.{.{ .field = name }}, .code = code };
}

fn checkFiles(arena: mem.Allocator, data: *const form.FormData, comptime name: []const u8, comptime field: FileField, issues: *std.ArrayList(Issue)) !void {
    var count: usize = 0;
    var it = data.files(name);
    while (it.next()) |_| count += 1;

    if (count == 0) {
        if (data.fields.get(name) != null) {
            try issues.append(arena, fieldIssue(name, .{ .custom = "must be a file" }));
        } else if (field.required) {
            try issues.append(arena, fieldIssue(name, .required));
        }
        return;
    }
    if (!field.multiple and count > 1) {
        try issues.append(arena, fieldIssue(name, .repeated));
        return;
    }
    if (field.max_count) |max| {
        if (count > max) try issues.append(arena, fieldIssue(name, .{ .custom = std.fmt.comptimePrint("must have at most {d} files", .{max}) }));
    }

    it = data.files(name);
    var i: usize = 0;
    while (it.next()) |file| : (i += 1) {
        const segments: []const sv.extend.Path.Segment = if (field.multiple)
            try arena.dupe(sv.extend.Path.Segment, &.{ .{ .field = name }, .{ .index = i } })
        else
            &.{.{ .field = name }};
        if (field.max_size) |max| {
            if (file.data.len > max) try issues.append(arena, .{ .segments = segments, .code = .{ .custom = std.fmt.comptimePrint("must be at most {d} bytes", .{max}) } });
        }
        if (field.types.len > 0) {
            if (negotiation.matchContentType(field.types, file.content_type)) |_| {} else |_| {
                try issues.append(arena, .{ .segments = segments, .code = .{ .one_of = field.types } });
            }
        }
    }
}

const testing = std.testing;

const Upload = Form(.{
    .title = sv.String(.{ .min = 1, .max = 10 }),
    .tags = sv.Array(sv.String(.{}), .{ .required = false }),
    .avatar = FormFile(.{ .max_size = 4, .types = &.{ "image/png", "image/jpeg" } }),
    .attachments = FormFiles(.{ .required = false, .max_count = 2, .types = &.{"text/*"} }),
}, .{});

fn multipartBody(comptime parts: []const [3][]const u8) []const u8 {
    var out: []const u8 = "";
    for (parts) |p| {
        out = out ++ "--B\r\nContent-Disposition: form-data; name=\"" ++ p[0] ++ "\"";
        if (p[1].len > 0) out = out ++ "; filename=\"f\"\r\nContent-Type: " ++ p[1];
        out = out ++ "\r\n\r\n" ++ p[2] ++ "\r\n";
    }
    return out ++ "--B--";
}

const multipart_header = "multipart/form-data; boundary=B";

fn expectIssues(outcome: anytype, expected: []const [2][]const u8) !void {
    try testing.expect(outcome.value == null);
    var buf: [256]u8 = undefined;
    for (outcome.issues, 0..) |issue, i| {
        if (i >= expected.len) {
            std.debug.print("unexpected issue: {f}\n", .{issue.formatWith(sv.English{})});
            return error.TestUnexpectedResult;
        }
        try testing.expectEqualStrings(expected[i][0], try std.fmt.bufPrint(&buf, "{f}", .{issue.path("")}));
        var w: std.Io.Writer = .fixed(&buf);
        try sv.English.writeCode(issue.code, &w);
        try testing.expectEqualStrings(expected[i][1], w.buffered());
    }
    try testing.expectEqual(expected.len, outcome.issues.len);
}

test "types: required files are values, optional ones optionals, text fields as in schema-validator" {
    try testing.expectEqual(File, @FieldType(Upload.Type, "avatar"));
    try testing.expectEqual(?[]const File, @FieldType(Upload.Type, "attachments"));
    try testing.expectEqual([]const u8, @FieldType(Upload.Type, "title"));
    try testing.expectEqual(?[]const []const u8, @FieldType(Upload.Type, "tags"));
    try testing.expectEqualSlices([]const u8, &.{multipart_type}, Upload.media_types);
    const TextOnly = Form(.{ .q = sv.String(.{}) }, .{});
    try testing.expectEqual(@as(usize, 2), TextOnly.media_types.len);
    const FilesOnly = Form(.{ .f = FormFile(.{}) }, .{});
    try testing.expectEqual(File, @FieldType(FilesOnly.Type, "f"));
}

test "a valid form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = comptime multipartBody(&.{
        .{ "title", "", "Hi" },
        .{ "tags", "", "a" },
        .{ "tags", "", "b" },
        .{ "avatar", "image/png", "PNG" },
        .{ "attachments", "text/plain", "one" },
        .{ "attachments", "text/csv", "two" },
        .{ "ignored", "", "x" },
    });
    const outcome = try Upload.parseLeaky(arena.allocator(), multipart_header, body);
    const v = outcome.value.?;
    try testing.expectEqualStrings("Hi", v.title);
    try testing.expectEqual(@as(usize, 2), v.tags.?.len);
    try testing.expectEqualStrings("b", v.tags.?[1]);
    try testing.expectEqualStrings("PNG", v.avatar.data);
    try testing.expectEqualStrings("image/png", v.avatar.content_type);
    try testing.expectEqual(@as(usize, 2), v.attachments.?.len);
    try testing.expectEqualStrings("two", v.attachments.?[1].data);
}

test "optional fields and files may be missing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = comptime multipartBody(&.{ .{ "title", "", "Hi" }, .{ "avatar", "image/jpeg", "J" } });
    const v = (try Upload.parseLeaky(arena.allocator(), multipart_header, body)).value.?;
    try testing.expect(v.tags == null);
    try testing.expect(v.attachments == null);
}

test "every issue is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = comptime multipartBody(&.{
        .{ "title", "", "much too long" },
        .{ "avatar", "image/gif", "GIF89a" },
        .{ "attachments", "text/plain", "1" },
        .{ "attachments", "image/png", "2" },
        .{ "attachments", "text/plain", "3" },
    });
    try expectIssues(try Upload.parseLeaky(arena.allocator(), multipart_header, body), &.{
        .{ "title", "must be at most 10 characters" },
        .{ "avatar", "must be at most 4 bytes" },
        .{ "avatar", "must be one of \"image/png\", \"image/jpeg\"" },
        .{ "attachments", "must have at most 2 files" },
        .{ "attachments[1]", "must be one of \"text/*\"" },
    });
}

test "missing fields, repeated files and kind mismatches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectIssues(try Upload.parseLeaky(a, multipart_header, "--B--"), &.{
        .{ "title", "is required" },
        .{ "avatar", "is required" },
    });

    const repeated = comptime multipartBody(&.{ .{ "title", "", "x" }, .{ "avatar", "image/png", "1" }, .{ "avatar", "image/png", "2" } });
    try expectIssues(try Upload.parseLeaky(a, multipart_header, repeated), &.{.{ "avatar", "must not be repeated" }});

    const swapped = comptime multipartBody(&.{ .{ "title", "text/plain", "x" }, .{ "avatar", "", "not a file" } });
    try expectIssues(try Upload.parseLeaky(a, multipart_header, swapped), &.{
        .{ "title", "must not be a file" },
        .{ "avatar", "must be a file" },
    });
}

test "plain structs" {
    const Role = enum { admin, member };
    const Plain = struct {
        title: []const u8,
        photo: File,
        role: Role = .member,
        year: ?u16,
        tags: []const []const u8 = &.{},
        cover: ?File,
        extras: []const File = &.{},
        more: ?[]const File = null,
    };
    const F = Form(Plain, .{});
    try testing.expectEqual(Plain, F.Type);
    try testing.expectEqualSlices([]const u8, &.{multipart_type}, F.media_types);
    try testing.expectEqual(@as(usize, 2), Form(struct { q: []const u8 }, .{}).media_types.len);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const minimal = comptime multipartBody(&.{ .{ "title", "", "Hi" }, .{ "photo", "image/png", "PNG" } });
    const v = (try F.parseLeaky(a, multipart_header, minimal)).value.?;
    try testing.expectEqualStrings("PNG", v.photo.data);
    try testing.expectEqual(.member, v.role);
    try testing.expectEqual(null, v.year);
    try testing.expectEqual(0, v.tags.len);
    try testing.expectEqual(null, v.cover);
    try testing.expectEqual(0, v.extras.len);
    try testing.expectEqual(null, v.more);

    const full = comptime multipartBody(&.{
        .{ "title", "", "Hi" },           .{ "photo", "image/png", "PNG" }, .{ "role", "", "admin" },
        .{ "year", "", "1999" },          .{ "tags", "", "a" },             .{ "cover", "image/gif", "GIF" },
        .{ "extras", "text/plain", "1" }, .{ "extras", "text/plain", "2" }, .{ "more", "text/plain", "3" },
    });
    const w = (try F.parseLeaky(a, multipart_header, full)).value.?;
    try testing.expectEqual(.admin, w.role);
    try testing.expectEqual(1999, w.year);
    try testing.expectEqualStrings("a", w.tags[0]);
    try testing.expectEqualStrings("GIF", w.cover.?.data);
    try testing.expectEqualStrings("2", w.extras[1].data);
    try testing.expectEqualStrings("3", w.more.?[0].data);

    try expectIssues(try F.parseLeaky(a, multipart_header, "--B--"), &.{
        .{ "title", "is required" },
        .{ "photo", "is required" },
    });
}

test "an empty file input counts as no file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = "--B\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nx\r\n" ++
        "--B\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--B--";
    try expectIssues(try Upload.parseLeaky(arena.allocator(), multipart_header, body), &.{.{ "avatar", "is required" }});
}

test "malformed bodies, urlencoded forms and limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outcome = try Upload.parseLeaky(a, multipart_header, "--B\r\nno headers");
    try testing.expect(outcome.malformed);
    try expectIssues(outcome, &.{.{ "", "must be valid multipart/form-data" }});

    const Search = Form(.{ .q = sv.String(.{}), .page = sv.Number(u32, .{ .required = false }) }, .{ .max_parts = 2 });
    const v = (try Search.parseLeaky(a, urlencoded_type, "q=zig+http&page=2")).value.?;
    try testing.expectEqualStrings("zig http", v.q);
    try testing.expectEqual(@as(?u32, 2), v.page);
    const bad = try Search.parseLeaky(a, urlencoded_type, "q=%zz");
    try expectIssues(bad, &.{.{ "", "must be valid application/x-www-form-urlencoded" }});
    try testing.expectError(error.TooLarge, Search.parseLeaky(a, urlencoded_type, "q=1&q=2&q=3"));
    try testing.expectError(error.InvalidContentType, Upload.parseLeaky(a, "multipart/form-data", "--B--"));
}

fn WideBody(comptime field_count: usize) type {
    @setEvalBranchQuota(100_000);
    var names: [field_count][:0]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("field_{d}", .{i});
    const default: []const u8 = "-";
    const attrs: FieldAttributes = .{ .default_value_ptr = @ptrCast(&default) };
    return @Struct(.auto, null, &names, &@splat([]const u8), &@splat(attrs));
}

test "plain structs with many fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const F = Form(WideBody(60), .{});
    const value = (try F.parseLeaky(arena.allocator(), urlencoded_type, "field_59=x")).value.?;
    try testing.expectEqualStrings("-", value.field_0);
    try testing.expectEqualStrings("x", value.field_59);
}
