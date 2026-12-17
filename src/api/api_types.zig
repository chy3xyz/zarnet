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
    /// Integer operation exceeded the i64 range (distinct from invalid_value).
    overflow,
    /// Destination key already exists for a create-only operation such as
    /// RENAMENX or COPY without REPLACE.
    already_exists,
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
/// When overwrite is false an existing non-string value yields .wrong_type;
/// when true (Redis SET/SETEX semantics) any existing value is replaced.
pub const StringUpsert = struct {
    value: []const u8,
    expire_at_ms: ?i64 = null,
    overwrite: bool = false,
};

/// Type and expiration metadata for any live key (used by TTL/EXPIRE/PERSIST
/// and SET KEEPTTL without requiring the value to be a string).
pub const KeyInfo = struct {
    value_type: ValueType = .none,
    expire_at_ms: ?i64 = null,
};

/// Borrowed list of keys returned by key enumeration. The key slices point
/// into storage and stay valid only while the caller still holds the shard
/// locks covering the enumerated keys; the outer slice is allocated with the
/// allocator passed to the API call and must be freed by the caller.
pub const KeysOutput = struct {
    keys: [][]const u8 = &.{},
};
