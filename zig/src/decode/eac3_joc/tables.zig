//! Offline-converted ETSI Annex A.1 asset. An explicitly supplied build input
//! may be embedded. Hash admission ensures the decoder applies only the checked
//! coefficient version; ordinary codec support does not depend on the asset.
const std = @import("std");
const matrix = @import("matrix.zig");
const qmf = @import("reconstruction.zig");

const magic = "FAJOC\x01\x00\x00";
pub const packed_size = 4896;
pub const packed_sha256 = "328db7a2580a0278e22305591101a6efab13c1ebefcbad7c7a442049b4305794";
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const bundled: ?[]const u8 = if (@import("build_options").bundled_joc) blk: {
    @setEvalBranchQuota(250_000);
    const data = @embedFile("joc_asset");
    verify(data) catch @compileError("Invalid bundled JOC asset; use tools/pack_joc_etsi_tables.py");
    break :blk data;
} else null;

fn verify(data: []const u8) error{InvalidAnnexAsset}!void {
    if (data.len != packed_size or !std.mem.startsWith(u8, data, magic))
        return error.InvalidAnnexAsset;
    var digest: [32]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    var expected: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&expected, packed_sha256) catch unreachable;
    if (!std.mem.eql(u8, &digest, &expected)) return error.InvalidAnnexAsset;
}

pub const Asset = struct {
    coarse_full: [95][2]i16,
    fine_full: [191][2]i16,
    coarse_sparse: [95][2]i16,
    fine_sparse: [191][2]i16,
    position_5: [4][2]i16,
    position_7: [6][2]i16,
    bank: qmf.Bank,

    /// Verify and prepare before creating one or more per-track decoders.
    /// The output and borrowed views must remain stable until tracks close.
    pub fn load(self: *Asset, bytes: ?[]const u8) !void {
        const data = bytes orelse return error.MissingAnnexAsset;
        try verify(data);
        var pos: usize = magic.len;
        takeTree(data, &pos, &self.coarse_full);
        takeTree(data, &pos, &self.fine_full);
        takeTree(data, &pos, &self.coarse_sparse);
        takeTree(data, &pos, &self.fine_sparse);
        takeTree(data, &pos, &self.position_5);
        takeTree(data, &pos, &self.position_7);
        var prototype: [qmf.prototype_len]f32 = undefined;
        for (&prototype) |*value| {
            value.* = @bitCast(std.mem.readInt(u32, data[pos..][0..4], .little));
            pos += 4;
        }
        std.debug.assert(pos == data.len);
        try self.bank.prepare(&prototype);
    }

    pub fn tables(self: *const Asset) matrix.Tables {
        return .{
            .coarse_full = &self.coarse_full,
            .fine_full = &self.fine_full,
            .coarse_sparse = &self.coarse_sparse,
            .fine_sparse = &self.fine_sparse,
            .position_5 = &self.position_5,
            .position_7 = &self.position_7,
        };
    }
};

fn takeTree(bytes: []const u8, pos: *usize, tree: [][2]i16) void {
    for (tree) |*node| {
        for (node) |*branch| {
            branch.* = std.mem.readInt(i16, bytes[pos.*..][0..2], .little);
            pos.* += 2;
        }
    }
}

test "asset absence and malformed or modified coefficient sets are rejected" {
    var asset: Asset = undefined;
    try std.testing.expectError(error.MissingAnnexAsset, asset.load(null));
    try std.testing.expectError(error.InvalidAnnexAsset, asset.load(magic));
    var fake: [packed_size]u8 = @splat(0);
    @memcpy(fake[0..magic.len], magic);
    try std.testing.expectError(error.InvalidAnnexAsset, asset.load(&fake));
}
