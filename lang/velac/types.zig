//! Type table and struct metadata.
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = util.Allocator;
pub const TypeId = u32;

pub const TypeKind = enum { void_, bool_, int_, ptr, array, struct_, null_ };

pub const Type = struct {
    kind: TypeKind,
    bits: u16 = 0,
    signed: bool = false,
    elem: TypeId = 0,
    len: u64 = 0,
    sid: u32 = 0,
    size: u64 = 0,
    algn: u64 = 1,
    complete: bool = true,
};

pub const Field = struct {
    name: []const u8,
    ty: TypeId,
    offset: u64,
};

pub const StructInfo = struct {
    name: []const u8,
    fields: []Field = &.{},
};

pub const TypeTable = struct {
    alloc: Allocator,
    list: std.ArrayList(Type) = .empty,
    structs: std.ArrayList(StructInfo) = .empty,
    by_name: std.StringHashMap(TypeId),

    // Primitive type IDs (fixed order).
    t_void: TypeId = 0,
    t_bool: TypeId = 0,
    t_i8: TypeId = 0,
    t_i16: TypeId = 0,
    t_i32: TypeId = 0,
    t_i64: TypeId = 0,
    t_u8: TypeId = 0,
    t_u16: TypeId = 0,
    t_u32: TypeId = 0,
    t_u64: TypeId = 0,
    t_null: TypeId = 0,

    pub fn init(alloc: Allocator) util.Error!TypeTable {
        var tt = TypeTable{ .alloc = alloc, .by_name = std.StringHashMap(TypeId).init(alloc) };
        tt.t_void = try tt.addPrim(.void_, 0, false);
        tt.t_bool = try tt.addPrim(.bool_, 8, false);
        tt.t_i8 = try tt.addPrim(.int_, 8, true);
        tt.t_i16 = try tt.addPrim(.int_, 16, true);
        tt.t_i32 = try tt.addPrim(.int_, 32, true);
        tt.t_i64 = try tt.addPrim(.int_, 64, true);
        tt.t_u8 = try tt.addPrim(.int_, 8, false);
        tt.t_u16 = try tt.addPrim(.int_, 16, false);
        tt.t_u32 = try tt.addPrim(.int_, 32, false);
        tt.t_u64 = try tt.addPrim(.int_, 64, false);
        tt.t_null = try tt.addPrim(.null_, 0, false);
        return tt;
    }

    fn addPrim(self: *TypeTable, kind: TypeKind, bits: u16, signed: bool) util.Error!TypeId {
        const id: TypeId = @intCast(self.list.items.len);
        const size: u64 = if (kind == .void_) 0 else if (kind == .bool_) 1 else bits / 8;
        try self.list.append(self.alloc, .{
            .kind = kind,
            .bits = bits,
            .signed = signed,
            .size = size,
            .algn = @max(@as(u64, 1), size),
        });
        return id;
    }

    pub fn get(self: *const TypeTable, id: TypeId) Type {
        return self.list.items[id];
    }

    pub fn isInt(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .int_;
    }
    pub fn isBool(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .bool_;
    }
    pub fn isPtr(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .ptr;
    }
    pub fn isArray(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .array;
    }
    pub fn isStruct(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .struct_;
    }
    pub fn isVoid(self: *const TypeTable, id: TypeId) bool {
        return self.list.items[id].kind == .void_;
    }
    pub fn isScalar(self: *const TypeTable, id: TypeId) bool {
        return switch (self.list.items[id].kind) {
            .bool_, .int_, .ptr => true,
            else => false,
        };
    }
    pub fn isAggregate(self: *const TypeTable, id: TypeId) bool {
        return switch (self.list.items[id].kind) {
            .array, .struct_ => true,
            else => false,
        };
    }

    pub fn intType(self: *TypeTable, bits: u16, signed: bool) TypeId {
        return switch (bits) {
            8 => if (signed) self.t_i8 else self.t_u8,
            16 => if (signed) self.t_i16 else self.t_u16,
            32 => if (signed) self.t_i32 else self.t_u32,
            else => if (signed) self.t_i64 else self.t_u64,
        };
    }

    pub fn internPtr(self: *TypeTable, elem: TypeId) util.Error!TypeId {
        for (self.list.items, 0..) |t, i| {
            if (t.kind == .ptr and t.elem == elem) return @intCast(i);
        }
        const id: TypeId = @intCast(self.list.items.len);
        self.list.append(self.alloc, .{
            .kind = .ptr,
            .elem = elem,
            .size = 8,
            .algn = 8,
            .bits = 64,
            .signed = false,
        }) catch return error.OutOfMemory;
        return id;
    }

    pub fn internArray(self: *TypeTable, elem: TypeId, len: u64) util.Error!?TypeId {
        const et = self.list.items[elem];
        if (!et.complete or et.size == 0) return null;
        // Overflow and sanity checks (1 GiB object cap).
        const max_len = (1 << 30) / et.size;
        if (len == 0 or len > max_len) return null;
        for (self.list.items, 0..) |t, i| {
            if (t.kind == .array and t.elem == elem and t.len == len) return @intCast(i);
        }
        const id: TypeId = @intCast(self.list.items.len);
        const size = et.size * len;
        self.list.append(self.alloc, .{
            .kind = .array,
            .elem = elem,
            .len = len,
            .size = size,
            .algn = et.algn,
        }) catch return error.OutOfMemory;
        return id;
    }

    pub fn newStruct(self: *TypeTable, name: []const u8) util.Error!TypeId {
        if (self.by_name.contains(name)) return error.CompileFailed;
        const sid: u32 = @intCast(self.structs.items.len);
        self.structs.append(self.alloc, .{ .name = name }) catch return error.OutOfMemory;
        const id: TypeId = @intCast(self.list.items.len);
        self.list.append(self.alloc, .{
            .kind = .struct_,
            .sid = sid,
            .complete = false,
            .size = 0,
            .algn = 1,
        }) catch return error.OutOfMemory;
        self.by_name.put(name, id) catch return error.OutOfMemory;
        return id;
    }

    pub fn fields(self: *const TypeTable, struct_ty: TypeId) []const Field {
        return self.structs.items[self.list.items[struct_ty].sid].fields;
    }

    pub fn findField(self: *const TypeTable, struct_ty: TypeId, name: []const u8) ?Field {
        for (self.fields(struct_ty)) |f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }
};

pub fn typeName(tt: *const TypeTable, id: TypeId, buf: []u8) []const u8 {
    const t = tt.get(id);
    if (buf.len == 0) return "?";
    switch (t.kind) {
        .void_ => return "void",
        .bool_ => return "bool",
        .int_ => {
            if (t.bits == 8) return if (t.signed) "i8" else "u8";
            if (t.bits == 16) return if (t.signed) "i16" else "u16";
            if (t.bits == 32) return if (t.signed) "i32" else "u32";
            return if (t.signed) "i64" else "u64";
        },
        .ptr => return "pointer",
        .array => return "array",
        .struct_ => return tt.structs.items[t.sid].name,
        .null_ => return "null",
    }
}
