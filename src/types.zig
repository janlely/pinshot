const std = @import("std");

// ---- Application State Machine ----
pub const State = enum {
    Idle,
    Selecting,
    Annotating,
    ScrollingCapture,
    Done,
};

// ---- Geometry types ----
pub const Point = struct {
    x: i32,
    y: i32,
};

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn init(x: i32, y: i32, w: i32, h: i32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }

    pub fn normalized(r: Rect) Rect {
        var n = r;
        if (n.w < 0) {
            n.x += n.w;
            n.w = -n.w;
        }
        if (n.h < 0) {
            n.y += n.h;
            n.h = -n.h;
        }
        return n;
    }

    pub fn isEmpty(r: Rect) bool {
        return r.w <= 0 or r.h <= 0;
    }

    pub fn contains(r: Rect, p: Point) bool {
        return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
    }
};

// ---- Pixel format ----
pub const PixelFormat = enum {
    XRGB8888,
    ARGB8888,
};

pub fn pixelFormatBpp(_: PixelFormat) u32 {
    return 4;
}

// ---- Image buffer ----
pub const ImageBuffer = struct {
    data: []u8,
    width: u32,
    height: u32,
    stride: u32,
    format: PixelFormat,
    owned: bool,

    pub fn deinit(self: *ImageBuffer, allocator: std.mem.Allocator) void {
        if (self.owned and self.data.len > 0) {
            allocator.free(self.data);
            self.data = &.{};
            self.owned = false;
        }
    }

    // Return the row slice for a given y, accounting for stride
    pub fn row(self: ImageBuffer, y: u32) []u8 {
        const start = @as(usize, y) * @as(usize, self.stride);
        const end = start + @as(usize, self.width) * 4;
        if (end > self.data.len) return &.{};
        return self.data[start..end];
    }

    // Clone a portion of this buffer (stride-aware crop)
    pub fn crop(self: ImageBuffer, allocator: std.mem.Allocator, x: u32, y: u32, w: u32, h: u32) !ImageBuffer {
        const new_stride = w * 4;
        const new_size = new_stride * h;
        const new_data = try allocator.alloc(u8, new_size);

        for (0..h) |row_idx| {
            const src_y = y + @as(u32, @intCast(row_idx));
            const src_start = src_y * self.stride + x * 4;
            const dst_start = row_idx * new_stride;
            @memcpy(new_data[dst_start..][0..new_stride], self.data[src_start..][0..new_stride]);
        }

        return ImageBuffer{
            .data = new_data,
            .width = w,
            .height = h,
            .stride = new_stride,
            .format = self.format,
            .owned = true,
        };
    }
};

// ---- Annotation types ----
pub const AnnotationKind = enum {
    Pencil,
    Rectangle,
    Ellipse,
    Arrow,
    Line,
    Text,
};

pub const Annotation = struct {
    kind: AnnotationKind,
    points: std.ArrayList(Point),
    color: [4]u8, // RGBA
    width: f64,
    text: ?[]u8,

    pub fn deinit(self: *Annotation, allocator: std.mem.Allocator) void {
        self.points.deinit();
        if (self.text) |t| allocator.free(t);
    }
};

// ---- Stitch options ----
/// Mirrors image-cat/stitch_experiment.py's StitchConfig.
pub const StitchOptions = struct {
    min_overlap_ratio: f32 = 0.25,
    max_overlap_ratio: f32 = 0.98,
    search_radius_px: u32 = 96,
    diff_thresh: u8 = 5,
    grad_thresh: u8 = 18,
    fg_weight: f32 = 5.0,
    bg_weight: f32 = 0.2,
    min_confidence: f32 = 0.35,
    max_score_warn: f64 = 22.0,
    top_crop: u32 = 0, // top_exclude_px
    bottom_crop: u32 = 0, // bottom_exclude_px
};

pub const StitchStatus = enum { Matched, LowConfidence, FallbackConcat };

pub const OverlapResult = struct {
    overlap: u32,
    coarse_overlap: u32,
    score: f64,
    second_score: f64,
    margin_ratio: f64,
    status: StitchStatus,
    /// true when status == .Matched (kept for the overlay's "low overlap" hint)
    confident: bool,
};

// ---- Error types ----
pub const PinshotError = error{
    WaylandConnectionFailed,
    NoCompositor,
    NoShm,
    NoXdgWmBase,
    OutputNotFound,
    CaptureFailed,
    PortalCaptureFailed,
    BufferCopyFailed,
    PngEncodeFailed,
    ClipboardFailed,
    StitchNoOverlap,
    StitchEmptyInput,
    FileNotFound,
    OutOfMemory,
};
