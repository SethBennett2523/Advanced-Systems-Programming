//! Renders the status page (HTML) and /api/status (JSON).
//!
//! Both write straight to a std.Io.Writer, so the server can stream them
//! into the socket and the tests can render into a fixed buffer.

const std = @import("std");
const Io = std.Io;
const state = @import("state.zig");
const History = @import("History.zig");
const systemd = @import("systemd.zig");

const Error = Io.Writer.Error;

/// Server-side rendered, no JavaScript: one row per target with a coloured
/// bar of recent samples, uptime %, average latency and the latest detail.
pub fn renderHtml(w: *Io.Writer, app: *const state.App) Error!void {
    try w.print(
        \\<!doctype html><html lang="en"><head><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<meta http-equiv="refresh" content="{d}"><title>fibrewatch</title>
        \\<style>
        \\body{{font:15px/1.4 system-ui,sans-serif;margin:2rem auto;max-width:72rem;padding:0 1rem;color:#1d2125;background:#f6f7f9}}
        \\table{{width:100%;border-collapse:collapse;background:#fff}}
        \\th,td{{padding:.5rem .6rem;border-bottom:1px solid #e3e5e8;text-align:left;vertical-align:middle}}
        \\th{{font-size:.8rem;text-transform:uppercase;color:#5f6670}}
        \\.name{{font-family:ui-monospace,monospace;word-break:break-all}}
        \\.badge{{display:inline-block;padding:.1rem .5rem;border-radius:1rem;font-size:.8rem;font-weight:600;color:#fff}}
        \\.badge.up{{background:#1f8a4c}}.badge.down{{background:#c62f2f}}.badge.pending{{background:#8a9099}}
        \\.bar{{display:flex;gap:2px;height:1.4rem}}
        \\.bar span{{flex:1;min-width:3px;max-width:8px;border-radius:2px}}
        \\.bar .u{{background:#2fb36a}}.bar .d{{background:#e0483e}}.bar .empty{{background:#e3e5e8}}
        \\.num{{text-align:right;white-space:nowrap}}.muted{{color:#8a9099}}
        \\</style></head><body><h1>fibrewatch</h1>
        \\<p class="muted">Checking {d} targets every {d}s. Newest sample on the right.</p>
        \\<table><thead><tr><th>Target</th><th>Status</th><th>Last {d} checks</th><th class="num">Uptime</th><th class="num">Avg latency</th><th>Detail</th></tr></thead><tbody>
        \\
    , .{ refreshSeconds(app), app.monitors.len, app.options.interval_s, app.options.history });

    for (app.monitors) |*m| try renderRow(w, app, m);

    try w.writeAll("</tbody></table></body></html>\n");
}

/// Refresh about as often as new samples arrive, but not faster than every 5s.
fn refreshSeconds(app: *const state.App) u32 {
    return @max(5, app.options.interval_s);
}

fn renderRow(w: *Io.Writer, app: *const state.App, m: *const state.Monitor) Error!void {
    const h = &m.history;
    try w.writeAll("<tr><td class=\"name\">");
    try writeHtmlEscaped(w, m.label);
    try w.writeAll("</td><td>");
    if (h.latest()) |s| {
        try w.writeAll(if (s.up) "<span class=\"badge up\">UP</span>" else "<span class=\"badge down\">DOWN</span>");
    } else {
        try w.writeAll("<span class=\"badge pending\">PENDING</span>");
    }

    try w.writeAll("</td><td><div class=\"bar\">");
    const first = shownFrom(h, app.options.history);
    // Grey placeholders for checks that haven't happened yet, so the bar is
    // always `--history` slots long and new samples fill it from the right.
    for (h.len - first..app.options.history) |_| try w.writeAll("<span class=\"empty\" title=\"no data yet\"></span>");
    for (first..h.len) |i| {
        const s = h.get(i);
        try w.print("<span class=\"{s}\" title=\"", .{if (s.up) "u" else "d"});
        try writeTime(w, s.at_unix);
        if (s.up) try w.print(" &#183; {d:.1} ms", .{nsToMs(s.latency_ns)});
        if (s.status) |code| try w.print(" &#183; HTTP {d}", .{code});
        if (s.reason.len > 0) {
            try w.writeAll(" &#183; ");
            try writeHtmlEscaped(w, s.reason);
        }
        try w.writeAll("\"></span>");
    }
    try w.writeAll("</div></td><td class=\"num\">");

    if (h.uptimePercent()) |p| try w.print("{d:.2}%", .{p}) else try w.writeAll("<span class=\"muted\">&#8211;</span>");
    try w.writeAll("</td><td class=\"num\">");
    if (h.avgLatencyNs()) |ns| try w.print("{d:.1} ms", .{nsToMs(ns)}) else try w.writeAll("<span class=\"muted\">&#8211;</span>");
    try w.writeAll("</td><td>");
    try renderDetail(w, m);
    try w.writeAll("</td></tr>\n");
}

/// systemd details when we have them, otherwise the latest HTTP status / reason.
fn renderDetail(w: *Io.Writer, m: *const state.Monitor) Error!void {
    if (m.unit) |*u| {
        try writeHtmlEscaped(w, u.active_state.get());
        if (u.sub_state.len > 0) {
            try w.writeAll(" (");
            try writeHtmlEscaped(w, u.sub_state.get());
            try w.writeAll(")");
        }
        if (u.main_pid != 0) try w.print(" &#183; PID {d}", .{u.main_pid});
        try w.print(" &#183; {d} restart{s}", .{ u.n_restarts, if (u.n_restarts == 1) "" else "s" });
        if (u.memory_bytes) |b| try w.print(" &#183; {d:.1} MiB", .{@as(f64, @floatFromInt(b)) / (1024 * 1024)});
        return;
    }
    const s = m.history.latest() orelse return;
    if (s.status) |code| try w.print("HTTP {d}", .{code});
    if (s.reason.len > 0) {
        if (s.status != null) try w.writeAll(" &#183; ");
        try writeHtmlEscaped(w, s.reason);
    }
}

/// Index of the first sample to show when only the newest `limit` are wanted.
fn shownFrom(h: *const state.History, limit: u16) usize {
    return h.len - @min(h.len, limit);
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// "2026-11-24 10:03:22 UTC"
fn writeTime(w: *Io.Writer, at_unix: i64) Error!void {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, at_unix)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    try w.print("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        yd.year,              md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// Escape text for HTML element content and double-quoted attributes.
pub fn writeHtmlEscaped(w: *Io.Writer, text: []const u8) Error!void {
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        const rep: []const u8 = switch (ch) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try w.writeAll(text[start..i]);
        try w.writeAll(rep);
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

/// {"targets":[{"name":..,"kind":..,"up":..,"uptime":..,"latency_ms":..,
///   "reason":..,"history":[{"t":..,"up":..,"ms":..,"status":..}],"unit":{..}}]}
/// Unknown values are null; "unit" is only present for systemd targets with data.
pub fn renderJson(w: *Io.Writer, app: *const state.App) Error!void {
    try w.writeAll("{\"targets\":[");
    for (app.monitors, 0..) |*m, n| {
        if (n > 0) try w.writeByte(',');
        const h = &m.history;
        const latest = h.latest();

        try w.writeAll("{\"name\":");
        try std.json.Stringify.encodeJsonString(m.label, .{}, w);
        try w.print(",\"kind\":\"{t}\",\"up\":", .{m.target});
        if (latest) |s| try w.writeAll(if (s.up) "true" else "false") else try w.writeAll("null");
        try w.writeAll(",\"uptime\":");
        if (h.uptimePercent()) |p| try w.print("{d:.2}", .{p}) else try w.writeAll("null");
        try w.writeAll(",\"latency_ms\":");
        if (h.avgLatencyNs()) |ns| try w.print("{d:.3}", .{nsToMs(ns)}) else try w.writeAll("null");
        try w.writeAll(",\"reason\":");
        try std.json.Stringify.encodeJsonString(if (latest) |s| s.reason else "", .{}, w);

        try w.writeAll(",\"history\":[");
        const first = shownFrom(h, app.options.history);
        for (first..h.len) |i| {
            const s = h.get(i);
            if (i > first) try w.writeByte(',');
            try w.print("{{\"t\":{d},\"up\":{},\"ms\":{d:.3},\"status\":", .{ s.at_unix, s.up, nsToMs(s.latency_ns) });
            if (s.status) |code| try w.print("{d}", .{code}) else try w.writeAll("null");
            try w.writeByte('}');
        }
        try w.writeByte(']');

        if (m.unit) |*u| try renderUnitJson(w, u);
        try w.writeByte('}');
    }
    try w.writeAll("]}\n");
}

fn renderUnitJson(w: *Io.Writer, u: *const systemd.UnitStatus) Error!void {
    try w.writeAll(",\"unit\":{\"active_state\":");
    try std.json.Stringify.encodeJsonString(u.active_state.get(), .{}, w);
    try w.writeAll(",\"sub_state\":");
    try std.json.Stringify.encodeJsonString(u.sub_state.get(), .{}, w);
    try w.writeAll(",\"result\":");
    try std.json.Stringify.encodeJsonString(u.result.get(), .{}, w);
    try w.print(",\"main_pid\":{d},\"n_restarts\":{d},\"memory_bytes\":", .{ u.main_pid, u.n_restarts });
    try writeOptInt(w, u.memory_bytes);
    try w.writeAll(",\"cpu_ns\":");
    try writeOptInt(w, u.cpu_ns);
    try w.writeByte('}');
}

fn writeOptInt(w: *Io.Writer, v: ?u64) Error!void {
    if (v) |x| try w.print("{d}", .{x}) else try w.writeAll("null");
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;
const config = @import("config.zig");

/// A two-target App: an HTTP target with three samples (one down), and a
/// systemd target with no samples yet but unit details.
fn testApp(arena: std.mem.Allocator, label0: []const u8) !state.App {
    const targets = try arena.dupe(config.Target, &.{
        .{ .http = .{ .scheme = .https, .host = label0, .port = 443, .path = "/" } },
        .{ .systemd = .{ .unit = "sshd.service" } },
    });
    var app = try state.App.init(arena, .{ .history = 2 }, targets);
    const h = &app.monitors[0].history;
    h.push(.{ .at_unix = 0, .up = true, .latency_ns = 1_000_000, .status = 200 });
    h.push(.{ .at_unix = 60, .up = true, .latency_ns = 3_000_000, .status = 301 });
    h.push(.{ .at_unix = 120, .up = false, .latency_ns = 10_000_000_000, .reason = "timeout" });

    var unit: systemd.UnitStatus = .{ .main_pid = 812, .n_restarts = 1, .memory_bytes = 2 * 1024 * 1024 };
    unit.active_state.set("active");
    unit.sub_state.set("running");
    unit.result.set("success");
    app.monitors[1].unit = unit;
    return app;
}

test "renderJson" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const app = try testApp(arena.allocator(), "example.org");

    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try renderJson(&w, &app);
    try testing.expectEqualStrings(
        "{\"targets\":[" ++
            "{\"name\":\"https://example.org/\",\"kind\":\"http\",\"up\":false,\"uptime\":66.67,\"latency_ms\":2.000,\"reason\":\"timeout\"," ++
            "\"history\":[{\"t\":60,\"up\":true,\"ms\":3.000,\"status\":301},{\"t\":120,\"up\":false,\"ms\":10000.000,\"status\":null}]}," ++
            "{\"name\":\"systemd:sshd.service\",\"kind\":\"systemd\",\"up\":null,\"uptime\":null,\"latency_ms\":null,\"reason\":\"\",\"history\":[]," ++
            "\"unit\":{\"active_state\":\"active\",\"sub_state\":\"running\",\"result\":\"success\",\"main_pid\":812,\"n_restarts\":1,\"memory_bytes\":2097152,\"cpu_ns\":null}}" ++
            "]}\n",
        w.buffered(),
    );
    // And it's valid JSON.
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
}

test "renderHtml escapes labels and shows rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const app = try testApp(arena.allocator(), "<script>&");

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try renderHtml(&aw.writer, &app);
    const html = aw.written();

    try testing.expect(std.mem.indexOf(u8, html, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, html, "https://&lt;script&gt;&amp;/") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<span class=\"badge down\">DOWN</span>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<span class=\"badge pending\">PENDING</span>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "66.67%") != null);
    try testing.expect(std.mem.indexOf(u8, html, "2.0 ms") != null);
    // --history 2: only the newest two samples are drawn.
    // Every bar is exactly `history` (2) cells: the HTTP row has 3 samples, so
    // it shows its newest 2 and no empty cells; the systemd row has none yet,
    // so it is 2 empty cells. 2 rows x 2 cells = 4 cells in all.
    const empty = std.mem.count(u8, html, "<span class=\"empty\"");
    const filled = std.mem.count(u8, html, "<span class=\"u\"") + std.mem.count(u8, html, "<span class=\"d\"");
    try testing.expectEqual(@as(usize, 2), empty);
    try testing.expectEqual(@as(usize, 4), empty + filled);
    try testing.expect(std.mem.indexOf(u8, html, "title=\"1970-01-01 00:02:00 UTC &#183; timeout\"") != null);
    try testing.expect(std.mem.indexOf(u8, html, "active (running) &#183; PID 812 &#183; 1 restart &#183; 2.0 MiB") != null);
    try testing.expect(std.mem.endsWith(u8, html, "</html>\n"));
}

test "writeHtmlEscaped" {
    var buf: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeHtmlEscaped(&w, "a<b>&\"c'");
    try testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;c&#39;", w.buffered());
}

test "a bar with k of N samples has N cells, N - k of them empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const targets = try arena.allocator().dupe(config.Target, &.{.{ .systemd = .{ .unit = "x.service" } }});
    var app = try state.App.init(arena.allocator(), .{ .history = 10 }, targets);
    for (0..3) |i| app.monitors[0].history.push(.{ .at_unix = @intCast(i), .up = true, .latency_ns = 1 });

    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try renderHtml(&aw.writer, &app);
    const html = aw.written();
    try testing.expectEqual(@as(usize, 7), std.mem.count(u8, html, "<span class=\"empty\""));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, html, "<span class=\"u\""));
    // Empty cells come first (left), the samples after them (right).
    try testing.expect(std.mem.lastIndexOf(u8, html, "class=\"empty\"").? < std.mem.indexOf(u8, html, "class=\"u\"").?);
}
