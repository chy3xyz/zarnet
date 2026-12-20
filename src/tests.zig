test {
    _ = @import("common/memory_budget.zig");
    _ = @import("common/buffer_pool.zig");
    _ = @import("sync/striped_lock.zig");
    _ = @import("protocol/request.zig");
    _ = @import("net/recv_buffer.zig");
    _ = @import("net/sender.zig");
    _ = @import("util.zig");
    _ = @import("resp.zig");
    _ = @import("store.zig");
    _ = @import("storage/session/storage_session.zig");
    _ = @import("storage/session/store_backend.zig");
    _ = @import("api/api_types.zig");
    _ = @import("api/garnet_api.zig");
    _ = @import("specs.zig");
    _ = @import("cmd_common.zig");
    _ = @import("cmd_string.zig");
    _ = @import("cmd_hll.zig");
    _ = @import("cmd_geo.zig");
    _ = @import("cmd_zset.zig");
    _ = @import("commands.zig");
    _ = @import("server.zig");
    _ = @import("observability.zig");
}
