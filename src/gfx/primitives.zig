const std = @import("std");
const c = @import("../c.zig");

pub fn renderBezierArrow(
    renderer: *c.SDL_Renderer,
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
    color: c.SDL_Color,
    time_seconds: f32,
) void {
    _ = c.SDL_SetRenderDrawBlendMode(renderer, c.SDL_BLENDMODE_BLEND);

    const dy = y2 - y1;
    const dx = x2 - x1;
    const dist = @sqrt(dx * dx + dy * dy);
    if (dist < 1.0) return;

    // Control point offset: curve bows to the left of the line direction
    const cp_offset = @min(dist * 0.4, 120.0);

    // Cubic bezier control points — curve bows leftward
    const cp1x = x1 - cp_offset;
    const cp1y = y1 + dy * 0.33;
    const cp2x = x2 - cp_offset;
    const cp2y = y1 + dy * 0.67;

    const num_segments: usize = @max(20, @as(usize, @intFromFloat(dist / 4.0)));
    const flow_speed: f32 = 1.5;
    const flow_offset = time_seconds * flow_speed;

    const diffusion_layers: usize = 5;
    var layer: usize = 0;
    while (layer < diffusion_layers) : (layer += 1) {
        const layer_f: f32 = @floatFromInt(layer);
        const center: f32 = @as(f32, @floatFromInt(diffusion_layers - 1)) / 2.0;
        const layer_offset = (layer_f - center) * 0.8;
        const dist_from_center = @abs(layer_f - center);
        const layer_alpha_mult = 1.0 - (dist_from_center / (center + 1.0));

        var prev_x: f32 = x1;
        var prev_y: f32 = y1;

        for (1..num_segments + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(num_segments));
            const inv_t = 1.0 - t;

            // Cubic bezier evaluation
            const bx = inv_t * inv_t * inv_t * x1 + 3.0 * inv_t * inv_t * t * cp1x + 3.0 * inv_t * t * t * cp2x + t * t * t * x2;
            const by = inv_t * inv_t * inv_t * y1 + 3.0 * inv_t * inv_t * t * cp1y + 3.0 * inv_t * t * t * cp2y + t * t * t * y2;

            // Perpendicular offset for layer spread
            const seg_dx = bx - prev_x;
            const seg_dy = by - prev_y;
            const seg_len = @sqrt(seg_dx * seg_dx + seg_dy * seg_dy);
            const nx = if (seg_len > 0.01) -seg_dy / seg_len else 0.0;
            const ny = if (seg_len > 0.01) seg_dx / seg_len else 0.0;

            const px = bx + nx * layer_offset;
            const py = by + ny * layer_offset;

            // Shimmering alpha
            const wave = @sin((t * 8.0 - flow_offset) * std.math.pi);
            const wave2 = @sin((t * 13.0 + flow_offset * 1.3) * std.math.pi) * 0.5;
            const combined = (wave + wave2) / 1.5;
            const base_alpha: f32 = 120.0;
            const alpha_var: f32 = 60.0;
            const segment_alpha = (base_alpha + combined * alpha_var) * layer_alpha_mult * 0.6;
            const final_alpha: u8 = @intFromFloat(@max(0, @min(255.0, segment_alpha)));

            _ = c.SDL_SetRenderDrawColor(renderer, color.r, color.g, color.b, final_alpha);
            _ = c.SDL_RenderLine(renderer, prev_x + nx * layer_offset, prev_y + ny * layer_offset, px, py);

            prev_x = bx;
            prev_y = by;
        }
    }

    // Filled triangle arrowhead at the end
    const arrow_t = 1.0 - 2.0 / @as(f32, @floatFromInt(num_segments));
    const inv_at = 1.0 - arrow_t;
    const tail_x = inv_at * inv_at * inv_at * x1 + 3.0 * inv_at * inv_at * arrow_t * cp1x + 3.0 * inv_at * arrow_t * arrow_t * cp2x + arrow_t * arrow_t * arrow_t * x2;
    const tail_y = inv_at * inv_at * inv_at * y1 + 3.0 * inv_at * inv_at * arrow_t * cp1y + 3.0 * inv_at * arrow_t * arrow_t * cp2y + arrow_t * arrow_t * arrow_t * y2;

    const arrow_dx = x2 - tail_x;
    const arrow_dy = y2 - tail_y;
    const arrow_len = @sqrt(arrow_dx * arrow_dx + arrow_dy * arrow_dy);
    if (arrow_len < 0.1) return;

    const adx = arrow_dx / arrow_len;
    const ady = arrow_dy / arrow_len;
    const arrow_size: f32 = 12.0;
    const arrow_half_w: f32 = arrow_size * 0.45;

    // Animated alpha matching the line shimmer at t=1.0
    const wave = @sin((1.0 * 8.0 - flow_offset) * std.math.pi);
    const wave2 = @sin((1.0 * 13.0 + flow_offset * 1.3) * std.math.pi) * 0.5;
    const combined = (wave + wave2) / 1.5;
    const arrow_alpha: u8 = @intFromFloat(@max(0, @min(255.0, (120.0 + combined * 60.0) * 0.8)));

    const tip_x = x2;
    const tip_y = y2;
    const left_x = x2 - adx * arrow_size + ady * arrow_half_w;
    const left_y = y2 - ady * arrow_size - adx * arrow_half_w;
    const right_x = x2 - adx * arrow_size - ady * arrow_half_w;
    const right_y = y2 - ady * arrow_size + adx * arrow_half_w;

    const verts = [3]c.SDL_Vertex{
        .{ .position = .{ .x = tip_x, .y = tip_y }, .color = .{ .r = @as(f32, @floatFromInt(color.r)) / 255.0, .g = @as(f32, @floatFromInt(color.g)) / 255.0, .b = @as(f32, @floatFromInt(color.b)) / 255.0, .a = @as(f32, @floatFromInt(arrow_alpha)) / 255.0 } },
        .{ .position = .{ .x = left_x, .y = left_y }, .color = .{ .r = @as(f32, @floatFromInt(color.r)) / 255.0, .g = @as(f32, @floatFromInt(color.g)) / 255.0, .b = @as(f32, @floatFromInt(color.b)) / 255.0, .a = @as(f32, @floatFromInt(arrow_alpha)) / 255.0 } },
        .{ .position = .{ .x = right_x, .y = right_y }, .color = .{ .r = @as(f32, @floatFromInt(color.r)) / 255.0, .g = @as(f32, @floatFromInt(color.g)) / 255.0, .b = @as(f32, @floatFromInt(color.b)) / 255.0, .a = @as(f32, @floatFromInt(arrow_alpha)) / 255.0 } },
    };
    const indices = [3]c_int{ 0, 1, 2 };
    _ = c.SDL_RenderGeometry(renderer, null, &verts, 3, &indices, 3);
}
