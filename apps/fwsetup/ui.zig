//! Draws the setup model with Phantom widgets. The widgets only show the
//! model: the key hook in main.zig changes it, so no widget has a callback.

const std = @import("std");
const phantom = @import("phantom");
const model = @import("model.zig");
const text = @import("text.zig");

const Model = model.Model;
const Widget = phantom.Widget;
const BuildContext = phantom.BuildContext;

const pages = [_]struct { page: model.Page, title: []const u8 }{
    .{ .page = .info, .title = "Info" },
    .{ .page = .boot, .title = "Boot" },
    .{ .page = .exit, .title = "Exit" },
};

pub fn root(m: *Model) phantom.Root {
    return phantom.Root.of(Model, build, m);
}

fn build(b: *BuildContext, m: *Model) Widget {
    const theme = phantom.Theme.of(b);
    const scaffold = b.new(phantom.NavigationScaffold{
        .body = .{ .ctx = m, .build = body },
        .navigation = .{ .ctx = m, .build = sidebar },
        .title = .{ .build = title },
    });
    return phantom.Dialog(b, .{
        .background = b.new(phantom.DecoratedBox{ .color = theme.color(.surface_low), .child = scaffold.widget() }).widget(),
        .panel = if (m.confirm) confirmPanel(b) else null,
        .title = "Unsaved changes",
        .on_dismiss = ignore,
        .ctx = m,
    });
}

fn ignore(_: *anyopaque) void {}

fn modelOf(ctx: ?*anyopaque) *Model {
    return @ptrCast(@alignCast(ctx.?));
}

fn title(_: ?*anyopaque, b: *BuildContext) Widget {
    const theme = phantom.Theme.of(b);
    return label(b, "Weir Setup", .{ .font = theme.body_bold_font, .size = theme.typography.heading });
}

fn sidebar(ctx: ?*anyopaque, b: *BuildContext) Widget {
    const m = modelOf(ctx);
    const theme = phantom.Theme.of(b);
    var items: [pages.len + 1]Widget = undefined;
    const status = if (m.dirty()) "Not saved" else "Saved";
    items[0] = b.new(phantom.Padding{
        .insets = .{ .left = 12, .top = 8, .bottom = 16 },
        .child = b.new(phantom.Column(.{ .main_size = .min, .gap = 4, .children = b.newSlice(Widget, &.{
            label(b, "Weir Setup", .{ .font = theme.heading_font, .size = 22 }),
            label(b, status, .{
                .size = theme.typography.caption,
                .color = if (m.dirty()) theme.colors.yellow else theme.color(.on_surface_variant),
            }),
        }) })).widget(),
    }).widget();
    for (pages, items[1..]) |p, *item| {
        const current = m.page == p.page;
        item.* = b.new(phantom.DecoratedBox{
            .color = if (current) theme.color(.secondary_container) else null,
            .radius = theme.shape.full,
            .child = b.new(phantom.Padding{
                .insets = .symmetric(12, 10),
                .child = label(b, p.title, .{
                    .font = if (current) theme.body_bold_font else theme.body_font,
                    .size = theme.typography.label,
                    .color = if (current) theme.color(.on_secondary_container) else theme.color(.on_surface),
                }),
            }).widget(),
        }).widget();
    }
    return b.new(phantom.Padding{
        .insets = .all(12),
        .child = b.new(phantom.Column(.{ .cross = .stretch, .gap = 4, .children = b.newSlice(Widget, &items) })).widget(),
    }).widget();
}

fn body(ctx: ?*anyopaque, b: *BuildContext) Widget {
    const m = modelOf(ctx);
    const theme = phantom.Theme.of(b);
    const heading, const content = switch (m.page) {
        .info => .{ "System information", infoCard(b, m) },
        .boot => .{ "Boot options", bootCard(b, m) },
        .exit => .{ "Exit", exitCard(b, m) },
    };
    const column = b.new(phantom.Column(.{ .cross = .stretch, .gap = 16, .children = b.newSlice(Widget, &.{
        label(b, heading, .{ .font = theme.heading_font, .size = theme.typography.page_title }),
        content,
        label(b, text.hint(m.page), .{ .size = theme.typography.caption, .color = theme.color(.on_surface_variant), .wrap = true }),
    }) }));
    return b.new(phantom.DecoratedBox{
        .color = theme.colors.bg,
        .child = b.new(phantom.ScrollView{
            .keyboard_navigation = false,
            .controller = &scroll,
            .child = b.new(phantom.Padding{ .insets = .all(32), .child = column.widget() }).widget(),
        }).widget(),
    }).widget();
}

/// The body scrolls through this. The model holds the row, so the key hook
/// moves the offset with `follow`.
pub var scroll: phantom.ScrollController = .{};

/// Scrolls the body so that the selected row stays in view. The rows are
/// near the same height, so the offset is the same share of its maximum as
/// the row is of the last row.
pub fn follow(m: *const Model) void {
    const max = scroll.maxOffset() orelse return;
    const count = m.rowCount();
    const share = if (count < 2) 0 else @as(f32, @floatFromInt(m.row)) / @as(f32, @floatFromInt(count - 1));
    _ = scroll.jumpTo(.{ .x = 0, .y = max.y * share });
}

/// A title for each section, and a card with the facts of the section.
fn infoCard(b: *BuildContext, m: *const Model) Widget {
    const theme = phantom.Theme.of(b);
    var buf: [model.info_lines_max]model.Line = undefined;
    const store = b.arena.create([model.info_text_max]u8) catch {
        b.sink().report(.oom, "fwsetup: no memory for the info lines");
        return card(b, &.{});
    };
    const lines = model.infoLines(m, &buf, store);
    const parts = b.arena.alloc(Widget, lines.len) catch {
        b.sink().report(.oom, "fwsetup: no memory for the info lines");
        return card(b, &.{});
    };
    var facts: [model.info_lines_max]Widget = undefined;
    var fact_count: usize = 0;
    var n: usize = 0;
    for (lines) |line| switch (line) {
        .heading => |name| {
            if (fact_count != 0) {
                parts[n] = card(b, facts[0..fact_count]);
                n += 1;
                fact_count = 0;
            }
            parts[n] = label(b, name, .{ .font = theme.body_bold_font, .size = theme.typography.heading });
            n += 1;
        },
        .fact => |f| {
            facts[fact_count] = fact(b, clean(b, f.name), clean(b, f.value));
            fact_count += 1;
        },
    };
    if (fact_count != 0) {
        parts[n] = card(b, facts[0..fact_count]);
        n += 1;
    }
    return b.new(phantom.Column(.{ .cross = .stretch, .gap = 8, .children = parts[0..n] })).widget();
}

fn fact(b: *BuildContext, name: []const u8, value: []const u8) Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.Row(.{ .cross = .center, .gap = 16, .children = b.newSlice(Widget, &.{
        b.new(phantom.SizedBox{
            .width = 140,
            .child = label(b, name, .{ .size = theme.typography.label, .color = theme.color(.on_surface_variant) }),
        }).widget(),
        b.new(phantom.Expanded(.{ .child = label(b, value, .{ .size = theme.typography.label, .wrap = true }) })).widget(),
    }) })).widget();
}

fn bootCard(b: *BuildContext, m: *const Model) Widget {
    const theme = phantom.Theme.of(b);
    const rows = b.arena.alloc(Widget, m.count + 1) catch {
        b.sink().report(.oom, "fwsetup: no memory for the boot rows");
        return card(b, &.{});
    };
    for (m.entries[0..m.count], rows[0..m.count], 0..) |*e, *row, n| {
        var parts: [3]Widget = undefined;
        parts[0] = b.new(phantom.Switch{ .value = e.active, .label = "Active" }).widget();
        parts[1] = b.new(phantom.Expanded(.{
            .child = label(b, format(b, "Boot{X:0>4}  {s}", .{ e.num, clean(b, e.text()) }), .{ .size = theme.typography.label }),
        })).widget();
        const next = m.boot_next == e.num;
        if (next) parts[2] = tag(b, "Next boot");
        row.* = selectable(b, m.row == n, parts[0..if (next) 3 else 2]);
    }
    rows[m.count] = selectable(b, m.row == m.count, &.{
        b.new(phantom.Expanded(.{ .child = label(b, "Timeout", .{ .size = theme.typography.label }) })).widget(),
        label(b, format(b, "{d} s", .{m.timeout}), .{ .font = theme.body_bold_font, .size = theme.typography.label }),
    });
    return card(b, rows);
}

fn exitCard(b: *BuildContext, m: *const Model) Widget {
    const theme = phantom.Theme.of(b);
    var buttons: [model.exit_rows.len]Widget = undefined;
    for (model.exit_rows, &buttons, 0..) |name, *button, n| {
        const current = m.row == n;
        button.* = b.new(phantom.Button{
            .variant = if (current) .primary else .secondary,
            .child = label(b, name, .{ .color = if (current) theme.color(.on_primary_action) else null }),
        }).widget();
    }
    return card(b, &buttons);
}

/// A row of the boot card. The row under the cursor gets the selected look.
fn selectable(b: *BuildContext, on: bool, parts: []const Widget) Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.DecoratedBox{
        .color = if (on) theme.color(.secondary_container) else null,
        .border_color = if (on) theme.color(.focus) else null,
        .border_width = if (on) theme.controls.focus_width else 0,
        .radius = theme.shape.s,
        .child = b.new(phantom.Padding{
            .insets = .symmetric(12, 8),
            .child = b.new(phantom.Row(.{ .cross = .center, .gap = 12, .children = b.newSlice(Widget, parts) })).widget(),
        }).widget(),
    }).widget();
}

fn tag(b: *BuildContext, value: []const u8) Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.DecoratedBox{
        .color = theme.color(.primary_container),
        .radius = theme.shape.full,
        .child = b.new(phantom.Padding{
            .insets = .symmetric(10, 4),
            .child = label(b, value, .{ .size = theme.typography.caption, .color = theme.color(.on_primary_container) }),
        }).widget(),
    }).widget();
}

fn card(b: *BuildContext, children: []const Widget) Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.DecoratedBox{
        .color = theme.color(.surface),
        .radius = theme.radius,
        .border_color = phantom.Color.mix(theme.color(.surface), theme.color(.border), 0.45),
        .border_width = 1,
        .child = b.new(phantom.Padding{
            .insets = .all(20),
            .child = b.new(phantom.Column(.{ .cross = .stretch, .gap = 8, .children = b.newSlice(Widget, children) })).widget(),
        }).widget(),
    }).widget();
}

fn confirmPanel(b: *BuildContext) Widget {
    const theme = phantom.Theme.of(b);
    const content = b.new(phantom.Column(.{ .main_size = .min, .gap = 14, .children = b.newSlice(Widget, &.{
        label(b, "Unsaved changes", .{ .font = theme.body_bold_font, .size = theme.typography.heading }),
        label(b, "Enter leaves without saving, ESC stays.", .{ .size = theme.typography.label, .wrap = true }),
    }) }));
    return b.new(phantom.SizedBox{
        .width = 420,
        .child = b.new(phantom.DecoratedBox{
            .color = theme.color(.surface_high),
            .radius = theme.shape.l,
            .elevation = .e3,
            .child = b.new(phantom.Padding{ .insets = .all(24), .child = content.widget() }).widget(),
        }).widget(),
    }).widget();
}

const Style = struct {
    font: ?*phantom.text.Font = null,
    size: ?f32 = null,
    color: ?phantom.Color = null,
    wrap: bool = false,
};

fn label(b: *BuildContext, value: []const u8, style: Style) Widget {
    return b.new(phantom.Text{
        .text = value,
        .font = style.font,
        .size = style.size,
        .color = style.color,
        .wrap = style.wrap,
    }).widget();
}

/// Formats into the build arena, which lives until the frame is drawn.
fn format(b: *BuildContext, comptime fmt: []const u8, args: anytype) []const u8 {
    return b.arena.print(fmt, args) catch {
        b.sink().report(.oom, "fwsetup: no memory for a text");
        return "";
    };
}

/// A copy of firmware text with control bytes as "?", as the text view shows it.
fn clean(b: *BuildContext, s: []const u8) []const u8 {
    const out = b.arena.dupe(u8, s) catch {
        b.sink().report(.oom, "fwsetup: no memory for a text");
        return "";
    };
    for (out) |*c| {
        if (c.* < 0x20 or c.* == 0x7f) c.* = '?';
    }
    return out;
}
