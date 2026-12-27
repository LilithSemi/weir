//! Drive a firmware image on a QEMU console from a script.
//!
//! Usage: qemu_console <qemu> <bios> <script> [qemu args...]
//!
//! Script commands, one per line:
//!   expect <text>   wait until the output has the text since the last match
//!   send <text>     write the text and a carriage return
//!   byte <hex>      write one byte, such as 1b for ESC
//!   sendUntil <hex> <text>
//!                   write the bytes again every 10 ms until the text arrives. <hex> is one or more bytes, such as 1b5b32347e for F12
//!   exited          wait until QEMU closes its output
//!   timeout <s>     set the timeout of the next command that waits, the default is 30
//!   absent <text>   fail when the text comes before the next expect matches
//!   screendump <path>
//!                   save the QEMU screen as a PPM file and keep it for pixel. A relative path is relative to a temp directory that the tool removes on exit
//!   pixel <x> <y> <rrggbb>
//!                   fail unless the last screendump has this color at this position. Both commands need a graphics device such as `-device virtio-gpu-device`
//!   waitPixel <x> <y> <rrggbb>
//!                   take a screendump again until it has this color at this position, or fail at the timeout. The image stays for pixel
//! A line that starts with `#` is a comment.
//!
//! On a failed expect the tool prints the last 2 KiB of output and exits 1.
//! It always kills QEMU and waits for it before it exits.

const std = @import("std");
const Io = std.Io;

const default_timeout_s: i64 = 30;
const output_limit = 4 * 1024 * 1024;
const tail_len = 2048;
const retry_ms = 10;
const pixel_retry_ms = 250;
const reason_timeout = "timeout waiting for";
const path_max = 512;
// "/qemu_console-" plus 16 hex digits plus "/qmp.sock".
const sock_suffix_len = 14 + 16 + 9;

const Failure = struct {
    reason: []const u8,
    expected: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip(); // zippy:ignore discarded_error -- the tool ignores the program name arg
    const qemu = args.next() orelse return usage();
    const bios = args.next() orelse return usage();
    const script_path = args.next() orelse return usage();

    const script = try std.Io.Dir.cwd().readFileAlloc(io, script_path, gpa, .limited(1024 * 1024));
    defer gpa.free(script);

    var dir_path: []const u8 = "";
    if (hasScreendump(script)) {
        var tmp_root = init.environ_map.get("TMPDIR") orelse "/tmp";
        if (tmp_root.len + sock_suffix_len >= Io.net.UnixAddress.max_len) tmp_root = "/tmp";
        var random: [8]u8 = undefined;
        io.random(&random);
        dir_path = try std.fmt.allocPrint(gpa, "{s}/qemu_console-{x}", .{ tmp_root, random });
        try Io.Dir.cwd().createDirPath(io, dir_path);
    }
    defer if (dir_path.len != 0) {
        Io.Dir.cwd().deleteTree(io, dir_path) catch {}; // zippy:ignore discarded_error -- the cleanup of a temp dir has no caller to report to
        gpa.free(dir_path);
    };

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        qemu,                             "-machine",   "virt",
        "-smp",                           "1",          "-m",
        "2G",                             "-nographic", "-global",
        "virtio-mmio.force-legacy=false", "-bios",      bios,
    });
    const qmp_arg = if (dir_path.len != 0)
        try std.fmt.allocPrint(gpa, "unix:{s}/qmp.sock,server=on,wait=off", .{dir_path})
    else
        "";
    defer if (dir_path.len != 0) gpa.free(qmp_arg);
    if (dir_path.len != 0) try argv.appendSlice(gpa, &.{ "-qmp", qmp_arg });
    while (args.next()) |extra| try argv.append(gpa, extra);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi.deinit();

    var screen: Screen = .{ .io = io, .gpa = gpa, .dir_path = dir_path };
    defer screen.deinit();
    var failure: ?Failure = null;
    runScript(io, &multi, child.stdin.?, &screen, script, &failure);

    if (failure) |f| {
        const out = multi.reader(0).buffered();
        const tail = out[out.len -| tail_len..];
        const err_out = multi.reader(1).buffered();
        const err_tail = err_out[err_out.len -| tail_len..];
        std.debug.print("qemu_console: {s}: {s}\n--- last {d} bytes of output ---\n{s}\n--- end ---\n", .{
            f.reason, f.expected, tail.len, tail,
        });
        if (err_tail.len != 0) {
            std.debug.print("--- qemu stderr ---\n{s}\n--- end ---\n", .{err_tail});
        }
        child.kill(io);
        screen.deinit();
        if (dir_path.len != 0) Io.Dir.cwd().deleteTree(io, dir_path) catch {}; // zippy:ignore discarded_error -- the cleanup of a temp dir has no caller to report to
        std.process.exit(1);
    }
}

fn hasScreendump(script: []const u8) bool {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "screendump ") or std.mem.startsWith(u8, line, "waitPixel ")) return true;
    }
    return false;
}

fn usage() noreturn {
    std.debug.print("usage: qemu_console <qemu> <bios> <script> [qemu args...]\n", .{});
    std.process.exit(2);
}

fn runScript(
    io: Io,
    multi: *Io.File.MultiReader,
    stdin: Io.File,
    screen: *Screen,
    script: []const u8,
    failure: *?Failure,
) void {
    var matched: usize = 0;
    var absent: ?[]const u8 = null;
    var timeout_s: i64 = default_timeout_s;
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "timeout ")) {
            timeout_s = std.fmt.parseInt(i64, line["timeout ".len..], 10) catch {
                failure.* = .{ .reason = "bad timeout line", .expected = line };
                return;
            };
        } else if (std.mem.startsWith(u8, line, "send ")) {
            stdin.writeStreamingAll(io, line["send ".len..]) catch {
                failure.* = .{ .reason = "cannot write to qemu", .expected = line };
                return;
            };
            stdin.writeStreamingAll(io, "\r") catch {
                failure.* = .{ .reason = "cannot write to qemu", .expected = line };
                return;
            };
        } else if (std.mem.startsWith(u8, line, "byte ")) {
            const byte = std.fmt.parseInt(u8, line["byte ".len..], 16) catch {
                failure.* = .{ .reason = "bad byte line", .expected = line };
                return;
            };
            stdin.writeStreamingAll(io, &.{byte}) catch {
                failure.* = .{ .reason = "cannot write to qemu", .expected = line };
                return;
            };
        } else if (std.mem.startsWith(u8, line, "sendUntil ")) {
            const rest = line["sendUntil ".len..];
            const space = std.mem.indexOfScalar(u8, rest, ' ') orelse {
                failure.* = .{ .reason = "bad sendUntil line", .expected = line };
                return;
            };
            var seq_buf: [16]u8 = undefined;
            const seq = std.fmt.hexToBytes(&seq_buf, rest[0..space]) catch {
                failure.* = .{ .reason = "bad sendUntil line", .expected = line };
                return;
            };
            const text = rest[space + 1 ..];
            const deadline: Io.Timeout = (Io.Timeout{ .duration = .{
                .raw = .fromSeconds(timeout_s),
                .clock = .awake,
            } }).toDeadline(io);
            timeout_s = default_timeout_s;
            while (true) {
                stdin.writeStreamingAll(io, seq) catch {
                    failure.* = .{ .reason = "cannot write to qemu", .expected = line };
                    return;
                };
                const result = expect(io, multi, &matched, text, .{ .duration = .{
                    .raw = .fromMilliseconds(retry_ms),
                    .clock = .awake,
                } });
                if (result == null) break;
                if (!std.mem.eql(u8, result.?, reason_timeout) or deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                    failure.* = .{ .reason = result.?, .expected = text };
                    return;
                }
            }
        } else if (std.mem.eql(u8, line, "exited")) {
            const result = waitExit(io, multi, .{ .duration = .{
                .raw = .fromSeconds(timeout_s),
                .clock = .awake,
            } });
            timeout_s = default_timeout_s;
            if (result) |reason| {
                failure.* = .{ .reason = reason, .expected = "the end of the output" };
                return;
            }
        } else if (std.mem.startsWith(u8, line, "screendump ")) {
            if (screen.dump(line["screendump ".len..])) |reason| {
                failure.* = .{ .reason = "screendump failed", .expected = reason };
                return;
            }
        } else if (std.mem.startsWith(u8, line, "pixel ")) {
            if (screen.checkPixel(line["pixel ".len..])) |reason| {
                failure.* = .{ .reason = "pixel check failed", .expected = reason };
                return;
            }
        } else if (std.mem.startsWith(u8, line, "waitPixel ")) {
            const args = line["waitPixel ".len..];
            const deadline: Io.Timeout = (Io.Timeout{ .duration = .{
                .raw = .fromSeconds(timeout_s),
                .clock = .awake,
            } }).toDeadline(io);
            timeout_s = default_timeout_s;
            while (true) {
                if (screen.dump("wait.ppm")) |reason| {
                    failure.* = .{ .reason = "screendump failed", .expected = reason };
                    return;
                }
                const reason = screen.checkPixel(args) orelse break;
                if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0) {
                    failure.* = .{ .reason = "pixel check failed", .expected = reason };
                    return;
                }
                io.sleep(.fromMilliseconds(pixel_retry_ms), .awake) catch {
                    failure.* = .{ .reason = "cancelled", .expected = line };
                    return;
                };
            }
        } else if (std.mem.startsWith(u8, line, "absent ")) {
            absent = line["absent ".len..];
        } else if (std.mem.startsWith(u8, line, "expect ")) {
            const text = line["expect ".len..];
            const before = matched;
            const result = expect(io, multi, &matched, text, .{ .duration = .{
                .raw = .fromSeconds(timeout_s),
                .clock = .awake,
            } });
            timeout_s = default_timeout_s;
            if (result) |reason| {
                failure.* = .{ .reason = reason, .expected = text };
                return;
            }
            if (absent) |a| {
                const seen = multi.reader(0).buffered()[before..matched];
                if (std.mem.indexOf(u8, seen, a) != null) {
                    failure.* = .{ .reason = "the output has", .expected = a };
                    return;
                }
                absent = null;
            }
        } else {
            failure.* = .{ .reason = "unknown script line", .expected = line };
            return;
        }
    }
}

/// Returns null when the text arrived, or the reason it did not.
fn expect(
    io: Io,
    multi: *Io.File.MultiReader,
    matched: *usize,
    text: []const u8,
    timeout: Io.Timeout,
) ?[]const u8 {
    const deadline = timeout.toDeadline(io);
    const reader = multi.reader(0);
    var from = matched.*;
    while (true) {
        const out = reader.buffered();
        if (std.mem.indexOfPos(u8, out, from, text)) |at| {
            matched.* = at + text.len;
            return null;
        }
        if (out.len > output_limit) return "output over the 4 MiB limit";
        // A match can start in the bytes already scanned, so back up by one
        // byte less than the text length.
        from = @max(matched.*, out.len -| (text.len -| 1));
        multi.fill(1, deadline) catch |err| switch (err) {
            error.Timeout => return reason_timeout,
            error.EndOfStream => return "qemu exited while waiting for",
            else => return "cannot read qemu output while waiting for",
        };
        multi.checkAnyError() catch return "cannot read qemu output while waiting for";
    }
}

/// Returns null when QEMU closed its output, or the reason it did not.
fn waitExit(io: Io, multi: *Io.File.MultiReader, timeout: Io.Timeout) ?[]const u8 {
    const deadline = timeout.toDeadline(io);
    while (true) {
        if (multi.reader(0).buffered().len > output_limit) return "output over the 4 MiB limit";
        multi.fill(1, deadline) catch |err| switch (err) {
            error.Timeout => return reason_timeout,
            error.EndOfStream => return null,
            else => return "cannot read qemu output while waiting for",
        };
        multi.checkAnyError() catch return "cannot read qemu output while waiting for";
    }
}

pub const Image = struct {
    width: usize,
    height: usize,
    rgb: []const u8,

    /// Returns the color at the position, or null when it is outside the image.
    fn pixel(image: Image, x: usize, y: usize) ?[3]u8 {
        if (x >= image.width or y >= image.height) return null;
        const at = (y * image.width + x) * 3;
        return image.rgb[at..][0..3].*;
    }
};

const PpmError = error{ BadMagic, BadHeader, UnsupportedMaxval, Truncated };

/// Parses a binary PPM (P6) with a maxval of 255. The image points into `bytes`.
pub fn parsePpm(bytes: []const u8) PpmError!Image {
    if (!std.mem.startsWith(u8, bytes, "P6")) return error.BadMagic;
    var at: usize = 2;
    const width = try ppmNumber(bytes, &at);
    const height = try ppmNumber(bytes, &at);
    const maxval = try ppmNumber(bytes, &at);
    if (maxval != 255) return error.UnsupportedMaxval;
    // One whitespace byte separates the header from the pixels.
    if (at >= bytes.len or !std.ascii.isWhitespace(bytes[at])) return error.BadHeader;
    at += 1;
    const size = std.math.mul(usize, width, height) catch return error.BadHeader;
    const len = std.math.mul(usize, size, 3) catch return error.BadHeader;
    if (bytes.len - at < len) return error.Truncated;
    return .{ .width = width, .height = height, .rgb = bytes[at..][0..len] };
}

/// Skips whitespace and comments, then reads one decimal number.
fn ppmNumber(bytes: []const u8, at: *usize) PpmError!usize {
    var i = at.*;
    while (i < bytes.len) {
        if (bytes[i] == '#') {
            while (i < bytes.len and bytes[i] != '\n') i += 1;
        } else if (std.ascii.isWhitespace(bytes[i])) {
            i += 1;
        } else break;
    }
    const start = i;
    while (i < bytes.len and std.ascii.isDigit(bytes[i])) i += 1;
    if (i == start) return error.BadHeader;
    at.* = i;
    return std.fmt.parseInt(usize, bytes[start..i], 10) catch error.BadHeader;
}

const qmp_connect_ms = 10_000;
const qmp_line_len = 4096;
const ppm_limit = 64 * 1024 * 1024;

/// The QMP connection and the last screen image.
const Screen = struct {
    io: Io,
    gpa: std.mem.Allocator,
    dir_path: []const u8,
    stream: ?Io.net.Stream = null,
    read_buf: [qmp_line_len]u8 = undefined,
    write_buf: [512]u8 = undefined,
    reader: Io.net.Stream.Reader = undefined,
    writer: Io.net.Stream.Writer = undefined,
    bytes: ?[]u8 = null,
    image: ?Image = null,
    msg: [512]u8 = undefined,

    fn deinit(screen: *Screen) void {
        if (screen.stream) |s| s.close(screen.io);
        screen.stream = null;
        if (screen.bytes) |b| screen.gpa.free(b);
        screen.bytes = null;
        screen.image = null;
    }

    fn fail(screen: *Screen, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&screen.msg, fmt, args) catch &screen.msg;
    }

    /// Returns null on success, or the reason.
    fn dump(screen: *Screen, path: []const u8) ?[]const u8 {
        if (path.len == 0 or std.mem.indexOfAny(u8, path, "\"\\") != null) {
            return screen.fail("bad path: {s}", .{path});
        }
        if (screen.stream == null) {
            if (screen.connect()) |reason| return reason;
        }
        var abs_buf: [path_max]u8 = undefined;
        const abs = if (std.fs.path.isAbsolute(path))
            path
        else
            std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ screen.dir_path, path }) catch
                return screen.fail("path too long: {s}", .{path});
        var cmd_buf: [path_max + 128]u8 = undefined;
        const cmd = std.fmt.bufPrint(
            &cmd_buf,
            "{{\"execute\":\"screendump\",\"arguments\":{{\"filename\":\"{s}\",\"format\":\"ppm\"}}}}\n",
            .{abs},
        ) catch return screen.fail("path too long: {s}", .{path});
        if (screen.command(cmd)) |reason| return reason;

        const bytes = Io.Dir.cwd().readFileAlloc(screen.io, abs, screen.gpa, .limited(ppm_limit)) catch |err|
            return screen.fail("cannot read {s}: {s}", .{ abs, @errorName(err) });
        const image = parsePpm(bytes) catch |err| {
            screen.gpa.free(bytes);
            return screen.fail("bad image {s}: {s}", .{ abs, @errorName(err) });
        };
        if (screen.bytes) |old| screen.gpa.free(old);
        screen.bytes = bytes;
        screen.image = image;
        return null;
    }

    /// Returns null on success, or the reason.
    fn checkPixel(screen: *Screen, args: []const u8) ?[]const u8 {
        var parts = std.mem.tokenizeScalar(u8, args, ' ');
        const x = std.fmt.parseInt(usize, parts.next() orelse "", 10) catch return screen.fail("bad pixel line: {s}", .{args});
        const y = std.fmt.parseInt(usize, parts.next() orelse "", 10) catch return screen.fail("bad pixel line: {s}", .{args});
        const hex = parts.next() orelse "";
        var want: [3]u8 = undefined;
        if (hex.len != 6) return screen.fail("bad pixel line: {s}", .{args});
        _ = std.fmt.hexToBytes(&want, hex) catch return screen.fail("bad pixel line: {s}", .{args});
        const image = screen.image orelse return screen.fail("pixel {d} {d} needs a screendump first", .{ x, y });
        const got = image.pixel(x, y) orelse return screen.fail(
            "pixel {d} {d} is outside the {d}x{d} image",
            .{ x, y, image.width, image.height },
        );
        if (std.mem.eql(u8, &got, &want)) return null;
        return screen.fail(
            "pixel {d} {d} is {x:0>2}{x:0>2}{x:0>2}, expected {s}",
            .{ x, y, got[0], got[1], got[2], hex },
        );
    }

    fn connect(screen: *Screen) ?[]const u8 {
        var sock_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
        const sock = std.fmt.bufPrint(&sock_buf, "{s}/qmp.sock", .{screen.dir_path}) catch
            return screen.fail("socket path too long", .{});
        const address = Io.net.UnixAddress.init(sock) catch return screen.fail("socket path too long", .{});
        var waited: usize = 0;
        const stream = while (true) {
            if (address.connect(screen.io)) |s| break s else |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => {
                    if (waited >= qmp_connect_ms) return screen.fail("cannot connect to qmp: {s}", .{@errorName(err)});
                    screen.io.sleep(.fromMilliseconds(retry_ms), .awake) catch return screen.fail("cancelled", .{});
                    waited += retry_ms;
                },
                else => return screen.fail("cannot connect to qmp: {s}", .{@errorName(err)}),
            }
        };
        screen.stream = stream;
        screen.reader = stream.reader(screen.io, &screen.read_buf);
        screen.writer = stream.writer(screen.io, &screen.write_buf);
        // The first line is the greeting.
        _ = screen.readLine() orelse return screen.fail("qmp closed before the greeting", .{});
        return screen.command("{\"execute\":\"qmp_capabilities\"}\n");
    }

    fn readLine(screen: *Screen) ?[]const u8 {
        return screen.reader.interface.takeDelimiter('\n') catch null;
    }

    /// Sends one command and waits for its reply. Returns null on success, or the reason.
    fn command(screen: *Screen, cmd: []const u8) ?[]const u8 {
        const w = &screen.writer.interface;
        w.writeAll(cmd) catch return screen.fail("cannot write to qmp", .{});
        w.flush() catch return screen.fail("cannot write to qmp", .{});
        while (screen.readLine()) |line| {
            if (std.mem.indexOf(u8, line, "\"event\"") != null) continue;
            if (std.mem.indexOf(u8, line, "\"error\"") != null) {
                const key = "\"desc\": \"";
                const at = std.mem.indexOf(u8, line, key) orelse return screen.fail("qmp error: {s}", .{line});
                const text = line[at + key.len ..];
                const end = std.mem.indexOfScalar(u8, text, '"') orelse text.len;
                return screen.fail("qmp error: {s}", .{text[0..end]});
            }
            if (std.mem.indexOf(u8, line, "\"return\"") != null) return null;
        }
        return screen.fail("qmp closed before the reply", .{});
    }
};

test "parsePpm reads the size and pixels" {
    const image = try parsePpm("P6\n2 1\n255\n\x01\x02\x03\x04\x05\x06");
    try std.testing.expectEqual(@as(usize, 2), image.width);
    try std.testing.expectEqual(@as(usize, 1), image.height);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, image.rgb);
}

test "parsePpm skips comments and extra whitespace in the header" {
    const image = try parsePpm("P6 # made by qemu\n# another\n  1\t1 \n255 \x0a\x0b\x0c");
    try std.testing.expectEqual(@as(usize, 1), image.width);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 12 }, image.rgb);
}

test "parsePpm rejects bad input" {
    try std.testing.expectError(error.BadMagic, parsePpm("P5\n1 1\n255\nabc"));
    try std.testing.expectError(error.UnsupportedMaxval, parsePpm("P6\n1 1\n65535\nabcdef"));
    try std.testing.expectError(error.Truncated, parsePpm("P6\n2 2\n255\nabcdef"));
    try std.testing.expectError(error.BadHeader, parsePpm("P6\n1 x\n255\nabc"));
    try std.testing.expectError(error.BadHeader, parsePpm("P6\n1 1\n255"));
}

test "Image.pixel returns the color and null outside the image" {
    const image = try parsePpm("P6\n2 2\n255\n\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c");
    try std.testing.expectEqual([3]u8{ 7, 8, 9 }, image.pixel(0, 1).?);
    try std.testing.expectEqual([3]u8{ 4, 5, 6 }, image.pixel(1, 0).?);
    try std.testing.expectEqual(@as(?[3]u8, null), image.pixel(2, 0));
    try std.testing.expectEqual(@as(?[3]u8, null), image.pixel(0, 2));
}
