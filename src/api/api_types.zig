//! Value types shared between GarnetApi callers and storage backends.

/// Outcome of a storage mutation or lookup. Commands translate these into
/// protocol replies; backends never write RESP directly.
pub const Status = enum {
    found,
    not_found,
    created,
    updated,
    deleted,
    wrong_type,
    invalid_value,
};

/// Narrow error set for storage API operations. Allocation failure is the
/// only recoverable error; semantic outcomes use Status.
pub const ApiError = error{OutOfMemory};

pub const ValueType = enum {
    none,
    string,
    list,
    set,
    hash,
    zset,

    pub fn name(self: ValueType) []const u8 {
        return switch (self) {
            .none => "none",
            .string => "string",
            .list => "list",
            .set => "set",
            .hash => "hash",
            .zset => "zset",
        };
    }
};

/// Borrowed view of a string value returned by a backend. The value slice
/// points into storage and is only valid while the caller still holds the
/// shard lock protecting the key it came from.
pub const StringOutput = struct {
    value: []const u8 = "",
    expire_at_ms: ?i64 = null,
};

/// Input for upserting a string value. The backend copies the bytes.
pub const StringUpsert = struct {
    value: []const u8,
    expire_at_ms: ?i64 = null,
};
