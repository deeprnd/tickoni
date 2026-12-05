/// Runtime-owned link contracts and shared-memory link role implementations.
/// This module owns link descriptors, workspace names, handle PODs, the link
/// factory, and the Producer an external source (outside the tile graph)
/// publishes into a link with. Tiles consume through fd_stem.
const types = @import("link/types.zig");
const handles = @import("link/handles.zig");
const factory = @import("link/factory.zig");
const producer = @import("link/producer.zig");

pub const WorkspaceName = types.WorkspaceName;
pub const LinkReliability = types.LinkReliability;
pub const Channel = types.Channel;
pub const external_src = types.external_src;

pub const LinkHandles = handles.LinkHandles;
pub const Producer = producer.Producer;

pub const create = factory.create;
