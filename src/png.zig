const std = @import("std");
const types = @import("types.zig");

const c = @import("c");


fn crc32(data: []const u8) u32 {
    // Use zlib's reference CRC32 (matches PNG spec)
    const result = c.crc32(
        @as(c.uLong, 0),
        @as([*c]const u8, @ptrCast(data.ptr)),
        @as(c.uInt, @intCast(data.len)),
    );
    return @intCast(result);
}

/// Simple growable byte buffer for PNG construction (avoids Zig 0.17 ArrayList API issues).
const ByteBuf = struct {
    data: []u8,
    len: usize,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, cap: usize) !ByteBuf {
        return ByteBuf{ .data = try allocator.alloc(u8, cap), .len = 0, .allocator = allocator };
    }
    fn deinit(self: *ByteBuf) void { self.allocator.free(self.data); }
    fn append(self: *ByteBuf, b: u8) !void {
        if (self.len >= self.data.len) {
            self.data = try self.allocator.realloc(self.data, self.data.len * 2);
        }
        self.data[self.len] = b;
        self.len += 1;
    }
    fn appendSlice(self: *ByteBuf, bytes: []const u8) !void {
        const end = self.len + bytes.len;
        if (end > self.data.len) {
            self.data = try self.allocator.realloc(self.data, @max(end, self.data.len * 2));
        }
        @memcpy(self.data[self.len..end], bytes);
        self.len = end;
    }
    fn writeU32BE(self: *ByteBuf, value: u32) !void {
        try self.append(@intCast((value >> 24) & 0xFF));
        try self.append(@intCast((value >> 16) & 0xFF));
        try self.append(@intCast((value >> 8) & 0xFF));
        try self.append(@intCast(value & 0xFF));
    }
    fn writeChunk(self: *ByteBuf, chunk_type: [4]u8, chunk_data: []const u8) !void {
        try self.writeU32BE(@intCast(chunk_data.len));
        const crc_start = self.len;
        try self.appendSlice(&chunk_type);
        try self.appendSlice(chunk_data);
        const crc_input = self.data[crc_start..self.len];
        try self.writeU32BE(crc32(crc_input));
    }
};

const CompressedBuf = struct { data: []u8, len: usize };

fn zlibCompress(allocator: std.mem.Allocator, input: []const u8) !CompressedBuf {
    var zstream: c.z_stream = std.mem.zeroes(c.z_stream);
    if (c.deflateInit(&zstream, c.Z_DEFAULT_COMPRESSION) != c.Z_OK) return error.PngEncodeFailed;
    defer _ = c.deflateEnd(&zstream);

    zstream.next_in = @constCast(@ptrCast(input.ptr));
    zstream.avail_in = @intCast(input.len);

    const out_size = c.deflateBound(&zstream, @intCast(input.len)) + 16;
    const out = try allocator.alloc(u8, @intCast(out_size));
    errdefer allocator.free(out);

    zstream.next_out = out.ptr;
    zstream.avail_out = @intCast(out.len);
    const ret = c.deflate(&zstream, c.Z_FINISH);
    if (ret != c.Z_STREAM_END) { allocator.free(out); return error.PngEncodeFailed; }

    // Return the FULL allocation (for correct free) + the used length
    return .{ .data = out, .len = @intCast(zstream.total_out) };
}

/// Write a PNG from an ImageBuffer (XRGB8888). Handles stride correctly.
pub fn writePng(allocator: std.mem.Allocator, writer: anytype, img: types.ImageBuffer) !void {
    var buf = try ByteBuf.init(allocator, 1024);
    defer buf.deinit();

    const signature = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    try buf.appendSlice(&signature);

    var ihdr_data: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr_data[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr_data[4..8], img.height, .big);
    ihdr_data[8] = 8;
    ihdr_data[9] = if (img.format == .ARGB8888) 6 else 2;
    ihdr_data[10] = 0;
    ihdr_data[11] = 0;
    ihdr_data[12] = 0;
    try buf.writeChunk("IHDR".*, &ihdr_data);

    const out_bpp: u8 = if (img.format == .ARGB8888) @as(u8, 4) else @as(u8, 3);
    const row_scanline_len = img.width * out_bpp + 1;
    const total_raw = row_scanline_len * img.height;

    var raw = try allocator.alloc(u8, total_raw);
    defer allocator.free(raw);

    for (0..img.height) |y_idx| {
        const dst_start = y_idx * row_scanline_len;
        raw[dst_start] = 0;
        const src_row = img.row(@intCast(y_idx));
        if (img.format == .ARGB8888) {
            for (0..img.width) |x| {
                const si = x * 4;
                const di = dst_start + 1 + x * 4;
                // ImageBuffer is Wayland BGRA byte order (B,G,R[,A]); PNG stores
                // R,G,B, so swap the red and blue bytes.
                raw[di + 0] = src_row[si + 2];
                raw[di + 1] = src_row[si + 1];
                raw[di + 2] = src_row[si + 0];
                raw[di + 3] = src_row[si + 3];
            }
        } else {
            for (0..img.width) |x| {
                const si = x * 4;
                const di = dst_start + 1 + x * 3;
                raw[di + 0] = src_row[si + 2];
                raw[di + 1] = src_row[si + 1];
                raw[di + 2] = src_row[si + 0];
            }
        }
    }

    const compressed = try zlibCompress(allocator, raw);
    defer allocator.free(compressed.data);
    try buf.writeChunk("IDAT".*, compressed.data[0..compressed.len]);
    try buf.writeChunk("IEND".*, &.{});
    try writer.writeAll(buf.data[0..buf.len]);
}

/// Load a PNG file into an ImageBuffer as XRGB8888 using libpng.
pub fn loadPng(allocator: std.mem.Allocator, filepath: []const u8) !types.ImageBuffer {
    var image: c.png_image = std.mem.zeroes(c.png_image);
    image.version = c.PNG_IMAGE_VERSION;

    const path_z = try allocator.allocSentinel(u8, filepath.len, 0);
    @memcpy(path_z, filepath);
    defer allocator.free(path_z);

    if (c.png_image_begin_read_from_file(&image, path_z.ptr) == 0) {
        return error.FileNotFound;
    }
    defer c.png_image_free(&image);

    // Request RGBA (4 bytes/pixel) so stride = width * 4 matches XRGB8888
    image.format = c.PNG_FORMAT_RGBA;

    const stride = image.width * 4;
    const size = stride * image.height;
    const data = try allocator.alloc(u8, size);
    errdefer allocator.free(data);

    if (c.png_image_finish_read(&image, null, @ptrCast(data.ptr), 0, null) == 0) {
        std.debug.print("PNG decode failed: w={d} h={d} fmt={d} err={d} msg={s}\n", .{ image.width, image.height, image.format, image.warning_or_error, image.message[0..] });
        return error.PngDecodeFailed;
    }

    // libpng PNG_FORMAT_RGBA decodes to R,G,B,A in memory; convert to the
    // BGRA (B,G,R) byte order used everywhere else in the codebase.
    const npx = image.width * image.height;
    for (0..npx) |p| {
        const i = p * 4;
        const tmp = data[i];
        data[i] = data[i + 2];
        data[i + 2] = tmp;
    }

    return types.ImageBuffer{
        .data = data,
        .width = image.width,
        .height = image.height,
        .stride = stride,
        .format = .XRGB8888,
        .owned = true,
    };
}

test "crc32 known values" {
    try std.testing.expectEqual(@as(u32, 0xA8A1AE0A), crc32("IHDR"));
    try std.testing.expectEqual(@as(u32, 0xCBF43926), crc32("123456789"));
}

test "png write roundtrip" {
    const allocator = std.testing.allocator;
    const w: u32 = 16;
    const h: u32 = 12;
    const stride = w * 4;
    const data = try allocator.alloc(u8, stride * h);
    defer allocator.free(data);

    for (0..h) |y| {
        for (0..w) |x| {
            const idx = y * stride + x * 4;
            data[idx] = @intCast(x * 16);
            data[idx + 1] = @intCast(y * 20);
            data[idx + 2] = 128;
            data[idx + 3] = 0;
        }
    }

    const img = types.ImageBuffer{ .data = data, .width = w, .height = h, .stride = stride, .format = .XRGB8888, .owned = false };

    // Write PNG to memory
    const util = @import("util.zig");
    var out_buf = try util.PngBufferWriter.init(allocator, 4096);
    defer out_buf.deinit();
    try writePng(allocator, out_buf.writer(), img);
    const png_bytes = out_buf.items();
    try std.testing.expectEqual(@as(u8, 137), png_bytes[0]);

    // Write to temp file, then read back to verify round-trip
    const tmp = "/tmp/pinshot_roundtrip_test.png";
    try util.writeFile(tmp, png_bytes);

    var loaded = try loadPng(allocator, tmp);
    defer loaded.deinit(allocator);

    try std.testing.expectEqual(w, loaded.width);
    try std.testing.expectEqual(h, loaded.height);
    try std.testing.expectEqual(stride, loaded.stride);
}