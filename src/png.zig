const std = @import("std");
pub const Dimensions = struct { width: u32, height: u32 };
/// Checks signature and first IHDR layout/dimensions. No CRC or pixel decoding.
pub fn dimensions(bytes: []const u8) !Dimensions {
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return error.InvalidPng;
    if (bytes.len < 33) return error.TruncatedPng;
    if (std.mem.readInt(u32, bytes[8..12], .big) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    const size: Dimensions = .{ .width = std.mem.readInt(u32, bytes[16..20], .big), .height = std.mem.readInt(u32, bytes[20..24], .big) };
    if (size.width == 0 or size.height == 0 or size.width > 0x7fffffff or size.height > 0x7fffffff) return error.InvalidPng;
    return size;
}

pub const Rgb = [3]u8;
pub const Image = struct {
    size: Dimensions,
    pixels: []Rgb,

    pub fn deinit(image: Image, allocator: std.mem.Allocator) void {
        allocator.free(image.pixels);
    }
};

pub const DecodeOptions = struct {
    max_pixels: usize,
    /// Pillow's integer grayscale to RGB conversion saturates above 255.
    gray16: enum { high_byte, saturate } = .high_byte,
};

const Pass = struct { x: usize, y: usize, dx: usize, dy: usize };
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};
const sequential = [_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};

const Format = struct {
    depth: u8,
    color: u8,
    channels: usize,
    interlaced: bool,

    fn parse(header: []const u8) !Format {
        const depth = header[8];
        const color = header[9];
        const channels: usize = switch (color) {
            0, 3 => 1,
            2 => 3,
            4 => 2,
            6 => 4,
            else => return error.InvalidPng,
        };
        const valid_depth = switch (depth) {
            1, 2, 4 => color == 0 or color == 3,
            8 => true,
            16 => color != 3,
            else => false,
        };
        if (!valid_depth or header[10] != 0 or header[11] != 0 or header[12] > 1) return error.InvalidPng;
        return .{ .depth = depth, .color = color, .channels = channels, .interlaced = header[12] == 1 };
    }

    fn rgb(f: Format, row: []const u8, x: usize, palette: []const u8, options: DecodeOptions) !Rgb {
        if (f.depth < 8 or f.color == 3) {
            const bit = x * f.depth;
            const shift: u3 = @intCast(8 - f.depth - bit % 8);
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(f.depth)) - 1);
            const sample = (row[bit / 8] >> shift) & mask;
            if (f.color == 3) {
                const offset = @as(usize, sample) * 3;
                if (offset + 3 > palette.len) return error.InvalidPng;
                return palette[offset..][0..3].*;
            }
            return @splat(sample * (255 / mask));
        }
        const step: usize = f.depth / 8;
        const p = row[x * f.channels * step ..];
        if (f.color == 0 or f.color == 4) {
            if (f.color == 0 and step == 2 and options.gray16 == .saturate)
                return @splat(@intCast(@min(255, std.mem.readInt(u16, p[0..2], .big))));
            return @splat(p[0]);
        }
        return .{ p[0], p[step], p[2 * step] };
    }
};

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const da = @abs(p - a);
    const db = @abs(p - b);
    const dc = @abs(p - c);
    return if (da <= db and da <= dc) a else if (db <= dc) b else c;
}

fn unfilter(kind: u8, row: []u8, prev: []const u8, stride: usize) !void {
    if (kind == 0) return;
    if (kind > 4) return error.InvalidPng;
    for (row, 0..) |*p, i| {
        const left = if (i >= stride) row[i - stride] else 0;
        const up = prev[i];
        const corner = if (i >= stride) prev[i - stride] else 0;
        p.* +%= switch (kind) {
            1 => left,
            2 => up,
            3 => @intCast((@as(u16, left) + up) / 2),
            4 => paeth(left, up, corner),
            else => unreachable,
        };
    }
}

/// Decode the first PNG image into unpremultiplied RGB samples; discard alpha
/// and color profiles. Caller owns the image. Includes Adam7 and packed samples.
pub fn decodeRgb(allocator: std.mem.Allocator, bytes: []const u8, options: DecodeOptions) !Image {
    const size = try dimensions(bytes);
    const count = try std.math.mul(usize, size.width, size.height);
    if (count > options.max_pixels) return error.ImageTooLarge;
    const f = try Format.parse(bytes[16..29]);
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var palette: []const u8 = &.{};
    var pos: usize = 8;
    var saw_end = false;
    var ended_data = false;
    var saw_data = false;
    while (pos < bytes.len) {
        if (bytes.len - pos < 12) return error.TruncatedPng;
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        if (len > bytes.len - pos - 12) return error.TruncatedPng;
        const chunk = bytes[pos + 4 ..][0 .. 4 + @as(usize, len)];
        const kind = chunk[0..4];
        const data = chunk[4..];
        const crc = std.mem.readInt(u32, bytes[pos + 8 + len ..][0..4], .big);
        if (std.hash.Crc32.hash(chunk) != crc) return error.PngChecksumMismatch;
        const header = pos == 8;
        pos += 12 + @as(usize, len);
        if (std.mem.eql(u8, kind, "IDAT")) {
            if (ended_data or (f.color == 3 and palette.len == 0)) return error.InvalidPng;
            saw_data = true;
            try idat.appendSlice(allocator, data);
            continue;
        }
        ended_data = saw_data;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (!header) return error.InvalidPng;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (saw_data or palette.len != 0 or len == 0 or len > 768 or len % 3 != 0) return error.InvalidPng;
            palette = data;
        } else if (std.mem.eql(u8, kind, "IEND")) {
            if (len != 0 or !saw_data) return error.InvalidPng;
            saw_end = true;
            break;
        } else if (kind[0] & 0x20 == 0) return error.UnknownCriticalChunk;
    }
    if (!saw_end) return error.TruncatedPng;

    const pixels = try allocator.alloc(Rgb, count);
    errdefer allocator.free(pixels);
    const bits = f.channels * f.depth;
    const row_size = try std.math.divCeil(usize, try std.math.mul(usize, size.width, bits), 8);
    var row = try allocator.alloc(u8, row_size);
    defer allocator.free(row);
    var prev = try allocator.alloc(u8, row_size);
    defer allocator.free(prev);
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var input = std.Io.Reader.fixed(idat.items);
    var z = std.compress.flate.Decompress.init(&input, .zlib, window);
    var checksum: std.hash.Adler32 = .{};
    const passes: []const Pass = if (f.interlaced) &adam7 else &sequential;
    for (passes) |pass| {
        if (size.width <= pass.x or size.height <= pass.y) continue;
        const width = 1 + (size.width - 1 - pass.x) / pass.dx;
        const length = (width * bits + 7) / 8;
        @memset(prev[0..length], 0);
        var y = pass.y;
        while (y < size.height) : (y += pass.dy) {
            const filter = try z.reader.takeByte();
            try z.reader.readSliceAll(row[0..length]);
            checksum.update(&.{filter});
            checksum.update(row[0..length]);
            try unfilter(filter, row[0..length], prev[0..length], (bits + 7) / 8);
            for (0..width) |x| pixels[y * size.width + pass.x + x * pass.dx] = try f.rgb(row[0..length], x, palette, options);
            std.mem.swap([]u8, &prev, &row);
        }
    }
    if (try z.reader.readSliceShort(row[0..1]) != 0 or input.seek != idat.items.len) return error.InvalidPng;
    if (checksum.adler != z.container_metadata.zlib.adler) return error.PngChecksumMismatch;
    return .{ .size = size, .pixels = pixels };
}
