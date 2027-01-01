//! custom_types: enum, composite, and base types from Zig, shaped like pgrx's
//! custom types example.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const pguana = @import("pguana");

const Mood = enum { sad, ok, happy };

const Point = struct {
    x: f64,
    y: f64,
};

const Ipv4 = struct {
    octets: [4]u8,

    pub fn parse(text: []const u8) !Ipv4 {
        const slash = mem.findScalar(u8, text, '/');
        const addr = if (slash) |idx| text[0..idx] else text;
        var out: [4]u8 = undefined;
        var it = mem.splitScalar(u8, addr, '.');
        var i: usize = 0;
        while (it.next()) |part| {
            if (i >= 4) return error.InvalidIpv4;
            out[i] = try std.fmt.parseInt(u8, part, 10);
            i += 1;
        }
        if (i != 4) return error.InvalidIpv4;
        return .{ .octets = out };
    }

    pub fn format(self: Ipv4, allocator: Allocator) ![]u8 {
        return allocator.print(
            "{d}.{d}.{d}.{d}",
            .{ self.octets[0], self.octets[1], self.octets[2], self.octets[3] },
        );
    }
};

const Tag = struct {
    raw: u64,

    pub fn encode(self: Tag, allocator: Allocator) ![]u8 {
        const out = try allocator.alloc(u8, 8);
        mem.writeInt(u64, out[0..8], self.raw, .big);
        return out;
    }

    pub fn decode(bytes: []const u8) !Tag {
        if (bytes.len != 8) return error.InvalidTag;
        return .{ .raw = mem.readInt(u64, bytes[0..8], .big) };
    }
};

pub const extension = pguana.extension(.{
    .types = .{
        .mood = pguana.enumType(Mood, .{}),
        .point2d = pguana.composite(Point, .{}),
        .tag = pguana.base(Tag, .{
            .encode = Tag.encode,
            .decode = Tag.decode,
        }),
        .ip4 = pguana.alias(Ipv4, .{
            .sql = "inet",
            .parse = Ipv4.parse,
            .format = Ipv4.format,
        }),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE mood_notes (mood mood NOT NULL, note text);",
            .{ .name = "mood_notes", .bootstrap = true },
        ),
    },
    .functions = .{
        .mood_up = pguana.function(moodUp, .{
            .args = .{"mood"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .moods_up = pguana.function(moodsUp, .{
            .args = .{"moods"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .point_add = pguana.function(pointAdd, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .points_shift = pguana.function(pointsShift, .{
            .args = .{ "points", "dx", "dy" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .tag_bump = pguana.function(tagBump, .{
            .args = .{"tag"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .tag_bump_array = pguana.function(tagBumpArray, .{
            .args = .{"tags"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .uuid_echo = pguana.function(uuidEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .uuids_echo = pguana.function(uuidsEcho, .{
            .args = .{"values"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .date_echo = pguana.function(dateEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .time_echo = pguana.function(timeEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .timetz_echo = pguana.function(timetzEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .timestamp_echo = pguana.function(timestampEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .timestamptz_echo = pguana.function(timestamptzEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .interval_echo = pguana.function(intervalEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .oid_echo = pguana.function(oidEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .name_echo = pguana.function(nameEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .char_echo = pguana.function(charEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .json_echo = pguana.function(jsonEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .jsonb_echo = pguana.function(jsonbEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .numeric_echo = pguana.function(numericEcho, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .json_text = pguana.function(jsonText, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .jsonb_text = pguana.function(jsonbText, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .numeric_text = pguana.function(numericText, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .ip4_echo = pguana.function(ip4Echo, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .points_set = pguana.function(pointsSet, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn moodUp(mood: Mood) Mood {
    return switch (mood) {
        .sad => .ok,
        .ok => .happy,
        .happy => .happy,
    };
}

fn moodsUp(moods: []const Mood) ![]const Mood {
    const out = try pguana.allocator.alloc(Mood, moods.len);
    for (moods, 0..) |mood, i| out[i] = moodUp(mood);
    return out;
}

fn pointAdd(a: Point, b: Point) Point {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn pointsShift(points: []const Point, dx: f64, dy: f64) ![]const Point {
    const out = try pguana.allocator.alloc(Point, points.len);
    for (points, 0..) |p, i| {
        out[i] = .{ .x = p.x + dx, .y = p.y + dy };
    }
    return out;
}

fn tagBump(tag: Tag) Tag {
    return .{ .raw = tag.raw + 1 };
}

fn tagBumpArray(tags: []const Tag) ![]const Tag {
    const out = try pguana.allocator.alloc(Tag, tags.len);
    for (tags, 0..) |tag, i| out[i] = tagBump(tag);
    return out;
}

fn uuidEcho(value: pguana.Uuid) pguana.Uuid {
    return value;
}

fn uuidsEcho(values: []const pguana.Uuid) []const pguana.Uuid {
    return values;
}

fn dateEcho(value: pguana.Date) pguana.Date {
    return value;
}

fn timeEcho(value: pguana.Time) pguana.Time {
    return value;
}

fn timetzEcho(value: pguana.TimeTz) pguana.TimeTz {
    return value;
}

fn timestampEcho(value: pguana.Timestamp) pguana.Timestamp {
    return value;
}

fn timestamptzEcho(value: pguana.TimestampTz) pguana.TimestampTz {
    return value;
}

fn intervalEcho(value: pguana.Interval) pguana.Interval {
    return value;
}

fn oidEcho(value: pguana.Oid) pguana.Oid {
    return value;
}

fn nameEcho(value: pguana.Name) pguana.Name {
    return value;
}

fn charEcho(value: pguana.Char) pguana.Char {
    return value;
}

fn jsonEcho(value: pguana.Json) pguana.Json {
    return value;
}

fn jsonbEcho(value: pguana.Jsonb) pguana.Jsonb {
    return value;
}

fn numericEcho(value: pguana.Numeric) pguana.Numeric {
    return value;
}

fn jsonText(value: pguana.Json) ![]const u8 {
    return value.bytes();
}

fn jsonbText(value: pguana.Jsonb) ![]const u8 {
    return value.bytes();
}

fn numericText(value: pguana.Numeric) ![]const u8 {
    return value.bytes();
}

fn pointsSet() !pguana.SetOf(Point) {
    return .fromSlice(&.{
        .{ .x = 1, .y = 2 },
        .{ .x = 3, .y = 4 },
    });
}

fn ip4Echo(value: Ipv4) Ipv4 {
    return value;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("advances an enum", testMoodUp, .{}),
        pguana.case("advances enum arrays", testMoodsUp, .{}),
        pguana.case("adds points", testPointAdd, .{}),
        pguana.case("shifts composite arrays", testPointsShift, .{}),
        pguana.case("round trips a base type", testTagBump, .{}),
        pguana.case("round trips base type arrays", testTagBumpArray, .{}),
        pguana.case("round trips custom types through SQL", testSqlRoundTrip, .{}),
        pguana.case("round trips OIDs", testOidValues, .{}),
        pguana.case("binds scalar parameters through SPI", testScalarParams, .{}),
        pguana.case("parses an alias value", testIp4, .{}),
        pguana.case("binds custom types through SPI", testSpiCustomTypes, .{}),
        pguana.case("resolves custom types off search_path", testCustomTypeSearchPath, .{}),
        pguana.case("returns a set of composites", testSetOfComposite, .{}),
        pguana.case("rejects a wrong SQL type for a custom value", testCustomTypeMismatch, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
    },
});

fn testMoodUp() !void {
    try testing.expectEqual(Mood.ok, moodUp(.sad));
    try testing.expectEqual(Mood.happy, moodUp(.ok));
    try testing.expectEqual(Mood.happy, moodUp(.happy));
}

fn testMoodsUp() !void {
    const out = try moodsUp(&.{ .sad, .ok, .happy });
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqual(Mood.ok, out[0]);
    try testing.expectEqual(Mood.happy, out[1]);
    try testing.expectEqual(Mood.happy, out[2]);
}

fn testPointAdd() !void {
    const sum = pointAdd(.{ .x = 1.5, .y = 2.5 }, .{ .x = 3.5, .y = 4.5 });
    try testing.expectEqual(@as(f64, 5.0), sum.x);
    try testing.expectEqual(@as(f64, 7.0), sum.y);
}

fn testPointsShift() !void {
    const out = try pointsShift(&.{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 1 } }, 2, 3);
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(f64, 2), out[0].x);
    try testing.expectEqual(@as(f64, 3), out[0].y);
    try testing.expectEqual(@as(f64, 3), out[1].x);
    try testing.expectEqual(@as(f64, 4), out[1].y);
}

fn testTagBump() !void {
    const out = tagBump(.{ .raw = 41 });
    try testing.expectEqual(@as(u64, 42), out.raw);
}

fn testTagBumpArray() !void {
    const out = try tagBumpArray(&.{ .{ .raw = 1 }, .{ .raw = 10 } });
    try testing.expectEqual(@as(usize, 2), out.len);
    try testing.expectEqual(@as(u64, 2), out[0].raw);
    try testing.expectEqual(@as(u64, 11), out[1].raw);
}

fn testSqlRoundTrip() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT mood_up('ok'::mood)::text, " ++
            "moods_up(ARRAY['sad','ok']::mood[])::text, " ++
            "point_add('(1,2)'::point2d, '(3,4)'::point2d)::text, " ++
            "points_shift(ARRAY['(0,0)','(1,1)']::point2d[], 2, 3)::text, " ++
            "tag_bump('0000000000000001'::tag)::text, " ++
            "tag_bump_array(ARRAY['0000000000000001'::tag, '000000000000000a'::tag])::text",
        .{},
    );
    try testing.expect(rows.next());
    const row = rows.row();
    try testing.expectEqualStrings("happy", try row.get([]const u8, 0));
    try testing.expectEqualStrings("{ok,happy}", try row.get([]const u8, 1));
    try testing.expectEqualStrings("(4,6)", try row.get([]const u8, 2));
    try testing.expectEqualStrings("{\"(2,3)\",\"(3,4)\"}", try row.get([]const u8, 3));
    try testing.expectEqualStrings("0000000000000002", try row.get([]const u8, 4));
    try testing.expectEqualStrings(
        "{0000000000000002,000000000000000b}",
        try row.get([]const u8, 5),
    );
}

fn testIp4() !void {
    const parsed: Ipv4 = try .parse("192.168.1.7/32");
    try testing.expectEqual(@as(u8, 192), parsed.octets[0]);
    try testing.expectEqual(@as(u8, 7), parsed.octets[3]);
}

fn testSpiCustomTypes() !void {
    var conn = try pguana.spi.connectWith(extension.Registry);
    defer conn.finish();
    const mood = (try conn.queryOne(Mood, "SELECT $1::mood", .{Mood.ok})).?;
    try testing.expectEqual(Mood.ok, mood);
    const point = (try conn.queryOne(
        Point,
        "SELECT $1::point2d",
        .{Point{ .x = 1.5, .y = 2.5 }},
    )).?;
    try testing.expectEqual(@as(f64, 1.5), point.x);
    const tag = (try conn.queryOne(
        Tag,
        "SELECT $1::tag",
        .{Tag{ .raw = 0x0102030405060708 }},
    )).?;
    try testing.expectEqual(@as(u64, 0x0102030405060708), tag.raw);
    const ip = (try conn.queryOne(
        Ipv4,
        "SELECT $1::inet",
        .{try Ipv4.parse("192.168.1.7/32")},
    )).?;
    try testing.expectEqual(@as(u8, 192), ip.octets[0]);
    _ = try conn.exec("INSERT INTO mood_notes (mood, note) VALUES ($1, $2)", .{
        Mood.happy,
        "hi",
    });
    const count = (try conn.execRowsOne(i64, "SELECT count(*) FROM mood_notes", .{})).?;
    try testing.expectEqual(@as(i64, 1), count);
}

fn testCustomTypeMismatch() !void {
    var conn = try pguana.spi.connectWith(extension.Registry);
    defer conn.finish();
    _ = try conn.queryOne(Point, "SELECT 1", .{});
}

fn testSetOfComposite() !void {
    var conn = try pguana.spi.connectWith(extension.Registry);
    defer conn.finish();
    const Row = struct { x: f64, y: f64 };
    const rows = try conn.queryAs(Row, "SELECT * FROM points_set()", .{});
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(@as(f64, 1), rows[0].x);
    try testing.expectEqual(@as(f64, 4), rows[1].y);
}

fn testCustomTypeSearchPath() !void {
    var conn = try pguana.spi.connectWith(extension.Registry);
    defer conn.finish();
    _ = try conn.exec("CREATE SCHEMA hijack", .{});
    _ = try conn.exec("CREATE TYPE hijack.mood AS ENUM ('x')", .{});
    _ = try conn.exec("SET LOCAL search_path = hijack, pg_catalog", .{});
    const mood = (try conn.queryOne(Mood, "SELECT $1", .{Mood.ok})).?;
    try testing.expectEqual(.ok, mood);
}

fn testScalarParams() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const uuid: pguana.Uuid = .{
        .bytes = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    };
    const date: pguana.Date = .{ .days = 0 };
    const interval: pguana.Interval = .{ .time = 1_000_000, .day = 2, .month = 1 };
    var rows = try conn.query(
        "SELECT $1::uuid, $2::date, $3::interval",
        .{ uuid, date, interval },
    );
    try testing.expect(rows.next());
    const row = rows.row();
    const got_uuid = try row.get(pguana.Uuid, 0);
    try testing.expectEqualSlices(u8, &uuid.bytes, &got_uuid.bytes);
    const got_date = try row.get(pguana.Date, 1);
    try testing.expectEqual(@as(i32, 0), got_date.days);
    const got_interval = try row.get(pguana.Interval, 2);
    try testing.expectEqual(@as(i64, 1_000_000), got_interval.time);
    try testing.expectEqual(@as(i32, 2), got_interval.day);
    try testing.expectEqual(@as(i32, 1), got_interval.month);
}

test "tag round trips" {
    const bytes = try Tag.encode(.{ .raw = 0x0102030405060708 }, testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, bytes);
    const tag: Tag = try .decode(bytes);
    try testing.expectEqual(@as(u64, 0x0102030405060708), tag.raw);
}

test "host mood up" {
    try testing.expectEqual(.ok, moodUp(.sad));
}

fn testOidValues() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const event_trigger = pguana.TypeOid.event_trigger.toOid();
    const echoed = (try conn.queryOne(pguana.Oid, "SELECT oid_echo($1)", .{event_trigger})).?;
    try testing.expectEqual(event_trigger.value, echoed.value);
    const invalid = (try conn.queryOne(pguana.Oid, "SELECT oid_echo($1)", .{pguana.Oid.invalid})).?;
    try testing.expectEqual(@as(u32, 0), invalid.value);
    const custom: pguana.Oid = .{ .value = 4_242_424 };
    const from_param = (try conn.queryOne(pguana.Oid, "SELECT oid_echo($1)", .{custom})).?;
    try testing.expectEqual(custom.value, from_param.value);
    const from_sql = (try conn.queryOne(pguana.Oid, "SELECT oid_echo(4242424::oid)", .{})).?;
    try testing.expectEqual(custom.value, from_sql.value);
    const int4 = (try conn.queryOne(
        pguana.Oid,
        "SELECT $1::oid",
        .{pguana.TypeOid.int4.toOid()},
    )).?;
    try testing.expectEqual(pguana.TypeOid.int4.toOid().value, int4.value);
    try testing.expectEqual(pguana.TypeOid.int4, pguana.TypeOid.fromOid(int4));
}
