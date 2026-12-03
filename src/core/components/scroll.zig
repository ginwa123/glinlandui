// Agnostic reusable Clay scroll container (toolkit-style, library only).
const std = @import("std");
const cl = @import("zclay");
const headless = @import("../testing/headless.zig");
const prop = @import("../props.zig");
const Color = @import("../color.zig").Color;
const box_mod = @import("box.zig");
const click_registry = @import("click_registry.zig");
const semantics = @import("../semantics.zig");
const frame_mod = @import("../frame.zig");
const theme_mod = @import("../theme.zig");

/// Scroll axes: vertical (column content, clips top-to-bottom), horizontal (row content, clips left-to-right), or both.
pub const Direction = enum {
    vertical,
    horizontal,
    both,
};

/// Reserved Clay IDI offsets under .ID(props.id) for the floating thumbs and the track they ride in.
pub const vthumb_index: u32 = 1;
pub const hthumb_index: u32 = 2;
pub const vtrack_index: u32 = 3;
pub const htrack_index: u32 = 4;

/// Toolkit-style scroll props.
pub const ScrollProps = struct {
    id: prop.Id,
    // Where the app declared this widget: `@src()` at the call site, which the devtool then shows as the declaration.
    src: ?std.builtin.SourceLocation = null,
    direction: Direction = .vertical,
    w: box_mod.Size = .grow,
    h: box_mod.Size = .grow,
    min_w: prop.Len = .{},
    min_h: prop.Len = .{},
    max_w: prop.Len = .{},
    max_h: prop.Len = .{},
    bg: ?Color = null,
    pad: prop.Len = .{},
    gap: prop.Len = .{},
    radius: prop.Len = .{},
    border_width: prop.Len = .{},
    border_color: Color = Color.rgb(0x00, 0x00, 0x00),
    disabled: bool = false,
    show_scrollbar: bool = true,
    scrollbar_width: prop.Len = .{ .px = 9 },
    scrollbar_margin: prop.Len = .{ .px = 4 },
    // The groove the thumb rides in. Drawn by default; false leaves only the thumb, the overlay-bar look.
    show_track: bool = true,
    // The groove's colour. Null means the theme's tone: a half step between the pane and the thumb, so it reads as a track and not as a second bar.
    track_bg: ?Color = null,
    thumb_bg: Color = Color.rgb(0x5a, 0x5a, 0x5a),
    thumb_hover_bg: Color = Color.rgb(0x7a, 0x7a, 0x7a),
    thumb_radius: prop.Len = .{ .px = 4 },
    min_thumb: prop.Len = .{ .px = 24 },
    z_index: i16 = 10,
};

/// Pure: Clay clip flags for a scroll direction.
pub fn clipAxes(direction: Direction) struct { h: bool, v: bool } {
    return switch (direction) {
        .vertical => .{ .h = false, .v = true },
        .horizontal => .{ .h = true, .v = false },
        .both => .{ .h = true, .v = true },
    };
}

/// The groove's colour when the app named none: the theme's pane and the thumb's own tone, half and half, so any palette gets a visible track that is neither.
pub fn trackTone(thumb: Color) Color {
    return Color.lerp(theme_mod.current().colors.background, thumb, 0.5);
}

/// Pure: true when content overflows the viewport on an axis (a scrollbar is needed).
pub fn needsScrollbar(viewport: f32, content: f32) bool {
    return content > viewport + 0.5;
}

/// Pure: thumb length for a track of `track_len` px.
pub fn thumbLen(viewport: f32, content: f32, track_len: f32, min_thumb: f32) f32 {
    if (!needsScrollbar(viewport, content)) return 0;
    if (content <= 0 or track_len <= 0) return 0;
    const proportional = track_len * viewport / content;
    return @min(track_len, @max(min_thumb, proportional));
}

/// Pure: thumb offset from the track start for a Clay scroll position.
pub fn thumbOffset(scroll_pos: f32, viewport: f32, content: f32, track_len: f32, thumb_len: f32) f32 {
    const max_scroll = content - viewport;
    if (max_scroll <= 0) return 0;
    const travel = track_len - thumb_len;
    if (travel <= 0) return 0;
    const t = -scroll_pos / max_scroll;
    return @min(travel, @max(0, t * travel));
}

/// Forward a wheel delta to Clay's scroll containers.
pub fn updateScroll(dx: f32, dy: f32, dt: f32) void {
    // Clay multiplies a wheel delta by 10 internally, so a trackpad would move the list ten times further than the finger. Divide it out.
    cl.updateScrollContainers(false, .{ .x = dx / frame_mod.wheel_factor, .y = dy / frame_mod.wheel_factor }, dt);
}

/// What a scroll container is showing this frame, in logical units.
pub const View = struct {
    found: bool = false,
    /// Scroll offset, positive going right.
    x: f32 = 0,
    /// Scroll offset, positive going down.
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    content_width: f32 = 0,
    content_height: f32 = 0,
};

/// Read a container's offset, viewport and content, so a virtualised list never touches Clay's own struct.
pub fn view(id: []const u8) View {
    const data = cl.getScrollContainerData(cl.getElementId(id));
    if (!data.found) return .{};
    return .{
        .found = true,
        .x = @max(-data.scroll_position.x, 0),
        .y = @max(-data.scroll_position.y, 0),
        .width = data.scroll_container_dimensions.w,
        .height = data.scroll_container_dimensions.h,
        .content_width = data.content_dimensions.w,
        .content_height = data.content_dimensions.h,
    };
}

/// The least scroll that puts the rect `[y, y + h)` (window coordinates, e.g. a caret's line box) inside the viewport.
pub fn ensureVisible(id: []const u8, y: f32, h: f32) void {
    const el = cl.getElementData(cl.getElementId(id));
    if (!el.found) return;
    const bb = el.bounding_box;
    if (y < bb.y) return scrollBy(id, 0, y - bb.y);
    const over = (y + h) - (bb.y + bb.height);
    if (over > 0) scrollBy(id, 0, over);
}

// ---- deferred reveals: a component cannot read a box it declared in the same frame, so it asks for one after the layout ----

const Reveal = struct {
    scroll_id: []const u8,
    target: cl.ElementId,
};

var reveals: [16]Reveal = undefined;
var reveal_n: usize = 0;

/// Ask for `target` to be scrolled into `scroll_id` once this frame's layout is done: mid-declare, no box exists yet.
pub fn revealAfterLayout(scroll_id: []const u8, target: cl.ElementId) void {
    if (reveal_n >= reveals.len) return;
    reveals[reveal_n] = .{ .scroll_id = scroll_id, .target = target };
    reveal_n += 1;
}

/// Apply the queued reveals. The Host calls this the moment the layout closes, which is the first moment boxes are real.
pub fn applyReveals() void {
    for (reveals[0..reveal_n]) |r| {
        const el = cl.getElementData(r.target);
        if (!el.found) continue;
        ensureVisible(r.scroll_id, el.bounding_box.y, el.bounding_box.height);
    }
    reveal_n = 0;
}

/// Programmatic scroll: nudge the container's scroll position directly (positive dy scrolls down, matching Wayland axis coords — negated internally for.
pub fn scrollBy(id: []const u8, dx: f32, dy: f32) void {
    nudgeClamped(cl.getElementId(id), .both, dx, dy);
}

/// Clamped 1:1 nudge of one container along its axes (slider units, NOT Clay's x10 wheel factor).
fn nudgeClamped(id: cl.ElementId, dir: Direction, dx: f32, dy: f32) void {
    const data = cl.getScrollContainerData(id);
    if (!data.found) return;
    const axes = clipAxes(dir);
    if (axes.h) {
        const max_x = @max(0, data.content_dimensions.w - data.scroll_container_dimensions.w);
        data.scroll_position.x = @min(0, @max(-max_x, data.scroll_position.x - dx));
    }
    if (axes.v) {
        const max_y = @max(0, data.content_dimensions.h - data.scroll_container_dimensions.h);
        data.scroll_position.y = @min(0, @max(-max_y, data.scroll_position.y - dy));
    }
}

// ---- Per-frame scroll-container registry (for drag hit-testing) ---- scroll() registers its id + direction every declare; the owner resets per frame.

const ScrollReg = struct {
    id: []const u8,
    dir: Direction,
};

var scroll_regs: [8]ScrollReg = undefined;
var scroll_reg_n: usize = 0;

/// Reset the per-frame scroll registry. Call once per frame before declare.
pub fn beginScrollFrame() void {
    scroll_reg_n = 0;
    bar_n = 0;
}

fn registerScroll(id: []const u8, dir: Direction) void {
    for (scroll_regs[0..scroll_reg_n]) |r| {
        if (std.mem.eql(u8, r.id, id)) return;
    }
    if (scroll_reg_n >= scroll_regs.len) return;
    scroll_regs[scroll_reg_n] = .{ .id = id, .dir = dir };
    scroll_reg_n += 1;
}

/// Slider-style drag scroll: nudge the topmost registered scroll container under (x, y), 1:1 clamped.
pub fn dragScroll(x: f32, y: f32, dx: f32, dy: f32) void {
    var i = scroll_reg_n;
    while (i > 0) {
        i -= 1;
        const r = scroll_regs[i];
        const el = cl.getElementData(cl.getElementId(r.id));
        if (!el.found) continue;
        const bb = el.bounding_box;
        if (x < bb.x or x >= bb.x + bb.width or y < bb.y or y >= bb.y + bb.height) continue;
        nudgeClamped(cl.getElementId(r.id), r.dir, dx, dy);
        return;
    }
}

// ---- The pill: the scrollbar thumb the pointer can grab and drag. A thumb travels less than the content does, so a grab maps pointer points onto content points instead of scrolling 1:1.

const Bar = struct {
    container: cl.ElementId,
    thumb: cl.ElementId,
    vertical: bool,
    // Content points one thumb point is worth: (content - viewport) / (track - thumb), so the pill stays under the pointer.
    ratio: f32,
    // Where the pill sat from the track's start, how long the track is, and how long the pill is: the whole bar, with no assumption about the container's padding.
    off: f32,
    track: f32,
    len: f32,
};

var bars: [16]Bar = undefined;
var bar_n: usize = 0;

const Grab = struct {
    active: bool = false,
    container: cl.ElementId = undefined,
    vertical: bool = true,
    ratio: f32 = 1,
    // The pointer position on the drag axis at the last move, so a delta is measured from where the button came down and no threshold is lost.
    last: f32 = 0,
};

var grab: Grab = .{};

/// Register one declared thumb, so a press can hit-test it and a drag can move the content through the ratio the track implies.
fn registerBar(container: cl.ElementId, thumb: cl.ElementId, vertical: bool, viewport: f32, content: f32, track: f32, thumb_len: f32, off: f32) void {
    if (bar_n >= bars.len) return;
    const travel = track - thumb_len;
    const max_scroll = content - viewport;
    // A thumb with no travel cannot move, and a ratio of zero would make a drag a no-op rather than a jump.
    if (travel <= 0.5 or max_scroll <= 0) return;
    bars[bar_n] = .{ .container = container, .thumb = thumb, .vertical = vertical, .ratio = max_scroll / travel, .off = off, .track = track, .len = thumb_len };
    bar_n += 1;
}

/// Grab the pill under (x, y), if there is one: the thumb reads its box from the frame that just laid out, exactly as a click does.
pub fn beginThumbGrab(x: f32, y: f32) bool {
    grab.active = false;
    // Newest first: the innermost scrollbar is declared last, so it is the one on top.
    var i = bar_n;
    while (i > 0) {
        i -= 1;
        const b = bars[i];
        const el = cl.getElementData(b.thumb);
        if (!el.found) continue;
        const bb = el.bounding_box;
        if (bb.width <= 0 or bb.height <= 0) continue;
        if (x < bb.x or x >= bb.x + bb.width or y < bb.y or y >= bb.y + bb.height) continue;
        grab = .{
            .active = true,
            .container = b.container,
            .vertical = b.vertical,
            .ratio = b.ratio,
            .last = if (b.vertical) y else x,
        };
        return true;
    }
    return false;
}

/// A press on the BAR rather than on the pill: the content jumps so the pill's centre lands under the pointer, and the same press keeps sliding it.
pub fn beginBarPress(x: f32, y: f32) bool {
    grab.active = false;
    // Newest first, for the same reason a grab does: the innermost bar is declared last, so it is the one on top.
    var i = bar_n;
    while (i > 0) {
        i -= 1;
        const b = bars[i];
        const el = cl.getElementData(b.thumb);
        if (!el.found) continue;
        const tb = el.bounding_box;
        if (tb.width <= 0 or tb.height <= 0) continue;
        const along = if (b.vertical) y else x;
        const cross = if (b.vertical) x else y;
        const cross_lo = if (b.vertical) tb.x else tb.y;
        const cross_len = if (b.vertical) tb.width else tb.height;
        // The track starts where the pill was declared `off` from, and runs `track` long: no dependence on the container's padding or borders.
        const track_lo = (if (b.vertical) tb.y else tb.x) - b.off;
        if (cross < cross_lo or cross >= cross_lo + cross_len) continue;
        if (along < track_lo or along >= track_lo + b.track) continue;
        // Centre the pill on the press, which is what "click the track" means everywhere; the clamp at the ends is the caller's job below.
        const move = (along - b.len * 0.5 - (if (b.vertical) tb.y else tb.x)) * b.ratio;
        if (b.vertical) {
            nudgeClamped(b.container, .vertical, 0, move);
        } else {
            nudgeClamped(b.container, .horizontal, move, 0);
        }
        // The pill is under the pointer now, so the press can drag it from here without a second click.
        grab = .{ .active = true, .container = b.container, .vertical = b.vertical, .ratio = b.ratio, .last = along };
        return true;
    }
    return false;
}

/// Move the grabbed pill with the pointer. True while a grab owns the motion, so the container's 1:1 drag does not also scroll.
pub fn moveThumb(x: f32, y: f32) bool {
    if (!grab.active) return false;
    const pointer = if (grab.vertical) y else x;
    const delta = pointer - grab.last;
    if (delta == 0) return true;
    grab.last = pointer;
    const move = delta * grab.ratio;
    if (grab.vertical) {
        nudgeClamped(grab.container, .vertical, 0, move);
    } else {
        nudgeClamped(grab.container, .horizontal, move, 0);
    }
    return true;
}

/// Let go of the pill: the release, or a press somewhere else.
pub fn endThumbGrab() void {
    grab.active = false;
}

/// True while a thumb owns the pointer.
pub fn thumbGrabbed() bool {
    return grab.active;
}

fn toSizingAxis(s: box_mod.Size, min: prop.Len, max: prop.Len) cl.SizingAxis {
    const lo = min.pts();
    const hi = max.pts();
    const constrained = !min.isNone() or !max.isNone();
    return switch (s) {
        .fit => if (constrained) .fitMinMax(.{ .min = lo, .max = hi }) else .fit,
        .grow => if (constrained) .growMinMax(.{ .min = lo, .max = hi }) else .grow,
        .fixed => |v| .fixed(v),
        .percent => |v| .percent(v),
        .clamp => |c| if (c.grow) .growMinMax(.{ .min = c.min, .max = c.max }) else .fitMinMax(.{ .min = c.min, .max = c.max }),
    };
}

/// Declare a scroll container: Clay clip element (.ID(props.id)) with the mapped sizing/padding/gap/radius, `children(ctx)` invoked inside for.
pub fn scroll(props: ScrollProps, ctx: anytype, comptime children: fn (@TypeOf(ctx)) void) void {
    registerScroll(props.id.str(), props.direction);
    const axes = clipAxes(props.direction);
    // Content flows along the scroll axis: rows overflow horizontally, columns overflow vertically (both => column; wrap rows in a row box for horizontal.
    const dir: cl.LayoutDirection = switch (props.direction) {
        .horizontal => .left_to_right,
        .vertical, .both => .top_to_bottom,
    };
    // The thumb floats OVER the viewport, so an overflowing container insets its content by the gutter the thumb occupies.
    const pad = cl.Padding{
        .left = props.pad.whole(),
        .right = props.pad.add(scrollbarGutter(props, axes.v, true)).whole(),
        .top = props.pad.whole(),
        .bottom = props.pad.add(scrollbarGutter(props, axes.h, false)).whole(),
    };
    cl.UI()(.{
        .id = props.id.clay(),
        .layout = .{
            .direction = dir,
            .sizing = .{
                .w = toSizingAxis(props.w, props.min_w, props.max_w),
                .h = toSizingAxis(props.h, props.min_h, props.max_h),
            },
            .padding = pad,
            .child_gap = props.gap.whole(),
        },
        // By ID, not Clay_GetScrollOffset(): that matches the open element by a stale pointer and drops the offset when an earlier element blinks.
        .clip = .{ .horizontal = axes.h, .vertical = axes.v, .child_offset = cl.getScrollOffsetById(props.id.clay()) },
        .background_color = if (props.bg) |b| b.toClay() else .{ 0, 0, 0, 0 },
        .corner_radius = .all(props.radius.pts()),
        .border = if (!props.border_width.isNone()) .{
            .color = props.border_color.toClay(),
            .width = .outside(props.border_width.whole()),
        } else .{},
    })({
        // Clip ancestry for the semantics layer: every node registered inside this container records it, so resolve() can compute what is actually visible and.
        semantics.pushAncestor(props.id.clay(), true);
        // A filled viewport is its own surface: a click on the container is the container's, never a widget the fill hides.
        if (props.bg) |b| click_registry.occludeFill(props.id.clay(), b);
        // A target inside a scroll container answers only inside it (a row scrolled under the footer must not swallow the footer's click); by ID, resolved in the frame the click lands in, because this box is not known until its own layout closes.
        click_registry.pushClip(props.id.clay());
        children(ctx);
        click_registry.popClip();
        semantics.popAncestor();
    });
    // The container's own node is registered AFTER the pop, so it does not list itself as an ancestor.
    semantics.registerAt(@src(), .{
        .declared = semantics.declaredAt(props.src),
        .id = props.id.clay(),
        .tag = props.id.str(),
        .role = .scroll,
        .actions = .{ .scroll = true },
        .flags = .{ .enabled = !props.disabled },
    });
    if (!props.show_scrollbar or props.disabled) return;
    declareScrollbars(props);
}

// Width a scrollbar takes out of the content on its axis: the thumb plus the margin it floats by, or zero when nothing overflows.
fn scrollbarGutter(props: ScrollProps, axis: bool, vertical: bool) prop.Len {
    if (!axis or !props.show_scrollbar or props.disabled) return prop.Len.none;
    const data = cl.getScrollContainerData(props.id.clay());
    if (!data.found) return prop.Len.none;
    const viewport = if (vertical) data.scroll_container_dimensions.h else data.scroll_container_dimensions.w;
    const content = if (vertical) data.content_dimensions.h else data.content_dimensions.w;
    if (!needsScrollbar(viewport, content)) return prop.Len.none;
    return props.scrollbar_width.add(props.scrollbar_margin);
}

/// Floating scrollbar thumbs for every overflowing scroll axis, attached to the viewport (previous-frame scroll data; first frame declares nothing —.
fn declareScrollbars(props: ScrollProps) void {
    const data = cl.getScrollContainerData(props.id.clay());
    if (!data.found) return;
    const parent_id = props.id.clay().id;
    const axes = clipAxes(props.direction);
    if (axes.v) {
        const viewport = data.scroll_container_dimensions.h;
        const content = data.content_dimensions.h;
        if (needsScrollbar(viewport, content)) {
            const track = @max(0, viewport - props.scrollbar_margin.scaled(2).pts());
            const len = thumbLen(viewport, content, track, props.min_thumb.pts());
            if (len > 0) {
                const off = thumbOffset(data.scroll_position.y, viewport, content, track, len);
                const w: f32 = props.scrollbar_width.pts();
                if (props.show_track) {
                    cl.UI()(.{
                        .id = .IDI(props.id.str(), vtrack_index),
                        .floating = .{
                            .attach_to = .to_element_with_id,
                            .parentId = parent_id,
                            .attach_points = .{ .element = .right_top, .parent = .right_top },
                            .offset = .{ .x = -props.scrollbar_margin.pts(), .y = props.scrollbar_margin.pts() },
                            .z_index = props.z_index,
                            .pointer_capture_mode = .passthrough,
                        },
                        .layout = .{ .sizing = .{ .w = .fixed(w), .h = .fixed(track) } },
                        .background_color = (props.track_bg orelse trackTone(props.thumb_bg)).toClay(),
                        .corner_radius = .all(props.thumb_radius.pts()),
                    })({});
                }
                // The attach point is the edge the bar sits against, so the margin is the whole offset: subtracting the width pushed it 8 px in.
                cl.UI()(.{
                    .id = .IDI(props.id.str(), vthumb_index),
                    .floating = .{
                        .attach_to = .to_element_with_id,
                        .parentId = parent_id,
                        .attach_points = .{ .element = .right_top, .parent = .right_top },
                        .offset = .{ .x = -props.scrollbar_margin.pts(), .y = props.scrollbar_margin.pts() + off },
                        .z_index = props.z_index + 1,
                        // The pill is a control, not a decoration: it has to answer the pointer, or the only way to scroll is a drag over the content.
                        .pointer_capture_mode = .capture,
                    },
                    .layout = .{ .sizing = .{ .w = .fixed(w), .h = .fixed(len) } },
                    .background_color = (if (cl.pointerOver(cl.ElementId.IDI(props.id.str(), vthumb_index))) props.thumb_hover_bg else props.thumb_bg).toClay(),
                    .corner_radius = .all(props.thumb_radius.pts()),
                })({});
                registerBar(props.id.clay(), cl.ElementId.IDI(props.id.str(), vthumb_index), true, viewport, content, track, len, off);
            }
        }
    }
    if (axes.h) {
        const viewport = data.scroll_container_dimensions.w;
        const content = data.content_dimensions.w;
        if (needsScrollbar(viewport, content)) {
            const track = @max(0, viewport - props.scrollbar_margin.scaled(2).pts());
            const len = thumbLen(viewport, content, track, props.min_thumb.pts());
            if (len > 0) {
                const off = thumbOffset(data.scroll_position.x, viewport, content, track, len);
                const w: f32 = props.scrollbar_width.pts();
                if (props.show_track) {
                    cl.UI()(.{
                        .id = .IDI(props.id.str(), htrack_index),
                        .floating = .{
                            .attach_to = .to_element_with_id,
                            .parentId = parent_id,
                            .attach_points = .{ .element = .left_bottom, .parent = .left_bottom },
                            .offset = .{ .x = props.scrollbar_margin.pts(), .y = -props.scrollbar_margin.pts() },
                            .z_index = props.z_index,
                            .pointer_capture_mode = .passthrough,
                        },
                        .layout = .{ .sizing = .{ .w = .fixed(track), .h = .fixed(w) } },
                        .background_color = (props.track_bg orelse trackTone(props.thumb_bg)).toClay(),
                        .corner_radius = .all(props.thumb_radius.pts()),
                    })({});
                }
                cl.UI()(.{
                    .id = .IDI(props.id.str(), hthumb_index),
                    .floating = .{
                        .attach_to = .to_element_with_id,
                        .parentId = parent_id,
                        .attach_points = .{ .element = .left_bottom, .parent = .left_bottom },
                        .offset = .{ .x = props.scrollbar_margin.pts() + off, .y = -props.scrollbar_margin.pts() },
                        .z_index = props.z_index + 1,
                        // The pill is a control, not a decoration: it has to answer the pointer, or the only way to scroll is a drag over the content.
                        .pointer_capture_mode = .capture,
                    },
                    .layout = .{ .sizing = .{ .w = .fixed(len), .h = .fixed(w) } },
                    .background_color = (if (cl.pointerOver(cl.ElementId.IDI(props.id.str(), hthumb_index))) props.thumb_hover_bg else props.thumb_bg).toClay(),
                    .corner_radius = .all(props.thumb_radius.pts()),
                })({});
                registerBar(props.id.clay(), cl.ElementId.IDI(props.id.str(), hthumb_index), false, viewport, content, track, len, off);
            }
        }
    }
}

fn emptyChildren(_: void) void {}

fn declareEmptyScroll() void {
    scroll(.{ .id = .{ .text = "test-empty-scroll" }, .h = .{ .fixed = 100 } }, {}, emptyChildren);
}

/// Run one headless Clay frame around `declare_fn`, returning the render commands (valid until the next beginLayout).
fn layoutCommands(declare_fn: *const fn () void) ![]cl.RenderCommand {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declare_fn();
    return cl.endLayout();
}

fn countScissors(cmds: []cl.RenderCommand) usize {
    var n: usize = 0;
    for (cmds) |c| switch (c.command_type) {
        .scissor_start => n += 1,
        else => {},
    };
    return n;
}

test "ScrollProps carries neutral defaults (scrollbar on)" {
    const p = ScrollProps{ .id = .{ .text = "x" } };
    try std.testing.expect(p.direction == .vertical);
    try std.testing.expect(p.w == .grow);
    try std.testing.expect(p.h == .grow);
    try std.testing.expect(p.bg == null);
    try std.testing.expectEqual(@as(f32, 0), p.pad.pts());
    try std.testing.expectEqual(@as(f32, 0), p.gap.pts());
    try std.testing.expectEqual(@as(f32, 0), p.radius.pts());
    try std.testing.expectEqual(@as(f32, 0), p.border_width.pts());
    try std.testing.expect(!p.disabled);
    try std.testing.expect(p.show_scrollbar);
    try std.testing.expectEqual(@as(f32, 9), p.scrollbar_width.pts());
    try std.testing.expect(p.track_bg == null);
    try std.testing.expectEqual(Color.rgb(0x5a, 0x5a, 0x5a), p.thumb_bg);
    try std.testing.expectEqual(Color.rgb(0x7a, 0x7a, 0x7a), p.thumb_hover_bg);
    try std.testing.expectEqual(@as(f32, 24), p.min_thumb.pts());
}

test "clipAxes maps direction to Clay clip flags" {
    try std.testing.expect(!clipAxes(.vertical).h and clipAxes(.vertical).v);
    try std.testing.expect(clipAxes(.horizontal).h and !clipAxes(.horizontal).v);
    try std.testing.expect(clipAxes(.both).h and clipAxes(.both).v);
}

test "needsScrollbar only when content overflows the viewport" {
    try std.testing.expect(!needsScrollbar(100, 100));
    try std.testing.expect(!needsScrollbar(100, 50));
    try std.testing.expect(!needsScrollbar(100, 100.4));
    try std.testing.expect(needsScrollbar(100, 101));
    try std.testing.expect(needsScrollbar(100, 400));
}

test "thumbLen is proportional, clamped to min and track" {
    // Half visible => half the track.
    try std.testing.expectApproxEqAbs(@as(f32, 50), thumbLen(100, 200, 100, 24), 0.001);
    // Tiny visible fraction => min clamp wins over a sliver.
    try std.testing.expectApproxEqAbs(@as(f32, 24), thumbLen(10, 200, 100, 24), 0.001);
    // Oversized min_thumb never escapes the track.
    try std.testing.expectApproxEqAbs(@as(f32, 100), thumbLen(10, 20, 100, 200), 0.001);
    // Fitting content => no thumb.
    try std.testing.expectEqual(@as(f32, 0), thumbLen(100, 100, 100, 24));
    try std.testing.expectEqual(@as(f32, 0), thumbLen(100, 50, 100, 24));
}

test "thumbOffset maps the scroll range onto the thumb travel" {
    // viewport 100, content 400 => max_scroll 300, travel 100 - 25 = 75.
    const track: f32 = 100;
    const len: f32 = 25;
    try std.testing.expectApproxEqAbs(@as(f32, 0), thumbOffset(0, 100, 400, track, len), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 37.5), thumbOffset(-150, 100, 400, track, len), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 75), thumbOffset(-300, 100, 400, track, len), 0.001);
    // Overscroll clamps to the travel ends.
    try std.testing.expectApproxEqAbs(@as(f32, 0), thumbOffset(50, 100, 400, track, len), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 75), thumbOffset(-9999, 100, 400, track, len), 0.001);
    // Fitting content => no travel.
    try std.testing.expectEqual(@as(f32, 0), thumbOffset(0, 100, 100, track, len));
}

test "scroll declares the clip container id" {
    _ = try layoutCommands(declareEmptyScroll);
    try std.testing.expect(cl.getElementData(cl.getElementId("test-empty-scroll")).found);
}

test "scroll emits scissor commands (clip container)" {
    const cmds = try layoutCommands(declareEmptyScroll);
    try std.testing.expect(countScissors(cmds) >= 1);
}

fn hChildren(_: void) void {
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        cl.UI()(.{
            .layout = .{ .sizing = .{ .w = .fixed(80), .h = .fixed(40) } },
            .background_color = .{ 100, 100, 100, 255 },
        })({});
    }
}

fn declareHScroll() void {
    scroll(.{ .id = .{ .text = "test-h-scroll" }, .direction = .horizontal, .w = .{ .fixed = 200 }, .h = .{ .fixed = 60 } }, {}, hChildren);
}

test "horizontal scroll lays content out in a row (x grows)" {
    _ = try layoutCommands(declareHScroll);
    const box = cl.getElementData(cl.getElementId("test-h-scroll")).bounding_box;
    // 6 x 80px cells overflow the 200px viewport => clipped, not grown.
    try std.testing.expectApproxEqAbs(@as(f32, 200), box.width, 0.5);
    try std.testing.expect(countScissors(try layoutCommands(declareEmptyScroll)) >= 1);
}

// ---- Two-frame scrollbar tests: the thumb reads previous-frame scroll data (same one-frame lag as the official Clay scrollbar example), so frame 1.

fn overflowChildren(_: void) void {
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        cl.UI()(.{
            .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(40) } },
            .background_color = .{ 100, 100, 100, 255 },
        })({});
    }
}

fn declareOverflowScroll() void {
    scroll(.{ .id = .{ .text = "test-scroll" }, .h = .{ .fixed = 100 }, .w = .{ .fixed = 200 } }, {}, overflowChildren);
}

fn declareOverflowNoBar() void {
    scroll(.{ .id = .{ .text = "test-scroll-nobar" }, .h = .{ .fixed = 100 }, .w = .{ .fixed = 200 }, .show_scrollbar = false }, {}, overflowChildren);
}

fn declareFitScroll() void {
    scroll(.{ .id = .{ .text = "test-scroll-fit" }, .h = .{ .fixed = 400 }, .w = .{ .fixed = 200 } }, {}, overflowChildren);
}

/// Run TWO headless frames around `declare_fn` in one Clay context and return the second frame's commands (scroll data is previous-frame).
fn layoutCommandsSecondFrame(declare_fn: *const fn () void) ![]cl.RenderCommand {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declare_fn();
    _ = cl.endLayout();
    cl.beginLayout();
    declare_fn();
    return cl.endLayout();
}

test "overflowing vertical scroll shows a thumb on the second frame" {
    _ = try layoutCommandsSecondFrame(declareOverflowScroll);
    try std.testing.expect(cl.getElementData(cl.ElementId.IDI("test-scroll", vthumb_index)).found);
}

test "show_scrollbar=false declares no thumb even when overflowing" {
    _ = try layoutCommandsSecondFrame(declareOverflowNoBar);
    try std.testing.expect(!cl.getElementData(cl.ElementId.IDI("test-scroll-nobar", vthumb_index)).found);
}

test "fitting content declares no thumb (nothing to scroll)" {
    _ = try layoutCommandsSecondFrame(declareFitScroll);
    try std.testing.expect(!cl.getElementData(cl.ElementId.IDI("test-scroll-fit", vthumb_index)).found);
}

fn declareOverflowHScroll() void {
    scroll(.{ .id = .{ .text = "test-scroll-h" }, .direction = .horizontal, .w = .{ .fixed = 200 }, .h = .{ .fixed = 60 } }, {}, hChildren);
}

test "overflowing horizontal scroll shows a bottom thumb on the second frame" {
    _ = try layoutCommandsSecondFrame(declareOverflowHScroll);
    try std.testing.expect(cl.getElementData(cl.ElementId.IDI("test-scroll-h", hthumb_index)).found);
    // No vertical thumb for a horizontal-only scroll.
    try std.testing.expect(!cl.getElementData(cl.ElementId.IDI("test-scroll-h", vthumb_index)).found);
}

// ---- Scroll-delta regression tests: a wheel delta must move CONTENT, not just the thumb.

fn scrollProbeChildren(_: void) void {
    cl.UI()(.{
        .id = .ID("scroll-probe"),
        .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(40) } },
        .background_color = .{ 200, 50, 50, 255 },
    })({});
    var i: usize = 0;
    while (i < 9) : (i += 1) {
        cl.UI()(.{
            .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(40) } },
            .background_color = .{ 100, 100, 100, 255 },
        })({});
    }
}

fn declareProbeScroll() void {
    scroll(.{ .id = .{ .text = "test-scroll-probe" }, .h = .{ .fixed = 100 }, .w = .{ .fixed = 200 } }, {}, scrollProbeChildren);
}

/// Two frames in one context with pointer + wheel control.
fn layoutScrollFrames(dx: f32, dy: f32) ![2]f32 {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    const y0 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    // Frame 2: hover the container, wheel, re-declare.
    const box = cl.getElementData(cl.getElementId("test-scroll-probe")).bounding_box;
    cl.setPointerState(.{ .x = box.x + box.width * 0.5, .y = box.y + box.height * 0.5 }, false);
    updateScroll(dx, dy, 1.0 / 60.0);
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    return .{ y0, y1 };
}

test "wheel delta moves scroll content (not just the thumb)" {
    // Clay coords: negative dy scrolls down (content moves up). Five points of gesture move five pixels, not fifty.
    const ys = try layoutScrollFrames(0, -5);
    try std.testing.expectApproxEqAbs(ys[0] - 5, ys[1], 0.5);
}

test "every clipped element keeps its own scroll data, past the old ceiling of 64" {
    // Clay sized this table for 64 containers; a chat pane with one clipped row per message runs straight past it,
    // and the overflow was refused with an internal error while those rows lost their scroll state.
    // A context of its own, handed back afterwards: the next test's `minMemorySize` reads whatever is current.
    const previous = cl.getCurrentContext();
    const mem_size = cl.minMemorySize();
    const buf = try std.heap.page_allocator.alloc(u8, mem_size);
    const arena = cl.Arena.init(buf);
    _ = cl.initialize(arena, .{ .w = 720, .h = 480 }, .{});
    cl.setMeasureTextFunction(void, {}, headless.stubMeasure);
    cl.setPointerState(.{ .x = 99999, .y = 99999 }, false);
    defer {
        cl.setCurrentContext(previous);
        std.heap.page_allocator.free(buf);
    }

    const clipped: u32 = 80;
    cl.beginLayout();
    var index: u32 = 0;
    while (index < clipped) : (index += 1) {
        cl.UI()(.{
            .id = .IDI("clip-probe", index + 1),
            .layout = .{ .sizing = .{ .w = .fixed(10), .h = .fixed(10) } },
            .clip = .{ .horizontal = true, .vertical = true },
        })({});
    }
    _ = cl.endLayout();

    index = 0;
    while (index < clipped) : (index += 1) {
        const data = cl.getScrollContainerData(.IDI("clip-probe", index + 1));
        try std.testing.expect(data.found);
    }
}

test "wheel delta updates scrollPosition consistently with content" {
    _ = try layoutScrollFrames(0, -5);
    const data = cl.getScrollContainerData(cl.getElementId("test-scroll-probe"));
    try std.testing.expect(data.found);
    try std.testing.expectApproxEqAbs(@as(f32, -5), data.scroll_position.y, 0.5);
}

// Boxes declared BEFORE the scroll container: one element appearing earlier shifts the container's index in Clay's element array.
var filler_boxes: usize = 0;

fn declareWithFiller() void {
    var i: usize = 0;
    while (i < filler_boxes) : (i += 1) {
        cl.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(1) } } })({});
    }
    declareProbeScroll();
}

test "the scroll offset survives an element declared before the container" {
    const mem_size = cl.minMemorySize();
    const buf = try std.heap.page_allocator.alloc(u8, mem_size);
    const arena = cl.Arena.init(buf);
    _ = cl.initialize(arena, .{ .w = 720, .h = 480 }, .{});
    cl.setMeasureTextFunction(void, {}, headless.stubMeasure);

    filler_boxes = 0;
    cl.setPointerState(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declareWithFiller();
    _ = cl.endLayout();
    const box = cl.getElementData(cl.getElementId("test-scroll-probe")).bounding_box;
    const off0 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y - box.y;

    // Wheel down 40 with the pointer over the container: the content moves up 40.
    cl.setPointerState(.{ .x = box.x + 1, .y = box.y + 1 }, false);
    updateScroll(0, -40, 1.0 / 60.0);
    cl.beginLayout();
    declareWithFiller();
    _ = cl.endLayout();
    const off1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y - cl.getElementData(cl.getElementId("test-scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(off0 - 40, off1, 0.5);

    // One extra element before the container, exactly like a caret blinking into the frame: the offset must not move.
    filler_boxes = 1;
    cl.beginLayout();
    declareWithFiller();
    _ = cl.endLayout();
    const off2 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y - cl.getElementData(cl.getElementId("test-scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(off1, off2, 0.5);
}

test "an overflowing container insets its content by the scrollbar gutter" {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);

    // Frame 1 knows nothing about the content yet, so there is no thumb and no gutter.
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    const w1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.width;

    // Frame 2 sees 400 px of content in a 100 px viewport: the thumb appears and the content stops short of it.
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    const w2 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.width;

    try std.testing.expectApproxEqAbs(@as(f32, 200), w1, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200 - 9 - 4), w2, 0.5);
}

// ---- Slider-style drag tests: pointer down = scroll down (content up), 1:1 clamped — the scrollbar-slider convention (Clay's built-in drag is.

const dispatch = @import("dispatch.zig");

/// Drag harness: fresh context + parked frame-1 declare (registers the container id); returns container center + probe y at scroll 0.
fn dragSetup(s: *dispatch.PtrState) !struct { cx: f32, cy: f32, y0: f32 } {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    beginScrollFrame();
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    s.* = .{};
    const box = cl.getElementData(cl.getElementId("test-scroll-probe")).bounding_box;
    const y0 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    return .{ .cx = box.x + box.width * 0.5, .cy = box.y + box.height * 0.5, .y0 = y0 };
}

/// Re-declare one frame (picks up scroll_position mutations).
fn dragFrame() void {
    beginScrollFrame();
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
}

test "drag down scrolls down 1:1 (slider-style)" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dispatch.pointerEvent(&s, h.cx, h.cy, true, 272, 720, 480);
    dispatch.pointerEvent(&s, h.cx, h.cy + 40, false, 0, 720, 480);
    try std.testing.expect(s.dragging);
    // Slider-style: pointer down 40 = content up 40.
    dragScroll(h.cx, h.cy + 40, 0, 40);
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 40, y1, 0.5);
}

test "drag up scrolls up (slider-style)" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    // Wheel down first (60 points of gesture = 60 px), so a 30 px drag up has room.
    cl.setPointerState(.{ .x = h.cx, .y = h.cy }, false);
    updateScroll(0, -60, 1.0 / 60.0);
    dragFrame();
    const ym = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 60, ym, 0.5);
    dispatch.pointerEvent(&s, h.cx, h.cy, true, 272, 720, 480);
    dispatch.pointerEvent(&s, h.cx, h.cy - 30, false, 0, 720, 480);
    try std.testing.expect(s.dragging);
    dragScroll(h.cx, h.cy - 30, 0, -30);
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(ym + 30, y1, 0.5);
}

test "drag clamps at the content end" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dispatch.pointerEvent(&s, h.cx, h.cy, true, 272, 720, 480);
    dispatch.pointerEvent(&s, h.cx, h.cy + 40, false, 0, 720, 480);
    // Content is 400px in a 100px viewport: max scroll is 300.
    dragScroll(h.cx, h.cy + 40, 0, 5000);
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 300, y1, 0.5);
}

test "drag outside any container scrolls nothing" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dispatch.pointerEvent(&s, 500, 400, true, 272, 720, 480);
    dispatch.pointerEvent(&s, 500, 450, false, 0, 720, 480);
    dragScroll(500, 450, 0, 50);
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0, y1, 0.5);
}

// ---- The pill: a press on the scrollbar thumb grabs it, and the drag maps thumb travel onto content travel ----

/// The vertical pill of the probe scroll, from the frame that just laid out.
fn probeThumbBox() cl.BoundingBox {
    return cl.getElementData(cl.ElementId.IDI("test-scroll-probe", vthumb_index)).bounding_box;
}

fn declareNoTrackScroll() void {
    scroll(.{ .id = .{ .text = "test-scroll-probe" }, .h = .{ .fixed = 100 }, .w = .{ .fixed = 200 }, .show_track = false }, {}, scrollProbeChildren);
}

test "an overflowing bar draws a groove, and the pill rides at its start" {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    // A bar is declared from the previous frame's scroll data, so the second frame is the one that has boxes.
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();
    cl.beginLayout();
    declareProbeScroll();
    _ = cl.endLayout();

    const lane = cl.getElementData(cl.ElementId.IDI("test-scroll-probe", vtrack_index));
    try std.testing.expect(lane.found);
    const lb = lane.bounding_box;
    const pill = probeThumbBox();
    // The groove and the pill share a lane and a width, and at scroll 0 the pill sits at the groove's start.
    try std.testing.expectApproxEqAbs(pill.x, lb.x, 0.5);
    try std.testing.expectApproxEqAbs(pill.width, lb.width, 0.5);
    try std.testing.expectApproxEqAbs(pill.y, lb.y, 0.5);
    // 100 points of viewport, 4 of margin at each end: the groove is the 92 the pill travels.
    try std.testing.expectApproxEqAbs(@as(f32, 92), lb.height, 0.5);
}

test "show_track false leaves only the pill, the overlay-bar look" {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declareNoTrackScroll();
    _ = cl.endLayout();
    cl.beginLayout();
    declareNoTrackScroll();
    _ = cl.endLayout();

    try std.testing.expect(!cl.getElementData(cl.ElementId.IDI("test-scroll-probe", vtrack_index)).found);
    // The pill is still there: the bar answers the pointer, it just has no groove.
    try std.testing.expect(probeThumbBox().height > 0);
}

test "the default groove tone sits between the pane and the pill" {
    // The theme in force, not a copy of its numbers: a retheme must move the groove with the pane.
    const pane = theme_mod.current().colors.background;
    const pill = Color.rgb(0x5a, 0x5a, 0x5a);
    const groove = trackTone(pill);
    const lo = @min(pane.r(), pill.r());
    const hi = @max(pane.r(), pill.r());
    try std.testing.expect(groove.r() > lo and groove.r() < hi);
}

test "a press on the pill grabs it, and dragging it moves the content through the track ratio" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    // A thumb is declared from the previous frame's scroll data, so the second frame is the one that has a box.
    dragFrame();
    const bb = probeThumbBox();
    const cx = bb.x + bb.width * 0.5;
    const cy = bb.y + bb.height * 0.5;
    try std.testing.expect(beginThumbGrab(cx, cy));
    try std.testing.expect(thumbGrabbed());
    // 300 scrollable points over 68 points of thumb travel (a 92 point track, a 24 point thumb): one point of pill is 4.4 of content.
    try std.testing.expect(moveThumb(cx, cy + 10));
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 10 * (300.0 / 68.0), y1, 1.0);
    endThumbGrab();
    try std.testing.expect(!thumbGrabbed());
    // A drag after the release is nobody's: the container's 1:1 path takes it again.
    try std.testing.expect(!moveThumb(cx, cy + 20));
}

test "a press on the track below the pill jumps the content and keeps the pill grabbed" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    // A thumb is declared from the previous frame's scroll data, so the second frame is the one with a box; at scroll 0 the pill sits at the track's start.
    dragFrame();
    const bb = probeThumbBox();
    const cx = bb.x + bb.width * 0.5;
    const press_y = bb.y + 40;
    try std.testing.expect(beginBarPress(cx, press_y));
    try std.testing.expect(thumbGrabbed());
    dragFrame();
    // Centring a 24 point pill on a press 40 points down the track is 28 points of pill travel, at 300/68 content points each.
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 28 * (300.0 / 68.0), y1, 1.0);
    endThumbGrab();
    try std.testing.expect(!thumbGrabbed());
}

test "a press past the end of the track stops at the last content point" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dragFrame();
    const bb = probeThumbBox();
    const cx = bb.x + bb.width * 0.5;
    // 88 points down a 92 point track asks for more travel than the 68 the pill has left, so the content stops at its end rather than overshooting.
    try std.testing.expect(beginBarPress(cx, bb.y + 88));
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 300, y1, 1.0);
    endThumbGrab();
}

test "a press in the content beside the bar is not a bar press" {
    var s = dispatch.PtrState{};
    _ = try dragSetup(&s);
    dragFrame();
    const bb = probeThumbBox();
    // The bar is a strip the pill's own width wide: a press 40 points into the content must stay a content press.
    try std.testing.expect(!beginBarPress(bb.x - 40, bb.y + 40));
    try std.testing.expect(!thumbGrabbed());
}

test "a press away from the pill grabs nothing, so a content drag stays 1:1" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dragFrame();
    try std.testing.expect(!beginThumbGrab(h.cx, h.cy));
    try std.testing.expect(!thumbGrabbed());
    try std.testing.expect(!moveThumb(h.cx, h.cy + 10));
}

test "a pill drag past the end stops at the last content point" {
    var s = dispatch.PtrState{};
    const h = try dragSetup(&s);
    dragFrame();
    const bb = probeThumbBox();
    const cx = bb.x + bb.width * 0.5;
    const cy = bb.y + bb.height * 0.5;
    try std.testing.expect(beginThumbGrab(cx, cy));
    try std.testing.expect(moveThumb(cx, cy + 5000));
    dragFrame();
    const y1 = cl.getElementData(cl.getElementId("scroll-probe")).bounding_box.y;
    try std.testing.expectApproxEqAbs(h.y0 - 300, y1, 1.0);
    endThumbGrab();
}

test "the horizontal pill drags its content through its own ratio" {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    beginScrollFrame();
    cl.beginLayout();
    declareOverflowHScroll();
    _ = cl.endLayout();
    beginScrollFrame();
    cl.beginLayout();
    declareOverflowHScroll();
    _ = cl.endLayout();

    const bb = cl.getElementData(cl.ElementId.IDI("test-scroll-h", hthumb_index)).bounding_box;
    const cx = bb.x + bb.width * 0.5;
    const cy = bb.y + bb.height * 0.5;
    try std.testing.expect(beginThumbGrab(cx, cy));
    try std.testing.expect(moveThumb(cx + 10, cy));
    // 280 scrollable points over 112 points of travel: ten points of pill is twenty-five of content.
    try std.testing.expectApproxEqAbs(@as(f32, -25), cl.getScrollContainerData(cl.getElementId("test-scroll-h")).scroll_position.x, 0.5);
    endThumbGrab();
}

var ensure_child_h: f32 = 400;

fn declareEnsureChild(_: void) void {
    cl.UI()(.{
        .id = cl.getElementId("test-ensure-child"),
        .layout = .{ .sizing = .{ .w = .grow, .h = .{ .type = .fixed, .size = .{ .minmax = .{ .min = ensure_child_h, .max = ensure_child_h } } } } },
    })({});
}

fn declareEnsureBox() void {
    scroll(.{
        .id = .{ .text = "test-ensure" },
        .direction = .vertical,
        .w = .{ .fixed = 200 },
        .h = .{ .fixed = 100 },
    }, {}, declareEnsureChild);
}

test "ensureVisible scrolls the least amount that shows a rect, and nothing when it already does" {
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    beginScrollFrame();
    cl.beginLayout();
    declareEnsureBox();
    _ = cl.endLayout();

    // Already inside the viewport: nothing moves.
    ensureVisible("test-ensure", 40, 20);
    try std.testing.expectApproxEqAbs(@as(f32, 0), view("test-ensure").y, 0.01);

    // 20 points below the bottom edge: exactly that far, no more.
    ensureVisible("test-ensure", 300, 20);
    try std.testing.expectApproxEqAbs(@as(f32, 220), view("test-ensure").y, 0.01);

    // A rect drawn above the viewport (content 30, scrolled by 220) scrolls back up to it.
    ensureVisible("test-ensure", -190, 20);
    try std.testing.expectApproxEqAbs(@as(f32, 30), view("test-ensure").y, 0.01);

    // And an unknown container is a no-op rather than a crash.
    ensureVisible("test-ensure-missing", 500, 20);
}

// ---- the clip, in pixels ---------------------------------------------------------------------------------------

const soft = @import("../render_software.zig");
const testing = std.testing;

var bleed_rows: [20][]const u8 = undefined;

fn bleedChildren(_: void) void {
    for (&bleed_rows, 0..) |line, i| {
        _ = i;
        cl.text(line, .{ .font_size = 10, .color = .{ 1, 1, 1, 1 } });
    }
}

fn declareBleedScroll(_: void) void {
    scroll(.{
        .id = .{ .text = "test-bleed-scroll" },
        .direction = .vertical,
        .w = .{ .fixed = 200 },
        .h = .{ .fixed = 100 },
        .show_scrollbar = false,
    }, {}, bleedChildren);
}

test "a scrolled box paints nothing outside itself, in either direction" {
    for (&bleed_rows) |*line| line.* = "row";
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declareBleedScroll({});
    _ = cl.endLayout();
    // Scrolled to the middle: the content is offset by a negative child_offset, which is when a missing clip shows.
    scrollBy("test-bleed-scroll", 0, 60);
    cl.beginLayout();
    declareBleedScroll({});
    const cmds = cl.endLayout();
    try std.testing.expect(view("test-bleed-scroll").y != 0);

    var surface = try soft.Surface.init(std.testing.allocator, 300, 200);
    defer surface.deinit();
    surface.setClearColor(.{ 0.0, 0.0, 0.0, 1.0 });
    surface.clear();
    surface.renderCommands(cmds);
    var outside: usize = 0;
    var y: i64 = 0;
    while (y < 200) : (y += 1) {
        var x: i64 = 0;
        while (x < 300) : (x += 1) {
            const inside = x < 200 and y < 100;
            if (inside) continue;
            const px = surface.px(x, y);
            if (px[0] != 0 or px[1] != 0 or px[2] != 0) outside += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), outside);
}

// A scrolled page holding a scrolled box: the real nesting, where an inner clip must follow the outer offset.
fn declareNested(_: void) void {
    scroll(.{
        .id = .{ .text = "test-outer" },
        .direction = .vertical,
        .w = .{ .fixed = 300 },
        .h = .{ .fixed = 200 },
        .show_scrollbar = false,
    }, {}, nestedChildren);
}

fn nestedChildren(_: void) void {
    // A tall spacer pushes the inner box well below the outer viewport's top.
    cl.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(150) } } })({});
    scroll(.{
        .id = .{ .text = "test-inner" },
        .direction = .vertical,
        .w = .{ .fixed = 200 },
        .h = .{ .fixed = 100 },
        .show_scrollbar = false,
    }, {}, bleedChildren);
    cl.UI()(.{ .layout = .{ .sizing = .{ .w = .grow, .h = .fixed(150) } } })({});
}

test "an inner scrolled box clips to itself even when the outer page is scrolled" {
    for (&bleed_rows) |*line| line.* = "row";
    headless.begin(.{ .x = 99999, .y = 99999 }, false);
    cl.beginLayout();
    declareNested({});
    _ = cl.endLayout();

    // Scroll both: the outer by 60 so the inner box sits higher, and the inner by 60 so its rows are offset.
    scrollBy("test-outer", 0, 60);
    scrollBy("test-inner", 0, 60);
    cl.beginLayout();
    declareNested({});
    const cmds = cl.endLayout();
    try testing.expect(view("test-inner").y != 0);

    // Every command the inner box owns must be inside its own box: that is what a scissor is for.
    const inner = cl.getElementData(cl.getElementId("test-inner")).bounding_box;
    var surface = try soft.Surface.init(std.testing.allocator, 400, 300);
    defer surface.deinit();
    surface.setClearColor(.{ 0.0, 0.0, 0.0, 1.0 });
    surface.clear();
    surface.renderCommands(cmds);
    var outside: usize = 0;
    var y: i64 = 0;
    while (y < 300) : (y += 1) {
        var x: i64 = 0;
        while (x < 400) : (x += 1) {
            const inside = @as(f32, @floatFromInt(x)) >= inner.x and @as(f32, @floatFromInt(x)) < inner.x + inner.width and
                @as(f32, @floatFromInt(y)) >= inner.y and @as(f32, @floatFromInt(y)) < inner.y + inner.height;
            if (inside) continue;
            const px = surface.px(x, y);
            if (px[0] != 0 or px[1] != 0 or px[2] != 0) outside += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), outside);
}
