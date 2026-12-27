//! Blocking queue implementation aimed primarily for message passing
//! between threads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const compat_thread = @import("../lib/compat/thread.zig");

/// Returns a blocking queue implementation for type T.
///
/// This is tailor made for ghostty usage so it isn't meant to be maximally
/// generic, but I'm happy to make it more generic over time. Traits of this
/// queue that are specific to our usage:
///
///   - Fixed size. We expect our queue to quickly drain and also not be
///     too large so we prefer a fixed size queue for now.
///   - No blocking pop. We use an external event loop mechanism such as
///     eventfd to notify our waiter that there is no data available so
///     we don't need to implement a blocking pop.
///   - Drain function. Most queues usually pop one at a time. We have
///     a mechanism for draining since on every IO loop our TTY drains
///     the full queue so we can get rid of the overhead of a ton of
///     locks and bounds checking and do a one-time drain.
///
/// One key usage pattern is that our blocking queues are single producer
/// single consumer (SPSC). This should let us do some interesting optimizations
/// in the future. At the time of writing this, the blocking queue implementation
/// is purposely naive to build something quickly, but we should benchmark
/// and make this more optimized as necessary.
pub fn BlockingQueue(
    comptime T: type,
    comptime capacity: usize,
) type {
    return struct {
        const Self = @This();

        // The type we use for queue size types. We can optimize this
        // in the future to be the correct bit-size for our preallocated
        // size for this queue.
        pub const Size = u32;

        // The bounds of this queue. We recast this to Size so we can do math.
        const bounds: Size = @intCast(capacity);

        /// Specifies the timeout for an operation.
        pub const Timeout = union(enum) {
            /// Fail instantly (non-blocking).
            instant: void,

            /// Run forever or until interrupted
            forever: void,

            /// Nanoseconds
            ns: u64,
        };

        /// Our data. The values are undefined until they are written.
        data: [bounds]T = undefined,

        /// The next location to write (next empty loc) and next location
        /// to read (next non-empty loc). The number of written elements.
        write: Size = 0,
        read: Size = 0,
        len: Size = 0,

        /// The big mutex that must be held to read/write.
        mutex: std.Io.Mutex = .init,

        /// A CV for being notified when the queue is no longer full. This is
        /// used for writing. Note we DON'T have a CV for waiting on the
        /// queue not being EMPTY because we use external notifiers for that.
        cond_not_full: std.Io.Condition = .init,
        not_full_waiters: usize = 0,

        /// Latched by a `pushWake` that spends its whole budget without
        /// landing, cleared by the next push that lands. It is advisory:
        /// a stale read costs one budget or one message, never
        /// correctness, so it is deliberately not under the mutex.
        wedged: std.atomic.Value(bool) = .init(false),

        /// The thread that drains this queue, once its owner has said so.
        /// A producer pushing from this thread is waiting on itself: the
        /// queue drains only after the call returns. Null until the owner
        /// sets it, which is `App.init` for the app mailbox: BEFORE any
        /// producer can reach the queue, not on the first pop, because a
        /// surface restored at startup writes into a queue no tick has
        /// drained yet, and that is exactly the push this exists for.
        /// Advisory like `wedged`: read without the mutex, and a stale
        /// read only picks the other budget for one push.
        ///
        /// Zero until the owner sets it, not an optional: an atomic cannot
        /// hold a non-pointer optional. The three desktop platforms start
        /// their thread ids at 1 (Windows `GetCurrentThreadId`, Linux
        /// `gettid`, macOS `pthread_threadid_np`), so there 0 is free to
        /// mean "not set". `App.init` sets it on every runtime, single-
        /// threaded ones included; on a runtime whose main thread id
        /// reads 0 (WASI's does) the store records 0, `consumerThread`
        /// reads that back as null, and every push takes the background
        /// pair: the safe default, and on one thread nothing waits on it.
        /// `consumerThread` is the typed read.
        consumer_thread: std.atomic.Value(std.Thread.Id) = .init(0),

        /// Record the thread that drains this queue. Called once by its
        /// owner, before producers reach it.
        pub fn setConsumerThread(self: *Self, id: std.Thread.Id) void {
            self.consumer_thread.store(id, .release);
        }

        /// The thread that drains this queue, or null until its owner has
        /// said which one.
        pub fn consumerThread(self: *const Self) ?std.Thread.Id {
            const id = self.consumer_thread.load(.acquire);
            return if (id == 0) null else id;
        }

        /// Allocate the blocking queue on the heap.
        pub fn create(alloc: Allocator) Allocator.Error!*Self {
            const ptr = try alloc.create(Self);
            errdefer alloc.destroy(ptr);

            ptr.* = .{
                .data = undefined,
                .len = 0,
                .write = 0,
                .read = 0,
                .mutex = .init,
                .cond_not_full = .init,
                .not_full_waiters = 0,
                .wedged = .init(false),
                .consumer_thread = .init(0),
            };

            return ptr;
        }

        /// Free all the resources for this queue. This should only be
        /// called once all producers and consumers have quit.
        pub fn destroy(self: *Self, alloc: Allocator) void {
            self.* = undefined;
            alloc.destroy(self);
        }

        /// How long one `pushWake` attempt waits for a slot before the
        /// consumer's wake is re-issued, and how many of those windows a
        /// producer spends before it treats the consumer as gone. Roughly
        /// a minute. This is the budget for a producer that is never the
        /// UI thread, where the cost of the wait is a stalled background
        /// job.
        pub const wake_retry_timeout_ns: u64 = 250 * std.time.ns_per_ms;
        pub const wake_retry_attempts: usize = 240;

        /// The same pair for a queue whose producer can be the UI thread,
        /// where the cost of the wait is a frozen window. The shorter
        /// window also re-issues the consumer's wake five times as often,
        /// and that re-issue is what recovers a lost notify.
        ///
        /// This bounds ONE push, not the stall. A UI thread feeding a
        /// wedged consumer -- mouse reporting, autorepeat, typing in the
        /// search box -- makes one of these calls per event, so on its
        /// own the pair buys a window that freezes two seconds per event
        /// indefinitely while pumping often enough that Windows never
        /// paints it "Not Responding" and never offers the kill. That is
        /// worse than the minute it replaced, not better. The `wedged`
        /// latch in `pushWake` is what turns it into a bound on the
        /// stall: the budget is spent once per wedge, and every push
        /// after it fails fast until the consumer drains again.
        pub const wake_retry_timeout_ns_ui: u64 = 50 * std.time.ns_per_ms;
        pub const wake_retry_attempts_ui: usize = 40;

        /// What a `pushWake` does when the queue is already latched
        /// `wedged`, i.e. an earlier push already spent a whole budget
        /// against this consumer and lost it.
        pub const Wedge = enum {
            /// Try once, without waiting, and give up. For a producer
            /// that will be back with another message immediately: the
            /// budget is then spent once for the whole stall rather than
            /// once per event, and the thread stays responsive.
            fail_fast,

            /// Spend the full budget anyway. For the rare message whose
            /// loss costs more than the wait. The budget itself is still
            /// the caller's: a producer on the drainer's own thread spends
            /// the UI pair here, not the background one.
            persist,
        };

        /// Push a value to the queue. This returns the total size of the
        /// queue (unread items) after the push, so a queued value always
        /// returns at least one.
        ///
        /// A return of zero means the value was NOT queued and the caller
        /// still owns it: a value that owns memory must be released on
        /// that path. Only `.instant` and `.ns` can return zero.
        /// `.forever` waits until a slot is genuinely free, so it never
        /// returns zero -- and never returns at all while the consumer is
        /// not draining. Producers of a queue that is drained only when
        /// its consumer is woken should use `pushWake` instead, because a
        /// `.forever` wait there withholds the wake it waits on.
        pub fn push(self: *Self, io: std.Io, value: T, timeout: Timeout) Size {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            // The
            if (self.full()) {
                switch (timeout) {
                    // If we're not waiting, then we failed to write.
                    .instant => return 0,

                    .forever => {
                        self.not_full_waiters += 1;
                        defer self.not_full_waiters -= 1;

                        // Being woken doesn't mean there is a slot for
                        // us: we have multiple producers, so another one
                        // can take the freed slot before we reacquire
                        // the mutex. Wait again instead of dropping the
                        // value, which callers have no way to notice.
                        while (self.full()) {
                            self.cond_not_full.waitUncancelable(io, &self.mutex);
                        }
                    },

                    .ns => |ns| {
                        self.not_full_waiters += 1;
                        defer self.not_full_waiters -= 1;

                        // Same as above, except we resolve the timeout to
                        // an absolute deadline first so that waiting
                        // again can't extend the caller's timeout.
                        const relative: std.Io.Timeout = .{ .duration = .{
                            .raw = .fromNanoseconds(ns),
                            .clock = .awake,
                        } };
                        const deadline = relative.toDeadline(io);

                        while (self.full()) {
                            compat_thread.waitTimeout(
                                &self.cond_not_full,
                                io,
                                &self.mutex,
                                deadline,
                            ) catch return 0;
                        }
                    },
                }
            }

            // Add our data and update our accounting
            self.data[self.write] = value;
            self.write += 1;
            if (self.write >= bounds) self.write -= bounds;
            self.len += 1;

            return self.len;
        }

        /// Push a value, re-issuing the consumer's wake between bounded
        /// attempts instead of parking on the not-full condition.
        ///
        /// Our mailboxes are drained by a thread that only runs when it
        /// is woken, so a producer that waits inside the queue is waiting
        /// for a drain its own wake has to start, and on the IOCP backend
        /// that wake can be lost outright (#1036). `wakeFn` is therefore
        /// called after every window that did not land the value, which
        /// is what makes the wait recoverable.
        ///
        /// A zero return means the value was not queued and THE CALLER
        /// STILL OWNS IT: anything holding memory must be released on
        /// that path. There is deliberately no budget that never gives
        /// up. Every mailbox in this tree can release a refused message,
        /// and a producer that waits without a limit takes its own thread
        /// out of service for as long as the consumer is wedged -- which
        /// is how two mailboxes deadlock each other rather than one of
        /// them losing a message.
        ///
        /// The budget bounds one call. It does not bound the stall the
        /// producer sees, because nothing stops that producer arriving
        /// with the next message the moment this one gives up. So a lost
        /// budget latches `wedged`, and a `.fail_fast` caller then skips
        /// the wait until a push lands and clears the latch. The wake is
        /// still re-issued on that path, so the consumer can still
        /// recover; what is given up is only the waiting, which the
        /// previous full budget already proved was not being repaid.
        ///
        /// The cost, stated plainly: after one lost budget, a message
        /// that would have landed in the next budget's second window is
        /// dropped instead. A consumer that frees a slot within a budget
        /// never latches, so the trade only applies to one that has
        /// already failed to free a single slot across the whole of one
        /// -- for the UI pair, 40 windows of 50ms with a wake re-issued
        /// after each.
        ///
        /// `abort`, when non-null, is the producer's own teardown flag:
        /// written once, `.release`, by the thread that is about to be
        /// joined out of existence, and read here `.acquire` before every
        /// attempt. It exists for the producer whose consumer joins it
        /// back -- on Windows the process wait thread is joined by
        /// `Exec.threadExit`, which the UI thread joins through
        /// `Surface.deinit`, so a budget this function spends there is a
        /// budget the UI thread spends with it. A null abort is the
        /// ordinary producer with no one joining it.
        ///
        /// Mutation-testing note: `wakeFn` is a comptime function
        /// parameter, so `_ = wakeFn;` does not compile ("pointless
        /// discard of function parameter"). Neutralise the call instead,
        /// e.g. `if (attempts > 1_000_000) wakeFn(ctx);`. The abort check
        /// has no such guard; the tests below fail on a neutralised
        /// check by wake count and by the latch, and hang on nothing.
        pub fn pushWake(
            self: *Self,
            io: std.Io,
            value: T,
            ctx: anytype,
            comptime wakeFn: fn (@TypeOf(ctx)) void,
            timeout_ns: u64,
            max_attempts: usize,
            wedge: Wedge,
            abort: ?*const std.atomic.Value(bool),
        ) Size {
            if (wedge == .fail_fast and self.wedged.load(.acquire)) {
                const result = self.push(io, value, .{ .instant = {} });
                if (result > 0) {
                    self.wedged.store(false, .release);
                    return result;
                }

                // Still wake. A lost notify is exactly the failure this
                // function exists for, and withholding the wake here
                // would make the latch self-sustaining.
                wakeFn(ctx);
                return 0;
            }

            var attempts: usize = 0;
            while (true) {
                // The producer's own teardown. Checked before every
                // attempt, the first included, so a flag that was already
                // set when this call started costs nothing at all, and a
                // flag raised mid-budget costs at most the attempt window
                // in flight -- never the rest of the budget. The aborting
                // producer still wakes the consumer once, for the same
                // reason the latched fail-fast path above does.
                //
                // An abort is a decision by the producer, not a fault in
                // the consumer: it neither sets nor clears the wedge
                // latch, so streaming pushes are not failed fast against
                // a consumer that was never wedged.
                if (abort) |a| {
                    if (a.load(.acquire)) {
                        wakeFn(ctx);
                        return 0;
                    }
                }

                const result = self.push(io, value, .{ .ns = timeout_ns });
                if (result > 0) {
                    // Load before storing: this is every push's path and
                    // the latch is clear on all but the recovering one.
                    if (self.wedged.load(.monotonic)) {
                        self.wedged.store(false, .release);
                    }
                    return result;
                }

                wakeFn(ctx);

                attempts += 1;
                if (attempts >= max_attempts) {
                    self.wedged.store(true, .release);
                    return 0;
                }
            }
        }

        /// Pop a value from the queue without blocking.
        pub fn pop(self: *Self, io: std.Io) ?T {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            // If we're empty we have nothing
            if (self.len == 0) return null;

            // Get the index we're going to read data from and do some
            // accounting. We don't copy the value here to avoid copying twice.
            const n = self.read;
            self.read += 1;
            if (self.read >= bounds) self.read -= bounds;
            self.len -= 1;

            // If we have consumers waiting on a full queue, notify.
            if (self.not_full_waiters > 0) self.cond_not_full.signal(io);

            return self.data[n];
        }

        /// Pop all values from the queue. This will hold the big mutex
        /// until `deinit` is called on the return value. This is used if
        /// you know you're going to "pop" and utilize all the values
        /// quickly to avoid many locks, bounds checks, and cv signals.
        pub fn drain(self: *Self, io: std.Io) DrainIterator {
            self.mutex.lockUncancelable(io);
            return .{ .queue = self };
        }

        pub const DrainIterator = struct {
            queue: *Self,

            pub fn next(self: *DrainIterator) ?T {
                if (self.queue.len == 0) return null;

                // Read and account
                const n = self.queue.read;
                self.queue.read += 1;
                if (self.queue.read >= bounds) self.queue.read -= bounds;
                self.queue.len -= 1;

                return self.queue.data[n];
            }

            pub fn deinit(self: *DrainIterator, io: std.Io) void {
                // If we have consumers waiting on a full queue, notify.
                if (self.queue.not_full_waiters > 0) self.queue.cond_not_full.signal(io);

                // Unlock
                self.queue.mutex.unlock(io);
            }
        };

        /// Returns true if the queue is full. This is not public because
        /// it requires the lock to be held.
        inline fn full(self: *Self) bool {
            return self.len == bounds;
        }
    };
}

test "basic push and pop" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 4);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Should have no values
    try testing.expect(q.pop(io) == null);

    // Push until we're full
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 2), q.push(io, 2, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 3), q.push(io, 3, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 4), q.push(io, 4, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 5, .{ .instant = {} }));

    // Pop!
    try testing.expect(q.pop(io).? == 1);
    try testing.expect(q.pop(io).? == 2);
    try testing.expect(q.pop(io).? == 3);
    try testing.expect(q.pop(io).? == 4);
    try testing.expect(q.pop(io) == null);

    // Drain does nothing
    var it = q.drain(io);
    try testing.expect(it.next() == null);
    it.deinit(io);

    // Verify we can still push
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
}

test "BlockingQueue consumerThread is null until set and reads back the drainer" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const Q = BlockingQueue(u64, 4);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Nobody has said who drains: no thread, not thread 0.
    try testing.expect(q.consumerThread() == null);

    // The owner says: read back exactly that thread. Its own id, not a
    // magic number: a Thread.Id is platform-typed and 0 is the sentinel.
    const me = std.Thread.getCurrentId();
    q.setConsumerThread(me);
    try testing.expectEqual(@as(?std.Thread.Id, me), q.consumerThread());

    // 0 is the sentinel for "not set", not a thread: a queue told 0 is a
    // queue with no drainer, and every producer on it is a background one.
    q.setConsumerThread(0);
    try testing.expect(q.consumerThread() == null);
}

test "timed push" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Push
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 2, .{ .instant = {} }));

    // Timed push should fail
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 2, .{ .ns = 1000 }));
}

test "BlockingQueue push forever retries when woken with no free slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Fill the queue so the pusher below has to wait for a slot.
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    const Pusher = struct {
        q: *Q,
        result: Q.Size = 0,

        fn run(self: *@This(), thread_io: std.Io) void {
            self.result = self.q.push(thread_io, 2, .{ .forever = {} });
        }
    };

    var pusher: Pusher = .{ .q = q };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{ &pusher, io });

    // Wait until the pusher is parked on the condition. A pusher against
    // a full queue parks in microseconds; the deadline only bounds a
    // regression that stops it parking at all (a drop, or a push that
    // returns instead of waiting). Past it the test proceeds and the
    // still-parked assertion below names what never happened, instead of
    // the suite hanging here with no verdict.
    const parked_from: std.Io.Timestamp = .now(io, .awake);
    while (true) {
        q.mutex.lockUncancelable(io);
        const parked = q.not_full_waiters > 0;
        q.mutex.unlock(io);
        if (parked) break;
        if (parked_from.durationTo(.now(io, .awake)).toMilliseconds() > 10 * std.time.ms_per_s) break;
        std.Thread.yield() catch {};
    }

    // Wake the pusher while the queue is still full. This is what a
    // second producer taking the slot first looks like from the woken
    // pusher's side: there is nothing for it, so it has to keep waiting
    // instead of dropping the value.
    for (0..1000) |_| {
        q.cond_not_full.broadcast(io);
        std.Thread.yield() catch {};
    }

    q.mutex.lockUncancelable(io);
    const still_parked = q.not_full_waiters > 0;
    q.mutex.unlock(io);

    // Free a slot so the pusher can finish either way, then join before
    // asserting so a failure doesn't leave the thread behind.
    try testing.expect(q.pop(io).? == 1);
    thread.join();

    try testing.expect(still_parked);
    try testing.expectEqual(@as(Q.Size, 1), pusher.result);
    try testing.expect(q.pop(io).? == 2);
}

test "BlockingQueue pushWake wakes the consumer on every window it loses" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Fill the queue and never drain it. That is what a consumer asleep
    // on a lost wake looks like from a producer's side.
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    var woken: usize = 0;
    const result = q.pushWake(
        io,
        2,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    );

    // The invariant: a producer that cannot land its value must have
    // woken the consumer anyway, once per window, because that wake is
    // the only thing that frees the slot it is waiting for.
    try testing.expectEqual(@as(usize, 3), woken);

    // It gave up rather than parking, and took nothing with it.
    try testing.expectEqual(@as(Q.Size, 0), result);
    try testing.expect(q.pop(io).? == 1);
}

test "BlockingQueue pushWake lands once a wake frees a slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // A consumer that drains only when it is woken.
    const Consumer = struct {
        q: *Q,
        io: std.Io,
        woken: usize = 0,

        fn wake(self: *@This()) void {
            self.woken += 1;
            _ = self.q.pop(self.io);
        }
    };

    var consumer: Consumer = .{ .q = q, .io = io };
    const result = q.pushWake(
        io,
        2,
        &consumer,
        Consumer.wake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    );

    try testing.expectEqual(@as(Q.Size, 1), result);
    try testing.expectEqual(@as(usize, 1), consumer.woken);
    try testing.expect(q.pop(io).? == 2);
}

test "BlockingQueue pushWake stops spending the budget once it has lost one" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Fill the queue and never drain it. This is a wedged consumer.
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // The first push pays the full budget: three windows, three wakes.
    var woken: usize = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        2,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));
    try testing.expectEqual(@as(usize, 3), woken);

    // The second does not. This is what bounds the stall rather than one
    // message: without it a UI thread with an event stream pays the whole
    // budget again for every event, indefinitely.
    woken = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        3,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));

    // One wake, not three: it tried once and gave up, but it still woke
    // the consumer, because a lost notify is what it may be recovering.
    try testing.expectEqual(@as(usize, 1), woken);

    // A `.persist` caller ignores the latch and pays in full. This is
    // the message whose loss costs more than the wait, and it must not
    // be shortened by some other producer's give-up.
    woken = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        4,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .persist,
        null,
    ));
    try testing.expectEqual(@as(usize, 3), woken);

    try testing.expect(q.pop(io).? == 1);
}

test "BlockingQueue pushWake spends the budget again once the consumer drains" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // Latch it.
    var woken: usize = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        2,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));
    try testing.expect(q.wedged.load(.acquire));

    // The consumer comes back. The next push lands on the fast path and
    // clears the latch, so recovery costs nothing and drops nothing.
    try testing.expect(q.pop(io).? == 1);
    woken = 0;
    try testing.expectEqual(@as(Q.Size, 1), q.pushWake(
        io,
        3,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));
    try testing.expectEqual(@as(usize, 0), woken);
    try testing.expect(!q.wedged.load(.acquire));

    // And a later wedge is paid for in full again, so the fast path is a
    // response to one stall and not a permanent downgrade.
    woken = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        4,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));
    try testing.expectEqual(@as(usize, 3), woken);

    try testing.expect(q.pop(io).? == 3);
}

test "BlockingQueue pushWake clears the latch when a persist push lands the slow way" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // Latch it, the way a stream of UI events against a wedged consumer
    // does.
    var woken: usize = 0;
    try testing.expectEqual(@as(Q.Size, 0), q.pushWake(
        io,
        2,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        3,
        .fail_fast,
        null,
    ));
    try testing.expect(q.wedged.load(.acquire));

    // A `.persist` push now skips the fast path by construction, so if it
    // lands it lands inside the budget loop -- and that is the only place
    // left that can clear the latch. Without the clear there, a queue
    // carrying both kinds (the termio mailbox; the app mailbox as of
    // `pushRequired`) stays latched after a genuine recovery and keeps
    // failing its droppable pushes fast for no reason.
    const Consumer = struct {
        q: *Q,
        io: std.Io,
        woken: usize = 0,

        fn wake(self: *@This()) void {
            self.woken += 1;
            _ = self.q.pop(self.io);
        }
    };

    var consumer: Consumer = .{ .q = q, .io = io };
    try testing.expectEqual(@as(Q.Size, 1), q.pushWake(
        io,
        3,
        &consumer,
        Consumer.wake,
        1 * std.time.ns_per_ms,
        3,
        .persist,
        null,
    ));

    // It went the slow way: the first window had to expire before the
    // wake freed a slot. If this is 0 the push took the fast path and the
    // test is no longer covering the branch it names.
    try testing.expectEqual(@as(usize, 1), consumer.woken);
    try testing.expect(!q.wedged.load(.acquire));
}

fn countWake(woken: *usize) void {
    woken.* += 1;
}

test "BlockingQueue pushWake aborts before the first attempt" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // Teardown already latched: this is the common close, where the
    // child the teardown itself kills reports its exit to a producer
    // whose flag was set before the kill.
    var abort = std.atomic.Value(bool).init(true);

    var woken: usize = 0;
    const result = q.pushWake(
        io,
        2,
        &woken,
        countWake,
        1 * std.time.ns_per_ms,
        50,
        .fail_fast,
        &abort,
    );

    // Gave up at the first check: one wake (the abort still wakes, like
    // every give-up here), nothing queued, and -- the part a streaming
    // producer depends on -- no wedge latch against a consumer that was
    // never at fault.
    try testing.expectEqual(@as(Q.Size, 0), result);
    try testing.expectEqual(@as(usize, 1), woken);
    try testing.expect(!q.wedged.load(.acquire));
    try testing.expect(q.pop(io).? == 1);
    try testing.expect(q.pop(io) == null);
}

test "BlockingQueue pushWake aborts mid-budget once the flag rises" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));

    // The race the preset flag cannot cover: the producer is already
    // inside its budget when teardown starts. The producer's OWN wake
    // callback raises the flag on its second call, so the abort is
    // stored between attempts two and three by the very thread that
    // will observe it: no cross-thread rendezvous for the harness to
    // lose, no preemption window between an observation and a store,
    // and the wake count asserted below is exact rather than bounded.
    const Pusher = struct {
        q: *Q,
        abort: std.atomic.Value(bool) = .init(false),
        wakes: std.atomic.Value(u32) = .init(0),
        done: std.atomic.Value(bool) = .init(false),
        result: Q.Size = 0,

        fn wake(self: *@This()) void {
            if (self.wakes.fetchAdd(1, .monotonic) == 1) {
                // Second wake: teardown starts now, squarely between
                // two attempts.
                self.abort.store(true, .release);
            }
        }

        fn run(self: *@This(), thread_io: std.Io) void {
            self.result = self.q.pushWake(
                thread_io,
                2,
                self,
                wake,
                5 * std.time.ns_per_ms,
                40,
                .persist,
                &self.abort,
            );
            self.done.store(true, .release);
        }
    };

    var pusher: Pusher = .{ .q = q };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{ &pusher, io });
    thread.join();

    // Honored: the third loop-top check sees the flag, wakes the
    // consumer once more (every give-up here wakes) and returns without
    // latching. Exactly three wakes: two budget wakes -- the second one
    // raised the flag -- plus the abort wake. An implementation that
    // ignores the flag spends all 40 windows and latches, landing on 40
    // wakes with the latch set, so the exact count below is the red
    // under that mutation. Nothing here reads a clock or depends on how
    // long the test thread was scheduled.
    try testing.expect(pusher.done.load(.acquire));
    try testing.expectEqual(@as(Q.Size, 0), pusher.result);
    try testing.expectEqual(@as(u32, 3), pusher.wakes.load(.acquire));
    try testing.expect(!q.wedged.load(.acquire));
    try testing.expect(q.pop(io).? == 1);
}
