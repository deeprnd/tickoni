const std = @import("std");
const support = @import("mock_http_support");
const util = @import("util");

/// Force-close the listener by connecting with retries.  After 10 failed
/// attempts (500 ms total) we give up so stop() never blocks forever.
fn forceCloseListener(self: *Server) void {
    var attempt: u8 = 0;
    while (attempt < 10) : (attempt += 1) {
        if (std.Io.net.IpAddress.connect(&self.listener.socket.address, self.io, .{ .mode = .stream })) |stream| {
            stream.socket.close(self.io);
            return;
        } else |_| {
            // A refused connect means the listener is not accepting yet, or is
            // already closed; either way the next attempt (or giving up after
            // the bound) is the right response, and stop() has no caller to
            // report the cause to.
        }
        util.process.sleepNanos(50 * std.time.ns_per_ms);
    }
}

pub const Config = struct {
    model_id: []const u8 = "mock-openai-model",
    content: []const u8 = "{\"thesis_summary\":\"mock\",\"recommended_tickers\":[\"NVDA\"]}",
    finish_reason: []const u8 = "stop",
    prompt_tokens: u32 = 11,
    completion_tokens: u32 = 17,
    total_tokens: u32 = 28,
    health_body: []const u8 = "ok",
};

pub const Server = struct {
    io: std.Io,
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Io.Mutex = .init,
    last_request: ?support.RequestCapture = null,
    request_count: u32 = 0,
    config: Config,

    pub fn init(io: std.Io, config: Config) !Server {
        var address = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
        const listener = try address.listen(io, .{ .reuse_address = true });
        return Server{
            .io = io,
            .listener = listener,
            .config = config,
        };
    }

    pub fn start(self: *Server) !void {
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    pub fn stop(self: *Server) void {
        self.stop_flag.store(true, .seq_cst);
        forceCloseListener(self);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.listener.deinit(self.io);
    }

    pub fn endpointAlloc(self: *const Server, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1", .{self.listener.socket.address.getPort()});
    }

    pub fn lastRequest(self: *Server) ?support.RequestCapture {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_request;
    }

    pub fn requestCount(self: *Server) u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.request_count;
    }
};

fn serveLoop(server: *Server) void {
    while (true) {
        var stream = server.listener.accept(server.io) catch break;
        defer stream.socket.close(server.io);

        if (server.stop_flag.load(.seq_cst)) break;

        var read_buffer: [support.server_read_buffer_len]u8 = undefined;
        var write_buffer: [support.server_write_buffer_len]u8 = undefined;
        var reader = stream.reader(server.io, &read_buffer);
        var writer = stream.writer(server.io, &write_buffer);
        var http_server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http_server.receiveHead() catch continue;
        const req = support.captureRequest(&request) catch continue;
        server.mutex.lockUncancelable(server.io);
        server.last_request = req;
        server.request_count += 1;
        server.mutex.unlock(server.io);

        if (std.mem.eql(u8, req.methodSlice(), "GET") and std.mem.eql(u8, req.pathSlice(), "/health")) {
            support.respondText(&request, .ok, server.config.health_body) catch |err| std.log.err("mock respondText: {any}", .{err});
            continue;
        }

        if (std.mem.eql(u8, req.methodSlice(), "POST") and std.mem.eql(u8, req.pathSlice(), "/v1/chat/completions")) {
            sendChatCompletion(&request, server.config) catch |err| std.log.err("mock chatCompletion: {any}", .{err});
            continue;
        }

        support.respondText(&request, .not_found, "not found") catch |err| std.log.err("mock respondText: {any}", .{err});
    }
}

fn sendChatCompletion(request: *std.http.Server.Request, config: Config) !void {
    const body = try std.json.Stringify.valueAlloc(std.heap.page_allocator, .{
        .model = config.model_id,
        .choices = &.{
            .{
                .message = .{
                    .content = config.content,
                },
                .finish_reason = config.finish_reason,
            },
        },
        .usage = .{
            .prompt_tokens = config.prompt_tokens,
            .completion_tokens = config.completion_tokens,
            .total_tokens = config.total_tokens,
        },
    }, .{});
    defer std.heap.page_allocator.free(body);
    try support.respondJson(request, .ok, body);
}
