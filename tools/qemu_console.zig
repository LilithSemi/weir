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
//!   timeout <s>     set the timeout of the next expect, the default is 30
//!   absent <text>   fail when the text comes before the next expect matches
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
const reason_timeout = "timeout waiting for";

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

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{
        qemu,                             "-machine",   "virt",
        "-smp",                           "1",          "-m",
        "2G",                             "-nographic", "-global",
        "virtio-mmio.force-legacy=false", "-bios",      bios,
    });
    while (args.next()) |extra| try argv.append(gpa, extra);

    const script = try std.Io.Dir.cwd().readFileAlloc(io, script_path, gpa, .limited(1024 * 1024));
    defer gpa.free(script);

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

    var failure: ?Failure = null;
    runScript(io, &multi, child.stdin.?, script, &failure);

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
        std.process.exit(1);
    }
}

fn usage() noreturn {
    std.debug.print("usage: qemu_console <qemu> <bios> <script> [qemu args...]\n", .{});
    std.process.exit(2);
}

fn runScript(
    io: Io,
    multi: *Io.File.MultiReader,
    stdin: Io.File,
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
