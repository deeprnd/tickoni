//! The `tiles` module: the Zig halves the app and the test harnesses reach.
//!
//! The spine tiles themselves are the stem tiles in
//! `src/tickoni/c_abi/shim/tk_*_stem.c`. This module holds what Zig owns
//! around them: the agent and replay decisions the C tiles call back into,
//! tkdisp's request template and its file, and the synthetic payment stream
//! harnesses publish.
const synthetic_payments = @import("synthetic_payments.zig");

pub const model_request_source = @import("model_request_source.zig");
/// tkdisp's `tkdisp.template` file (decision O2).
pub const dispatch_template = @import("dispatch_template.zig");
/// Zig-owned agent decisions and the C hook table that applies them.
pub const agent_decision = @import("agent_decision");
/// Zig-owned replay verdict and the C hook table tkrepl applies it through.
pub const replay_decision = @import("replay_decision");

pub const DuplicateConfig = synthetic_payments.DuplicateConfig;
pub const PaymentPipelineConfig = synthetic_payments.PaymentPipelineConfig;
pub const RawPayment = synthetic_payments.RawPayment;
pub const syntheticPayment = synthetic_payments.syntheticPayment;
pub const stableEventHash = synthetic_payments.stableEventHash;

test {
    _ = synthetic_payments;
    _ = model_request_source;
    _ = dispatch_template;
}
