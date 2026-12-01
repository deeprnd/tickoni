//! The `tiles` module: the Zig halves the app and the test harnesses reach.
//!
//! The spine tiles themselves are the stem tiles in
//! `src/tickoni/c_abi/shim/tk_*_stem.c`. This module holds what Zig owns
//! around them: the agent and replay decisions the C tiles call back into,
//! tkdisp's request template and its file, and the synthetic order-intent
//! stream harnesses publish.
const synthetic_orders = @import("synthetic_orders.zig");

pub const model_request_source = @import("model_request_source.zig");
/// tkdisp's `tkdisp.template` file (decision O2).
pub const dispatch_template = @import("dispatch_template.zig");
/// Zig-owned agent decisions and the C hook table that applies them.
pub const agent_decision = @import("agent_decision");
/// Zig-owned replay verdict and the C hook table tkrepl applies it through.
pub const replay_decision = @import("replay_decision");
/// The tkport stub's portfolio answers and the C hook table tkport applies them through.
pub const portfolio_stub = @import("portfolio_stub");

pub const DuplicateConfig = synthetic_orders.DuplicateConfig;
pub const OrderStreamConfig = synthetic_orders.OrderStreamConfig;
pub const RawOrderIntent = synthetic_orders.RawOrderIntent;
pub const syntheticOrderIntent = synthetic_orders.syntheticOrderIntent;
pub const stableEventHash = synthetic_orders.stableEventHash;
pub const synthetic_order_account_id = synthetic_orders.account_id;

test {
    _ = synthetic_orders;
    _ = model_request_source;
    _ = dispatch_template;
}
