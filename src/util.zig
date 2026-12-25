const std = @import("std");
const c = @import("c");

/// Write data to a file using C stdio (works reliably across Zig versions).
pub fn writeFile(path: []const u8, data: []const u8) !void {
    const mode: [*c]const u8 = "wb";
    const file = c.fopen(@ptrCast(path.ptr), mode);
    if (file == null) return error.FileNotFound;
    defer _ = c.fclose(file);

    const written = c.fwrite(data.ptr, 1, data.len, file);
    if (written != data.len) return error.FileNotFound;
}

/// Simple in-memory PNG buffer writer using fixed buffer stream.
pub const PngBufferWriter = struct {
    buf: []u8,
    pos: usize,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !PngBufferWriter {
        return PngBufferWriter{
            .buf = try allocator.alloc(u8, capacity),
            .pos = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PngBufferWriter) void {
        self.allocator.free(self.buf);
    }

    pub fn writer(self: *PngBufferWriter) PngBufWriter {
        return .{ .parent = self };
    }

    pub fn items(self: PngBufferWriter) []u8 {
        return self.buf[0..self.pos];
    }

    pub const PngBufWriter = struct {
        parent: *PngBufferWriter,

        pub fn write(self: PngBufWriter, bytes: []const u8) !usize {
            const parent = self.parent;
            const end = parent.pos + bytes.len;
            if (end > parent.buf.len) {
                const new_cap = parent.buf.len * 2;
                parent.buf = try parent.allocator.realloc(parent.buf, new_cap);
            }
            @memcpy(parent.buf[parent.pos..][0..bytes.len], bytes);
            parent.pos += bytes.len;
            return bytes.len;
        }

        pub fn writeAll(self: PngBufWriter, bytes: []const u8) !void {
            _ = try self.write(bytes);
        }

        pub fn writeByteNTimes(self: PngBufWriter, byte: u8, n: usize) !void {
            const parent = self.parent;
            const end = parent.pos + n;
            if (end > parent.buf.len) {
                parent.buf = try parent.allocator.realloc(parent.buf, end);
            }
            @memset(parent.buf[parent.pos..][0..n], byte);
            parent.pos += n;
        }

        pub const Writer = PngBufWriter;
        pub const Error = error{OutOfMemory};
    };
};