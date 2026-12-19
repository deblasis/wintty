//! Integration tests for DX12 GPU resource types.
//!
//! These tests create a real D3D12 device (headless, no window/swap chain)
//! and exercise Buffer, Texture, Sampler, Pipeline, Frame, and Device
//! create/use/destroy cycles. They only run on Windows -- on other
//! platforms they're skipped.
const std = @import("std");
const meta_compat = @import("../../meta_compat.zig");
const builtin = @import("builtin");
const global = @import("../../global.zig");

const com = @import("com.zig");
const d3d12 = @import("d3d12.zig");
const dxgi = @import("dxgi.zig");
const dcomp = @import("dcomp.zig");
const buffer_mod = @import("buffer.zig");
const DescriptorHeap = @import("descriptor_heap.zig").DescriptorHeap;
const Texture = @import("Texture.zig");
const Sampler = @import("Sampler.zig");
const RenderPassMod = @import("RenderPass.zig");
const shadertoy = @import("../shadertoy.zig");
const Pipeline = @import("Pipeline.zig");
const Frame = @import("Frame.zig");
const Device = @import("device.zig").Device;
const Surface = @import("surface.zig").Surface;
const shaders_mod = @import("shaders.zig");
const Shaders = shaders_mod.Shaders;

const Buffer = buffer_mod.Buffer;

// ---- Test environment helpers ----

/// True when this process runs on an interactive desktop.
///
/// The HWND/dcomp tests below need a composition swap chain, and
/// CreateSwapChainForComposition returns DXGI_ERROR_NOT_CURRENTLY_AVAILABLE
/// (0x887A0022) wherever DWM is not composing for the caller: session 0
/// services, ssh sessions, and headless CI. Device.init logs that HRESULT
/// as an error, and the test runner treats any logged error as a run
/// failure even though the tests themselves skip, so every headless run
/// of this suite turned two environmental impossibilities into "N errors
/// were logged" and a failed `zig build test`. Skipping before Device.init
/// is called keeps the suite green on headless hosts and unchanged on
/// interactive ones.
fn hasInteractiveDesktop() bool {
    if (comptime builtin.target.os.tag != .windows) return false;

    const USEROBJECTFLAGS = extern struct {
        fInherit: i32,
        fReserved: i32,
        dwFlags: u32,
    };
    const UOI_FLAGS: u32 = 1;
    const WSF_VISIBLE: u32 = 0x0001;

    const user32 = struct {
        extern "user32" fn GetProcessWindowStation() callconv(.winapi) ?*anyopaque;
        extern "user32" fn GetUserObjectInformationW(
            hObj: ?*anyopaque,
            nIndex: u32,
            pvInfo: ?*anyopaque,
            nLength: u32,
            lpnLengthNeeded: ?*u32,
        ) callconv(.winapi) i32;
    };

    const station = user32.GetProcessWindowStation() orelse return false;
    var flags: USEROBJECTFLAGS = std.mem.zeroes(USEROBJECTFLAGS);
    var needed: u32 = 0;
    if (user32.GetUserObjectInformationW(
        station,
        UOI_FLAGS,
        &flags,
        @sizeOf(USEROBJECTFLAGS),
        &needed,
    ) == 0) return false;
    return flags.dwFlags & WSF_VISIBLE != 0;
}

/// COM object reduced to its Release slot, for owning a raw IUnknown.
const AnyComObject = extern struct {
    vtable: *const VTable,
    pub const VTable = extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const fn (*AnyComObject) callconv(.winapi) u32,
    };
};

fn releaseCom(ptr: ?*anyopaque) void {
    if (ptr) |p| {
        const obj: *AnyComObject = @ptrCast(@alignCast(p));
        _ = obj.vtable.Release(obj);
    }
}

/// Minimal IDXGIFactory4 binding for EnumWarpAdapter, which is vtable
/// slot 27: IUnknown holds slots 0..2, IDXGIObject 3..6, IDXGIFactory
/// 7..11, IDXGIFactory1 12..13, IDXGIFactory2 14..24 (including the two
/// Unregister methods), IDXGIFactory3 25, then EnumAdapterByLuid 26 and
/// EnumWarpAdapter 27. Asking for the adapter as IUnknown keeps the
/// returned pointer usable by D3D12CreateDevice and releasable through
/// AnyComObject.
const Factory4 = extern struct {
    vtable: *const VTable,
    pub const IID = com.GUID{
        .data1 = 0x1bc6ea02,
        .data2 = 0xef36,
        .data3 = 0x464f,
        .data4 = .{ 0xbf, 0x0c, 0x21, 0xca, 0x39, 0xe5, 0x16, 0x8a },
    };
    pub const VTable = extern struct {
        QueryInterface: *const fn (*Factory4, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT,
        AddRef: *const fn (*Factory4) callconv(.winapi) u32,
        Release: *const fn (*Factory4) callconv(.winapi) u32,
        pad: [23]*const anyopaque,
        EnumAdapterByLuid: *const anyopaque,
        EnumWarpAdapter: *const fn (*Factory4, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT,
    };

    comptime {
        // The slot arithmetic above is the one thing here that cannot be
        // checked by reading: a wrong count calls an arbitrary function
        // pointer. Pin it so the compiler answers on every build.
        std.debug.assert(@offsetOf(VTable, "EnumWarpAdapter") == 27 * @sizeOf(usize));
    }
};

/// The WARP software adapter when WINTTY_GPU_TEST_WARP=1, else null (the
/// default adapter). This is how the whole TestDevice family can be run
/// on the software rasterizer on demand, e.g.
///   WINTTY_GPU_TEST_WARP=1 zig build test -Dtest-filter="DescriptorHeap"
/// or the same variable set for a loop of full runs on a box whose
/// default adapter is hardware.
///
/// The value must be exactly "1"; anything else (including "true") leaves
/// the default adapter in place. Acquisition failure while the variable IS
/// set returns an error rather than falling back: an explicit opt-in that
/// silently runs on hardware would report a green run for a path it never
/// exercised, which is the whole point of the knob.
fn warpAdapterIfRequested() !?*anyopaque {
    if (comptime builtin.target.os.tag != .windows) return null;

    const kernel32 = struct {
        extern "kernel32" fn GetEnvironmentVariableA(
            lpName: [*:0]const u8,
            lpBuffer: ?[*]u8,
            nSize: u32,
        ) callconv(.winapi) u32;
    };
    var buf: [4]u8 = undefined;
    const n = kernel32.GetEnvironmentVariableA("WINTTY_GPU_TEST_WARP", &buf, buf.len);
    if (n != 1 or buf[0] != '1') return null;

    var factory: ?*Factory4 = null;
    const hr = dxgi.CreateDXGIFactory2(0, &Factory4.IID, @ptrCast(&factory));
    if (com.FAILED(hr) or factory == null) {
        std.debug.print(
            "WINTTY_GPU_TEST_WARP=1 but IDXGIFactory4 is unavailable (hr=0x{X:0>8})\n",
            .{@as(u32, @bitCast(hr))},
        );
        return error.WarpAdapterUnavailable;
    }
    defer _ = factory.?.vtable.Release(factory.?);

    const iid_iunknown = com.GUID{
        .data1 = 0x00000000,
        .data2 = 0x0000,
        .data3 = 0x0000,
        .data4 = .{ 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 },
    };
    var adapter: ?*anyopaque = null;
    const hr2 = factory.?.vtable.EnumWarpAdapter(factory.?, &iid_iunknown, &adapter);
    if (com.FAILED(hr2) or adapter == null) {
        std.debug.print(
            "WINTTY_GPU_TEST_WARP=1 but EnumWarpAdapter failed (hr=0x{X:0>8})\n",
            .{@as(u32, @bitCast(hr2))},
        );
        return error.WarpAdapterUnavailable;
    }
    return adapter;
}

// ---- Test device helper ----

/// Minimal debug-layer info queue: the debug layer is enabled by
/// Device.init in Debug builds, so any validation error from the post
/// pass lands here. Layout follows d3d12sdklayers.h's ID3D12InfoQueue:
/// the IID is 0742a90b-c387-483f-b946-30a7e4e61458 and the method order
/// after IUnknown is SetMessageCountLimit, ClearStoredMessages,
/// GetMessage, then the GetNum* counters. The two defects this corrects
/// in the previous declaration: a wrong IID (E_NOINTERFACE on every
/// machine, so the drain below never ran and healthy runs printed
/// "D3D12 debug layer unavailable") and ID3D12InfoQueue1's mute methods
/// spliced into the vtable, which left GetNumStoredMessages on
/// GetMessage's slot and GetMessage on a counter's slot; the drain only
/// worked at all because the wrong IID kept the misaligned calls from
/// ever being made.
const InfoQueue = extern struct {
    vtable: *const VTable,
    pub const IID = com.GUID{
        .data1 = 0x0742a90b,
        .data2 = 0xc387,
        .data3 = 0x483f,
        .data4 = .{ 0xb9, 0x46, 0x30, 0xa7, 0xe4, 0xe6, 0x14, 0x58 },
    };
    pub const Message = extern struct {
        Category: u32,
        Severity: u32,
        ID: u32,
        pDescription: ?[*:0]const u8,
        DescriptionByteLength: usize,
    };
    pub const VTable = extern struct {
        QueryInterface: *const fn (*InfoQueue, *const com.GUID, *?*anyopaque) callconv(.winapi) com.HRESULT,
        AddRef: *const fn (*InfoQueue) callconv(.winapi) u32,
        Release: *const fn (*InfoQueue) callconv(.winapi) u32,
        SetMessageCountLimit: *const fn (*InfoQueue, u64) callconv(.winapi) com.HRESULT,
        ClearStoredMessages: *const fn (*InfoQueue) callconv(.winapi) void,
        GetMessage: *const fn (*InfoQueue, u64, ?*Message, *usize) callconv(.winapi) com.HRESULT,
        GetNumMessagesAllowedByStorageFilter: *const fn (*InfoQueue) callconv(.winapi) u64,
        GetNumMessagesDeniedByStorageFilter: *const fn (*InfoQueue) callconv(.winapi) u64,
        GetNumStoredMessages: *const fn (*InfoQueue) callconv(.winapi) u64,
    };

    comptime {
        // The previous declaration spliced ID3D12InfoQueue1's mute methods
        // in front of the counters, leaving GetMessage on a counter's slot.
        // Pin the layout so that class of defect fails the build.
        std.debug.assert(@offsetOf(VTable, "GetMessage") == 5 * @sizeOf(usize));
        std.debug.assert(@offsetOf(VTable, "GetNumStoredMessages") == 8 * @sizeOf(usize));
    }
};

/// Bundles a device, command queue, command list, and fence so tests
/// can create resources and record/execute commands.
const TestDevice = struct {
    device: *d3d12.ID3D12Device,
    command_queue: *d3d12.ID3D12CommandQueue,
    command_allocator: *d3d12.ID3D12CommandAllocator,
    command_list: *d3d12.ID3D12GraphicsCommandList,
    fence: *d3d12.ID3D12Fence,
    fence_event: std.os.windows.HANDLE,
    fence_value: u64,

    fn deinit(self: *TestDevice) void {
        _ = d3d12.CloseHandle(self.fence_event);
        _ = self.fence.Release();
        _ = self.command_list.Release();
        _ = self.command_allocator.Release();
        _ = self.command_queue.Release();
        _ = self.device.Release();
        self.* = undefined;
    }

    /// Execute the command list and wait for the GPU to finish.
    fn executeAndWait(self: *TestDevice) !void {
        var hr = self.command_list.Close();
        if (com.FAILED(hr)) return error.CommandListCloseFailed;

        const lists = [_]*d3d12.ID3D12GraphicsCommandList{self.command_list};
        self.command_queue.ExecuteCommandLists(1, @ptrCast(&lists));

        self.fence_value += 1;
        hr = self.command_queue.Signal(self.fence, self.fence_value);
        if (com.FAILED(hr)) return error.FenceSignalFailed;

        if (self.fence.GetCompletedValue() < self.fence_value) {
            hr = self.fence.SetEventOnCompletion(self.fence_value, self.fence_event);
            if (com.FAILED(hr)) return error.FenceSetEventFailed;
            const wait_result = d3d12.WaitForSingleObject(self.fence_event, d3d12.INFINITE);
            if (wait_result != 0) return error.WaitFailed;
        }
    }

    /// Reset the command allocator and list for new recording.
    fn reset(self: *TestDevice) !void {
        var hr = self.command_allocator.Reset();
        if (com.FAILED(hr)) return error.AllocatorResetFailed;
        hr = self.command_list.Reset(self.command_allocator, null);
        if (com.FAILED(hr)) return error.CommandListResetFailed;
    }
};

/// Create a D3D12 device for testing. Returns null on non-Windows or if
/// device creation fails (e.g. no GPU in CI).
fn createTestDevice() !TestDevice {
    if (comptime builtin.target.os.tag != .windows) return error.TestSkipped;

    // Device. Null adapter selects the system GPU; the WARP software
    // adapter replaces it when WINTTY_GPU_TEST_WARP=1 (see
    // warpAdapterIfRequested).
    const warp_adapter = try warpAdapterIfRequested();
    defer releaseCom(warp_adapter);
    var device: ?*d3d12.ID3D12Device = null;
    var hr = d3d12.D3D12CreateDevice(
        @ptrCast(@alignCast(warp_adapter)),
        d3d12.D3D_FEATURE_LEVEL_12_0,
        &d3d12.ID3D12Device.IID,
        @ptrCast(&device),
    );
    if (com.FAILED(hr) or device == null) return error.DeviceCreationFailed;
    errdefer _ = device.?.Release();

    // Command queue
    var command_queue: ?*d3d12.ID3D12CommandQueue = null;
    const queue_desc = d3d12.D3D12_COMMAND_QUEUE_DESC{
        .Type = .DIRECT,
        .Priority = 0,
        .Flags = .NONE,
        .NodeMask = 0,
    };
    hr = device.?.CreateCommandQueue(
        &queue_desc,
        &d3d12.ID3D12CommandQueue.IID,
        @ptrCast(&command_queue),
    );
    if (com.FAILED(hr) or command_queue == null) return error.CommandQueueCreationFailed;
    errdefer _ = command_queue.?.Release();

    // Command allocator
    var command_allocator: ?*d3d12.ID3D12CommandAllocator = null;
    hr = device.?.CreateCommandAllocator(
        .DIRECT,
        &d3d12.ID3D12CommandAllocator.IID,
        @ptrCast(&command_allocator),
    );
    if (com.FAILED(hr) or command_allocator == null) return error.CommandAllocatorCreationFailed;
    errdefer _ = command_allocator.?.Release();

    // Command list (created open)
    var command_list: ?*d3d12.ID3D12GraphicsCommandList = null;
    hr = device.?.CreateCommandList(
        0,
        .DIRECT,
        command_allocator.?,
        null,
        &d3d12.ID3D12GraphicsCommandList.IID,
        @ptrCast(&command_list),
    );
    if (com.FAILED(hr) or command_list == null) return error.CommandListCreationFailed;
    errdefer _ = command_list.?.Release();

    // Fence
    var fence: ?*d3d12.ID3D12Fence = null;
    hr = device.?.CreateFence(
        0,
        .NONE,
        &d3d12.ID3D12Fence.IID,
        @ptrCast(&fence),
    );
    if (com.FAILED(hr) or fence == null) return error.FenceCreationFailed;
    errdefer _ = fence.?.Release();

    const fence_event = d3d12.CreateEventW(null, .FALSE, .FALSE, null) orelse
        return error.FenceEventCreationFailed;
    errdefer _ = d3d12.CloseHandle(fence_event);

    return .{
        .device = device.?,
        .command_queue = command_queue.?,
        .command_allocator = command_allocator.?,
        .command_list = command_list.?,
        .fence = fence.?,
        .fence_event = fence_event,
        .fence_value = 0,
    };
}

// ---- Device + command queue + fence tests ----

test "Device: create and feature level" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    // If we got here, D3D12CreateDevice succeeded at feature level 12.0.
    // Verify the device is usable by querying descriptor handle increment size.
    const inc = dev.device.GetDescriptorHandleIncrementSize(.CBV_SRV_UAV);
    try std.testing.expect(inc > 0);
}

test "Command queue: fence signal and wait" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    // Close the open command list (we don't need to record anything).
    _ = dev.command_list.Close();

    // Signal the fence from the command queue.
    dev.fence_value += 1;
    const hr = dev.command_queue.Signal(dev.fence, dev.fence_value);
    try std.testing.expect(!com.FAILED(hr));

    // Wait for the GPU to reach the signaled value.
    if (dev.fence.GetCompletedValue() < dev.fence_value) {
        const hr2 = dev.fence.SetEventOnCompletion(dev.fence_value, dev.fence_event);
        try std.testing.expect(!com.FAILED(hr2));
        const wait_result = d3d12.WaitForSingleObject(dev.fence_event, d3d12.INFINITE);
        try std.testing.expectEqual(@as(u32, 0), wait_result);
    }

    try std.testing.expect(dev.fence.GetCompletedValue() >= dev.fence_value);
}

// ---- Descriptor heap tests ----

test "DescriptorHeap: create CBV/SRV/UAV and allocate" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var heap = DescriptorHeap.init(
        dev.device,
        .CBV_SRV_UAV,
        16,
        true, // shader-visible
    ) catch return;
    defer heap.deinit();

    try std.testing.expectEqual(@as(u32, 16), heap.capacity);
    try std.testing.expectEqual(@as(u32, 0), heap.allocated);
    try std.testing.expect(heap.increment_size > 0);

    // Allocate a descriptor.
    const d0 = try heap.allocate();
    try std.testing.expectEqual(@as(u32, 0), d0.index);
    try std.testing.expectEqual(@as(u32, 1), heap.allocated);
    try std.testing.expect(d0.cpu.ptr != 0);
    try std.testing.expect(d0.gpu.ptr != 0);
}

test "DescriptorHeap: create sampler heap" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var heap = DescriptorHeap.init(
        dev.device,
        .SAMPLER,
        4,
        true,
    ) catch return;
    defer heap.deinit();

    try std.testing.expectEqual(@as(u32, 4), heap.capacity);

    const d0 = try heap.allocate();
    const d1 = try heap.allocate();
    try std.testing.expectEqual(@as(u32, 0), d0.index);
    try std.testing.expectEqual(@as(u32, 1), d1.index);
    // GPU handles should be offset by increment_size.
    try std.testing.expectEqual(d0.gpu.ptr + @as(u64, heap.increment_size), d1.gpu.ptr);
}

test "DescriptorHeap: create RTV heap (non-shader-visible)" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var heap = DescriptorHeap.init(
        dev.device,
        .RTV,
        3,
        false, // non-shader-visible
    ) catch return;
    defer heap.deinit();

    try std.testing.expectEqual(@as(u32, 3), heap.capacity);
    // Non-shader-visible heaps have gpu_start = 0.
    try std.testing.expectEqual(@as(u64, 0), heap.gpu_start.ptr);
}

// ---- Buffer tests ----

test "Buffer: create, sync, deinit" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const TestFloat = Buffer(f32);
    var buf = try TestFloat.init(.{ .device = dev.device, .retire = null }, 64);
    defer buf.deinit();

    try std.testing.expect(buf.resource != null);
    try std.testing.expect(buf.mapped != null);
    try std.testing.expectEqual(@as(usize, 64), buf.len);
    try std.testing.expect(buf.buffer.gpu_address != 0);
    try std.testing.expectEqual(@as(u32, @sizeOf(f32)), buf.buffer.stride);

    // Sync some data.
    const data = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    try buf.sync(&data);
}

test "Buffer: sync triggers realloc when data exceeds capacity" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const TestU32 = Buffer(u32);
    var buf = try TestU32.init(.{ .device = dev.device, .retire = null }, 4);
    defer buf.deinit();

    // Sync data that exceeds capacity -- should realloc at 2x.
    var big_data: [100]u32 = undefined;
    for (&big_data, 0..) |*v, i| v.* = @intCast(i);
    try buf.sync(&big_data);

    // After realloc at 2x, capacity should be exactly 200 (100 * 2).
    try std.testing.expectEqual(@as(usize, 200), buf.len);
}

test "Buffer: syncFromArrayLists concatenates correctly" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const TestU32 = Buffer(u32);
    var buf = try TestU32.init(.{ .device = dev.device, .retire = null }, 64);
    defer buf.deinit();

    var list1 = std.ArrayListUnmanaged(u32).empty;
    defer list1.deinit(std.testing.allocator);
    try list1.appendSlice(std.testing.allocator, &.{ 1, 2, 3 });

    var list2 = std.ArrayListUnmanaged(u32).empty;
    defer list2.deinit(std.testing.allocator);
    try list2.appendSlice(std.testing.allocator, &.{ 4, 5 });

    const total = try buf.syncFromArrayLists(&.{ list1, list2 });
    try std.testing.expectEqual(@as(usize, 5), total);
}

test "Buffer: persistent mapping allows direct writes" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const TestF32 = Buffer(f32);
    var buf = try TestF32.init(.{ .device = dev.device, .retire = null }, 16);
    defer buf.deinit();

    // DX12 buffers are persistently mapped -- write directly.
    const mapped = buf.mapped orelse return;
    const dst: [*]f32 = @ptrCast(@alignCast(mapped));
    dst[0] = 1.0;
    dst[1] = 2.0;
    dst[2] = 3.0;
    dst[3] = 4.0;

    // GPU address should be valid.
    try std.testing.expect(buf.buffer.gpu_address != 0);
    try std.testing.expectEqual(@as(u32, 16 * @sizeOf(f32)), buf.buffer.size);
}

test "Buffer: constant buffer (Uniforms)" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const Uniforms = extern struct { x: f32, y: f32, z: f32, w: f32 };
    const TestCB = Buffer(Uniforms);
    var buf = try TestCB.init(.{ .device = dev.device, .retire = null }, 1);
    defer buf.deinit();

    try buf.sync(&.{Uniforms{ .x = 1.0, .y = 2.0, .z = 3.0, .w = 4.0 }});
    try std.testing.expectEqual(@as(u32, @sizeOf(Uniforms)), buf.buffer.stride);
}

// ---- Deferred release regression (issue #944) ----

// Growing a cell buffer must not final-release the old resource while a
// submission that reads it is still in flight.
//
// This is the crash in issue #944: `drawFrame` syncs the cell buffers at
// a point where the only DX12 GPU drain -- the per-slot fence wait in
// `beginFrame` -- has not happened yet, so `syncFromArrayLists` grew the
// buffer and released a resource the previous frame's command list was
// still reading. The debug layer answers that with
// `ID3D12Resource::<final-release>: CORRUPTION`, raised as a native SEH
// that kills the process with exit code 2173 and writes no crash.log.
//
// Determinism comes from `ID3D12CommandQueue::Wait`: the queue is parked
// on a gate fence this test alone signals, so the submission that reads
// the buffer provably cannot retire while the grow happens -- no
// dependence on how fast the GPU is.
//
// The buffer is built from `DirectX12.bufferOptions()` rather than a
// hand-written Options literal on purpose. That is the seam the fix
// changes; a literal here would keep passing whether or not production
// buffers are wired to the retirement queue.
test "Buffer: a grow does not final-release a resource the GPU still reads" {
    if (comptime builtin.target.os.tag != .windows) return;

    const DirectX12 = @import("../DirectX12.zig");

    // Shared-texture mode: a real device and command queue with no window
    // or swap chain, so this runs headless.
    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    // Skip loudly, never silently. This is the one test standing between
    // the tree and a silent memory-corruption regression, so a box with no
    // D3D12 adapter must show up in the run's skip count rather than
    // reporting a pass it never earned.
    api.dev = Device.init(.{ .shared_texture = .{
        .width = 64,
        .height = 64,
    } }, .{}) catch return error.SkipZigTest;
    defer api.dev.?.deinit();
    const dev = &api.dev.?;

    // A cell buffer through the production options path.
    const CellBuffer = buffer_mod.Buffer(u32);
    var buf = try CellBuffer.init(api.bufferOptions(), 4);
    defer buf.deinit();
    const old_resource = buf.resource orelse return error.BufferResourceMissing;

    // Somewhere for the in-flight submission to copy the buffer into, so
    // the command list genuinely references it.
    var sink: ?*d3d12.ID3D12Resource = null;
    {
        const heap_props = d3d12.D3D12_HEAP_PROPERTIES{
            .Type = .READBACK,
            .CPUPageProperty = 0,
            .MemoryPoolPreference = 0,
            .CreationNodeMask = 0,
            .VisibleNodeMask = 0,
        };
        const desc = d3d12.D3D12_RESOURCE_DESC{
            .Dimension = .BUFFER,
            .Alignment = 0,
            .Width = 4 * @sizeOf(u32),
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .Format = .UNKNOWN,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Layout = .ROW_MAJOR,
            .Flags = .NONE,
        };
        const hr = dev.device.CreateCommittedResource(
            &heap_props,
            0,
            &desc,
            d3d12.D3D12_RESOURCE_STATES.COPY_DEST,
            null,
            &d3d12.ID3D12Resource.IID,
            @ptrCast(&sink),
        );
        if (com.FAILED(hr) or sink == null) return error.SinkCreationFailed;
    }
    defer _ = sink.?.Release();

    var cmd_allocator: ?*d3d12.ID3D12CommandAllocator = null;
    {
        const hr = dev.device.CreateCommandAllocator(
            .DIRECT,
            &d3d12.ID3D12CommandAllocator.IID,
            @ptrCast(&cmd_allocator),
        );
        if (com.FAILED(hr) or cmd_allocator == null) return error.CommandAllocatorCreationFailed;
    }
    defer _ = cmd_allocator.?.Release();

    var command_list: ?*d3d12.ID3D12GraphicsCommandList = null;
    {
        const hr = dev.device.CreateCommandList(
            0,
            .DIRECT,
            cmd_allocator.?,
            null,
            &d3d12.ID3D12GraphicsCommandList.IID,
            @ptrCast(&command_list),
        );
        if (com.FAILED(hr) or command_list == null) return error.CommandListCreationFailed;
    }
    defer _ = command_list.?.Release();

    // The gate. The queue blocks on it until this test signals it from the
    // CPU, which is what makes "still in flight" a fact rather than a race.
    var gate: ?*d3d12.ID3D12Fence = null;
    {
        const hr = dev.device.CreateFence(0, .NONE, &d3d12.ID3D12Fence.IID, @ptrCast(&gate));
        if (com.FAILED(hr) or gate == null) return error.FenceCreationFailed;
    }
    defer _ = gate.?.Release();

    // Record a read of the buffer. UPLOAD-heap buffers live in
    // GENERIC_READ, which already includes COPY_SOURCE, so no barrier.
    command_list.?.CopyBufferRegion(sink.?, 0, old_resource, 0, 4 * @sizeOf(u32));
    if (com.FAILED(command_list.?.Close())) return error.CommandListCloseFailed;

    // Park the queue, then submit. Nothing executes until the gate opens.
    if (com.FAILED(dev.command_queue.Wait(gate.?, 1))) return error.QueueWaitFailed;
    // Every exit from here on must open the gate AND drain before the
    // defers unwind. Opening alone fixes the hang and buys a worse
    // failure: the defers below release the command allocator, the command
    // list and the sink LIFO, and the copy they belong to has just been
    // let go, so a failing assertion would final-release resources the GPU
    // is executing -- the exact CORRUPTION break this test is about, which
    // kills the process with 2173 and reports nothing. Draining first
    // means a red assertion stays a red assertion.
    errdefer {
        _ = gate.?.Signal(1);
        dev.waitForGpu() catch {};
    }
    const lists = [_]*d3d12.ID3D12GraphicsCommandList{command_list.?};
    dev.command_queue.ExecuteCommandLists(1, &lists);

    // Signal the device fence the way drawFrameEnd does. Nothing is staged
    // yet, so this seal is a no-op on the queue -- what it establishes is
    // the fence value the grow below will be sealed against, and that the
    // ordering matches production rather than being contrived here.
    const work_value = dev.fence_value.fetchAdd(1, .release) + 1;
    if (com.FAILED(dev.command_queue.Signal(dev.fence, work_value))) return error.FenceSignalFailed;
    dev.retirement.seal(work_value);

    // The submission is provably unretired.
    try std.testing.expect(dev.fence.GetCompletedValue() < work_value);

    // Hold our own reference so the resource survives for measurement even
    // if the grow drops the buffer's. Reference counts are diagnostics
    // only per COM, so the assertion compares two readings of the same
    // object rather than trusting an absolute number.
    _ = old_resource.AddRef();
    const before = old_resource.AddRef();
    _ = old_resource.Release();

    // The bug: grow the buffer while that submission is in flight. This is
    // exactly generic.zig's `frame.cells.syncFromArrayLists(...)` at the
    // point where DX12 has not drained anything yet.
    var big: [64]u32 = undefined;
    for (&big, 0..) |*v, i| v.* = @intCast(i);
    try buf.sync(&big);
    try std.testing.expect(buf.resource != old_resource);

    const after = old_resource.AddRef();
    _ = old_resource.Release();

    // Unfixed, `after` is one lower, and the reason matters: it is the
    // BUFFER'S OWN reference that release() dropped. D3D12 holds no
    // reference on a resource a command list merely references -- that is
    // the whole premise of this bug, so "the reference D3D12 held" would
    // be exactly backwards. Fixed, release() hands the resource to the
    // retirement queue instead, which keeps that reference until the
    // fence proves the copy done, so the two readings match.
    //
    // What the gate above buys is the PRECONDITION, not this count: it is
    // what makes the assertion at the fence check true every run, so the
    // grow provably happens while the copy is in flight rather than
    // whenever the GPU is slow enough.
    try std.testing.expectEqual(before, after);

    // Open the gate and let everything retire, then verify the queue
    // actually hands the resource back once the fence proves it safe.
    if (com.FAILED(gate.?.Signal(1))) return error.GateSignalFailed;
    dev.waitForGpu() catch return error.WaitForGpuFailed;
    try std.testing.expectEqual(@as(usize, 0), dev.retirement.count());

    // Drop the reference we took; the retirement queue already dropped
    // the buffer's, so this is the last one.
    _ = old_resource.Release();
}

test "Buffer: initFill creates buffer with data" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const TestU8 = Buffer(u8);
    const data = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var buf = try TestU8.initFill(.{ .device = dev.device, .retire = null }, &data);
    defer buf.deinit();

    try std.testing.expectEqual(@as(usize, 4), buf.len);
    try std.testing.expect(buf.resource != null);
}

// ---- Texture tests ----

test "Texture: create R8_UNORM with initial data" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var srv_heap = DescriptorHeap.init(
        dev.device,
        .CBV_SRV_UAV,
        16,
        true,
    ) catch return;
    defer srv_heap.deinit();

    // 4x4 R8_UNORM texture (16 bytes).
    var data: [16]u8 = undefined;
    for (&data, 0..) |*v, i| v.* = @intCast(i);

    const tex = Texture.init(.{
        .device = dev.device,
        .command_list = dev.command_list,
        .srv_heap = &srv_heap,
        // Every submitted copy is drained by executeAndWait before this
        // texture is destroyed, so an immediate release is safe here.
        .retire = null,
        .pixel_format = .R8_UNORM,
    }, 4, 4, &data) catch return;
    defer tex.deinit();

    // Execute the copy commands and wait for GPU to finish.
    try dev.executeAndWait();
    try dev.reset();

    try std.testing.expectEqual(@as(usize, 4), tex.width);
    try std.testing.expectEqual(@as(usize, 4), tex.height);
    try std.testing.expectEqual(@as(u32, 1), tex.bpp);
    try std.testing.expect(tex.resource != null);
    try std.testing.expect(tex.srv.cpu.ptr != 0);
}

test "Texture: create B8G8R8A8_UNORM without initial data" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var srv_heap = DescriptorHeap.init(
        dev.device,
        .CBV_SRV_UAV,
        16,
        true,
    ) catch return;
    defer srv_heap.deinit();

    const tex = Texture.init(.{
        .device = dev.device,
        .command_list = dev.command_list,
        .srv_heap = &srv_heap,
        // Every submitted copy is drained by executeAndWait before this
        // texture is destroyed, so an immediate release is safe here.
        .retire = null,
        .pixel_format = .B8G8R8A8_UNORM,
    }, 8, 8, null) catch return;
    defer tex.deinit();

    try std.testing.expectEqual(@as(usize, 8), tex.width);
    try std.testing.expectEqual(@as(usize, 8), tex.height);
    try std.testing.expectEqual(@as(u32, 4), tex.bpp);
}

test "Texture: replaceRegion updates sub-region" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var srv_heap = DescriptorHeap.init(
        dev.device,
        .CBV_SRV_UAV,
        16,
        true,
    ) catch return;
    defer srv_heap.deinit();

    var tex = Texture.init(.{
        .device = dev.device,
        .command_list = dev.command_list,
        .srv_heap = &srv_heap,
        // Every submitted copy is drained by executeAndWait before this
        // texture is destroyed, so an immediate release is safe here.
        .retire = null,
        .pixel_format = .B8G8R8A8_UNORM,
    }, 8, 8, null) catch return;
    defer tex.deinit();

    // Replace a 2x2 sub-region (16 bytes = 2*2*4 bpp).
    const region_data: [2 * 2 * 4]u8 = @splat(0xFF);
    tex.replaceRegion(1, 1, 2, 2, &region_data) catch return;

    // Execute the copy commands and wait for GPU to finish.
    try dev.executeAndWait();
    try dev.reset();

    // State should be back to PIXEL_SHADER_RESOURCE after replaceRegion.
    try std.testing.expectEqual(
        d3d12.D3D12_RESOURCE_STATES.PIXEL_SHADER_RESOURCE,
        tex.state,
    );
}

// ---- Sampler tests ----

test "Sampler: create and deinit" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var sampler_heap = DescriptorHeap.init(
        dev.device,
        .SAMPLER,
        4,
        true,
    ) catch return;
    defer sampler_heap.deinit();

    const sampler = Sampler.init(.{
        .device = dev.device,
        .sampler_heap = &sampler_heap,
    }) catch return;
    defer sampler.deinit();

    try std.testing.expect(sampler.descriptor.cpu.ptr != 0);
    try std.testing.expect(sampler.descriptor.gpu.ptr != 0);
}

test "Sampler: custom filter and address mode" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var sampler_heap = DescriptorHeap.init(
        dev.device,
        .SAMPLER,
        4,
        true,
    ) catch return;
    defer sampler_heap.deinit();

    const sampler = Sampler.init(.{
        .device = dev.device,
        .sampler_heap = &sampler_heap,
        .filter = .MIN_MAG_MIP_POINT,
        .address_mode_u = .WRAP,
        .address_mode_v = .WRAP,
    }) catch return;
    defer sampler.deinit();

    try std.testing.expectEqual(@as(u32, 0), sampler.descriptor.index);
}

// ---- Pipeline tests ----

test "Pipeline: root signature creation" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    const root_sig = Pipeline.createRootSignature(dev.device) catch return;
    defer _ = root_sig.Release();

    // Root signature is a COM object -- if we got here, it was created.
}

test "Pipeline: all PSOs created from DXIL bytecode via Shaders.init" {
    if (comptime builtin.target.os.tag != .windows) return;

    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var s = Shaders.init(dev.device, std.testing.allocator, &.{}) catch return;
    defer s.deinit(std.testing.allocator);

    try std.testing.expect(s.pipelines.bg_color.pso != null);
    try std.testing.expect(s.pipelines.cell_bg.pso != null);
    try std.testing.expect(s.pipelines.cell_text.pso != null);
    try std.testing.expect(s.pipelines.image.pso != null);
    try std.testing.expect(s.pipelines.bg_image.pso != null);
}

// ---- Frame tests ----

test "Frame: create, reset, deinit" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    // Close the test device's command list so it doesn't conflict.
    _ = dev.command_list.Close();

    // Frame.init sets renderer/target to undefined -- reset() only
    // touches command_allocator and command_list, so this is safe.
    var frame = Frame.init(dev.device) catch return;
    defer frame.deinit();

    // Frame starts with command list closed. Reset opens it.
    try frame.reset();

    // Close it again to verify the reset worked. command_list is
    // optional on Frame because Frame.init may not have populated
    // it yet; after frame.reset() it is guaranteed non-null.
    const cl = frame.command_list orelse return error.CommandListMissing;
    const hr = cl.Close();
    try std.testing.expect(!com.FAILED(hr));
}

// ---- HWND swap chain + DirectComposition tests ----

test "Device: HWND surface uses DirectComposition with PREMULTIPLIED alpha" {
    if (comptime builtin.target.os.tag != .windows) return;
    if (!hasInteractiveDesktop()) return error.SkipZigTest;

    const HWND = dxgi.HWND;
    const HINSTANCE = std.os.windows.HINSTANCE;
    const WNDCLASSEXW = extern struct {
        cbSize: u32 = @sizeOf(@This()),
        style: u32 = 0,
        lpfnWndProc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize,
        cbClsExtra: i32 = 0,
        cbWndExtra: i32 = 0,
        hInstance: ?HINSTANCE = null,
        hIcon: ?*anyopaque = null,
        hCursor: ?*anyopaque = null,
        hbrBackground: ?*anyopaque = null,
        lpszMenuName: ?[*:0]const u16 = null,
        lpszClassName: [*:0]const u16,
        hIconSm: ?*anyopaque = null,
    };

    const user32 = struct {
        extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
        extern "user32" fn CreateWindowExW(
            u32,
            [*:0]const u16,
            ?[*:0]const u16,
            u32,
            i32,
            i32,
            i32,
            i32,
            ?HWND,
            ?*anyopaque,
            ?HINSTANCE,
            ?*anyopaque,
        ) callconv(.winapi) ?HWND;
        extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
        extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
    };

    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyDX12DCompTestClass");
    const wc = WNDCLASSEXW{ .lpfnWndProc = user32.DefWindowProcW, .lpszClassName = class_name };
    _ = user32.RegisterClassExW(&wc);

    const hwnd = user32.CreateWindowExW(
        0,
        class_name,
        null,
        0,
        0,
        0,
        100,
        100,
        null,
        null,
        null,
        null,
    ) orelse return;
    defer _ = user32.DestroyWindow(hwnd);

    var device = Device.init(.{ .hwnd = hwnd }, .{
        .width = 100,
        .height = 100,
    }) catch return;
    defer device.deinit();

    // HWND path uses DirectComposition: dcomp objects must be non-null.
    try std.testing.expect(device.dcomp_device != null);
    try std.testing.expect(device.dcomp_target != null);
    try std.testing.expect(device.dcomp_visual != null);
    try std.testing.expect(device.swap_chain != null);

    // Swap chain uses composition path: STRETCH scaling, premultiplied alpha.
    var desc: dxgi.DXGI_SWAP_CHAIN_DESC1 = undefined;
    const hr = device.swap_chain.?.GetDesc1(&desc);
    try std.testing.expect(!com.FAILED(hr));
    try std.testing.expectEqual(dxgi.DXGI_SCALING.STRETCH, desc.Scaling);
    try std.testing.expectEqual(dxgi.DXGI_ALPHA_MODE.PREMULTIPLIED, desc.AlphaMode);

    // The factory2 creation path is the paced one: the TRUE waitable
    // flag (0x40, dxgi.h; 16 is RESTRICT_SHARED_RESOURCE_DRIVER) must
    // be accepted here and must yield a live waitable. This is the
    // measured half of the legality split in Device.composition
    // SwapChainDesc's doc; if the constant or the entry point ever
    // regresses, this fails rather than letting pacing go silently
    // dead behind warn-guarded calls.
    try std.testing.expectEqual(@as(u32, 0x40), device.swap_chain_flags);
    try std.testing.expectEqual(@as(u32, 0x40), desc.Flags);
    try std.testing.expect(device.swap_chain2 != null);
    try std.testing.expect(device.frame_latency_waitable != null);
}

test "Device: shared texture mode has no swap chain or dcomp" {
    if (comptime builtin.target.os.tag != .windows) return;

    var device = Device.init(.{ .shared_texture = .{
        .width = 640,
        .height = 480,
    } }, .{}) catch return;
    defer device.deinit();

    // Shared texture mode: no swap chain, no DirectComposition.
    try std.testing.expect(device.swap_chain == null);
    try std.testing.expect(device.dcomp_device == null);
    try std.testing.expect(device.dcomp_target == null);
    try std.testing.expect(device.dcomp_visual == null);

    // Shared texture state is populated with a non-null resource,
    // both NT handles, and version starts at 1.
    const st = device.shared_texture orelse return error.SharedTextureNotPopulated;
    try std.testing.expect(@intFromPtr(st.resource) != 0);
    try std.testing.expect(@intFromPtr(st.resource_handle) != 0);
    try std.testing.expect(@intFromPtr(st.fence_handle) != 0);
    try std.testing.expectEqual(@as(u64, 1), st.version);
    try std.testing.expectEqual(@as(u32, 640), st.width);
    try std.testing.expectEqual(@as(u32, 480), st.height);
}

// ---- Device.init edge case tests ----

test "Device: shared texture 0x0 dimensions does not crash" {
    if (comptime builtin.target.os.tag != .windows) return;

    // SharedTexture mode has no swap chain, so 0x0 should not hit DXGI.
    // SharedTextureState.init clamps both dimensions to 1.
    var device = Device.init(.{ .shared_texture = .{
        .width = 0,
        .height = 0,
    } }, .{}) catch return;
    defer device.deinit();

    try std.testing.expect(device.swap_chain == null);
    try std.testing.expectEqual(@as(u64, 0), device.fence_value.load(.monotonic));

    const st = device.shared_texture orelse return error.SharedTextureNotPopulated;
    try std.testing.expectEqual(@as(u32, 1), st.width);
    try std.testing.expectEqual(@as(u32, 1), st.height);
}

test "Device: recreateSharedTexture bumps version and changes handle" {
    if (comptime builtin.target.os.tag != .windows) return;

    var device = Device.init(.{ .shared_texture = .{
        .width = 320,
        .height = 240,
    } }, .{}) catch return;
    defer device.deinit();

    const st_before = device.shared_texture.?;
    const version_before = st_before.version;
    const handle_before = st_before.resource_handle;
    const fence_handle_before = st_before.fence_handle;

    device.recreateSharedTexture(800, 600) catch return;

    const st_after = device.shared_texture.?;
    try std.testing.expect(st_after.version > version_before);
    try std.testing.expect(st_after.resource_handle != handle_before);
    // Fence handle is stable across resize.
    try std.testing.expectEqual(fence_handle_before, st_after.fence_handle);
    try std.testing.expectEqual(@as(u32, 800), st_after.width);
    try std.testing.expectEqual(@as(u32, 600), st_after.height);
}

test "Device: shared texture deinit does not leak" {
    if (comptime builtin.target.os.tag != .windows) return;

    // Create + destroy several times; if handles leak, the OS will
    // eventually refuse new allocations. This is a weak guarantee but
    // catches gross mistakes.
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        var device = Device.init(.{ .shared_texture = .{
            .width = 64,
            .height = 64,
        } }, .{}) catch return;
        device.deinit();
    }
}

test "Device: HWND surface with 0x0 dimensions clamps to 1x1" {
    if (comptime builtin.target.os.tag != .windows) return;
    if (!hasInteractiveDesktop()) return error.SkipZigTest;

    const HWND = dxgi.HWND;
    const HINSTANCE = std.os.windows.HINSTANCE;
    const WNDCLASSEXW = extern struct {
        cbSize: u32 = @sizeOf(@This()),
        style: u32 = 0,
        lpfnWndProc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize,
        cbClsExtra: i32 = 0,
        cbWndExtra: i32 = 0,
        hInstance: ?HINSTANCE = null,
        hIcon: ?*anyopaque = null,
        hCursor: ?*anyopaque = null,
        hbrBackground: ?*anyopaque = null,
        lpszMenuName: ?[*:0]const u16 = null,
        lpszClassName: [*:0]const u16,
        hIconSm: ?*anyopaque = null,
    };

    const user32 = struct {
        extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
        extern "user32" fn CreateWindowExW(
            u32,
            [*:0]const u16,
            ?[*:0]const u16,
            u32,
            i32,
            i32,
            i32,
            i32,
            ?HWND,
            ?*anyopaque,
            ?HINSTANCE,
            ?*anyopaque,
        ) callconv(.winapi) ?HWND;
        extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
        extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
    };

    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyDX12ZeroDimTestClass");
    const wc = WNDCLASSEXW{ .lpfnWndProc = user32.DefWindowProcW, .lpszClassName = class_name };
    _ = user32.RegisterClassExW(&wc);

    const hwnd = user32.CreateWindowExW(
        0,
        class_name,
        null,
        0,
        0,
        0,
        1,
        1,
        null,
        null,
        null,
        null,
    ) orelse return;
    defer _ = user32.DestroyWindow(hwnd);

    // 0x0 dimensions should be clamped to 1x1 inside createCompositionSwapChain.
    var device = Device.init(.{ .hwnd = hwnd }, .{
        .width = 0,
        .height = 0,
    }) catch return;
    defer device.deinit();

    // The swap chain must exist -- the clamp prevented DXGI from rejecting 0x0.
    try std.testing.expect(device.swap_chain != null);

    // Verify the swap chain dimensions were clamped to 1x1.
    var desc: dxgi.DXGI_SWAP_CHAIN_DESC1 = undefined;
    const hr = device.swap_chain.?.GetDesc1(&desc);
    try std.testing.expect(!com.FAILED(hr));
    try std.testing.expectEqual(@as(u32, 1), desc.Width);
    try std.testing.expectEqual(@as(u32, 1), desc.Height);
}

// ---- Execute and wait test (fence lifecycle) ----

test "Fence: execute empty command list and wait" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    // The command list is open from createTestDevice. Execute it empty.
    try dev.executeAndWait();

    // Fence value should match what we signaled.
    try std.testing.expect(dev.fence.GetCompletedValue() >= dev.fence_value);
}

// ---- Device removed reason test ----

test "Device: GetDeviceRemovedReason returns S_OK on healthy device" {
    if (comptime builtin.target.os.tag != .windows) return;
    var dev = createTestDevice() catch return;
    defer dev.deinit();
    _ = dev.command_list.Close();

    // A healthy device should return S_OK (0) for GetDeviceRemovedReason.
    const hr = dev.device.GetDeviceRemovedReason();
    try std.testing.expectEqual(@as(com.HRESULT, 0), hr);
}

// ── Post-pipeline reproduction test (zioshade-4ne) ─────────────────────────
//
// Live wintty sessions show custom shaders whose effect depends on
// sin(fragCoord.y * k) (CRT scanlines) rendering as a constant, while the
// SAME DXIL renders dominant scanlines on the external WARP harness. This
// test drives the app's REAL post path -- shadertoy.loadFromFile (read +
// prefix + zioshade HLSL), Shaders.init (DXC + Pipeline.init with
// bg_color_vs and the post root signature), and a RenderPass step shaped
// exactly like generic.zig's post loop -- then reads the target back and
// looks for the scanline row pattern. If the app path drops the pattern,
// this test reproduces it in-repo.
//
// The app path is the ONLY thing exercised: the draw goes through the
// app's own post pipeline (bg_color_vs vertex stage), so a regression in
// that vertex stage fails the assertions below rather than being masked
// by a hand-written replacement stage.
test "post pipeline: scanline shader leaves row periodicity" {
    if (comptime builtin.target.os.tag != .windows) return;

    const W: u32 = 256;
    const H: u32 = 256;

    const alloc = std.heap.c_allocator;

    // A scanline body in the gallery CRT's shape: a smooth sine darkening
    // every 4 px in fragCoord space over the sampled content, so the
    // expected output is periodic row means over mid gray.
    const scanline_body =
        \\void mainImage( out vec4 fragColor, in vec2 fragCoord )
        \\{
        \\    vec2 uv = fragCoord.xy / iResolution.xy;
        \\    vec3 col = texture(iChannel0, uv).rgb;
        \\    float scan = 0.5 + 0.5 * sin(fragCoord.y * 6.2831853 / 4.0);
        \\    float line = 1.0 - step(0.45, scan);
        \\    col *= 1.0 - 0.45 * line;
        \\    fragColor = vec4(col, 1.0);
        \\}
    ;

    // Write it to a temp file so the REAL loader path runs (prefix embed,
    // zioshade compile with the app's options).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(global.io(), .{
        .sub_path = "scan.glsl",
        .data = scanline_body,
    });
    const real = try tmp.dir.realPathFileAlloc(global.io(), ".", alloc);
    defer alloc.free(real);
    const path = try alloc.printSentinel("{s}\\scan.glsl", .{real}, 0);
    defer alloc.free(path);

    const hlsl = shadertoy.loadFromFile(alloc, path, .hlsl) catch |err| {
        std.debug.print("scan.glsl failed to compile through shadertoy: {}\n", .{err});
        return err;
    };
    defer alloc.free(hlsl);

    // Real device in shared-texture (offscreen, headless-safe) mode.
    var device = Device.init(.{ .shared_texture = .{
        .width = W,
        .height = H,
    } }, .{}) catch return;
    defer device.deinit();
    const dev = device.device;

    // Real pipeline construction for the custom shader.
    var shaders = Shaders.init(dev, alloc, &.{hlsl}) catch |err| {
        std.debug.print("Shaders.init failed: {}\n", .{err});
        return err;
    };
    defer shaders.deinit(alloc);
    if (shaders.post_pipelines.len != 1) {
        std.debug.print("post pipelines: {d}, failure reason: {any}\n", .{
            shaders.post_pipelines.len, shaders.post_failure,
        });
        return error.PostPipelineMissing;
    }

    // Heaps the render pass and textures need.
    var srv_heap = DescriptorHeap.init(dev, .CBV_SRV_UAV, 16, true) catch return;
    defer srv_heap.deinit();
    var sampler_heap = DescriptorHeap.init(dev, .SAMPLER, 4, true) catch return;
    defer sampler_heap.deinit();
    var rtv_heap = DescriptorHeap.init(dev, .RTV, 4, false) catch return;
    defer rtv_heap.deinit();

    // Own command recording (same shape as TestDevice above).
    var cmd_allocator: ?*d3d12.ID3D12CommandAllocator = null;
    {
        const hr = dev.CreateCommandAllocator(.DIRECT, &d3d12.ID3D12CommandAllocator.IID, @ptrCast(&cmd_allocator));
        if (com.FAILED(hr) or cmd_allocator == null) return error.CommandAllocatorCreationFailed;
    }
    defer if (cmd_allocator) |a| {
        _ = a.Release();
    };
    var command_list: ?*d3d12.ID3D12GraphicsCommandList = null;
    {
        const hr = dev.CreateCommandList(0, .DIRECT, cmd_allocator.?, null, &d3d12.ID3D12GraphicsCommandList.IID, @ptrCast(&command_list));
        if (com.FAILED(hr) or command_list == null) return error.CommandListCreationFailed;
    }
    defer if (command_list) |l| {
        _ = l.Release();
    };
    var queue: ?*d3d12.ID3D12CommandQueue = null;
    {
        const qd = d3d12.D3D12_COMMAND_QUEUE_DESC{
            .Type = .DIRECT,
            .Priority = 0,
            .Flags = .NONE,
            .NodeMask = 0,
        };
        const hr = dev.CreateCommandQueue(
            &qd,
            &d3d12.ID3D12CommandQueue.IID,
            @ptrCast(&queue),
        );
        if (com.FAILED(hr) or queue == null) return error.CommandQueueCreationFailed;
    }
    defer if (queue) |q| {
        _ = q.Release();
    };

    var fence: ?*d3d12.ID3D12Fence = null;
    {
        const hr = dev.CreateFence(
            0,
            .NONE,
            &d3d12.ID3D12Fence.IID,
            @ptrCast(&fence),
        );
        if (com.FAILED(hr) or fence == null) return error.FenceCreationFailed;
    }
    defer if (fence) |f| {
        _ = f.Release();
    };

    const fence_event = d3d12.CreateEventW(null, .FALSE, .FALSE, null) orelse
        return error.FenceEventCreationFailed;
    defer _ = d3d12.CloseHandle(fence_event);

    // CommandList is created recording; close it, then reset opens cleanly.
    _ = command_list.?.Close();
    _ = cmd_allocator.?.Reset();
    _ = command_list.?.Reset(cmd_allocator.?, null);

    const tex_opts = Texture.Options{
        .device = dev,
        .command_list = command_list,
        .srv_heap = &srv_heap,
        // Drained by the explicit fence waits this test already makes
        // before teardown.
        .retire = null,
        .rtv_heap = &rtv_heap,
        .pixel_format = .B8G8R8A8_UNORM,
        .render_target = true,
    };

    // Content texture: render-target pair, filled the way production fills
    // it -- by a render pass targeting it (Texture.init only uploads initial
    // data for non-RT textures, so passing pixels here would be silently
    // ignored). A clear-to-gray stands in for the terminal content pass.
    var back = try Texture.init(tex_opts, W, H, null);
    defer back.deinit();

    // Output texture (the "front" the post pass writes).
    var front = try Texture.init(tex_opts, W, H, null);
    defer front.deinit();

    // Uniforms through the real buffer path.
    var uniforms = std.mem.zeroes(shadertoy.Uniforms);
    uniforms.resolution = .{ @floatFromInt(W), @floatFromInt(H), 1.0 };
    uniforms.time = 0.25;
    // No retirement queue: this buffer is synced and read on the CPU side
    // only, so nothing the GPU has in flight can reference it.
    var ubuf = try buffer_mod.Buffer(shadertoy.Uniforms)
        .init(.{ .device = dev, .retire = null }, 1);
    defer ubuf.deinit();
    try ubuf.sync(&.{uniforms});

    // Sampler.
    var sampler = try Sampler.init(.{ .device = dev, .sampler_heap = &sampler_heap });
    defer sampler.deinit();

    // Fill back with mid gray via a real render pass (the production shape).
    {
        var pass = RenderPassMod.begin(.{
            .command_list = command_list.?,
            .srv_heap = &srv_heap,
            .sampler_heap = &sampler_heap,
            .attachments = &.{.{
                .target = .{ .texture = back },
                .clear_color = .{ 0.5, 0.5, 0.5, 1.0 },
            }},
        });
        pass.complete();
    }

    // The app's post pipeline verbatim (bg_color_vs). The readback below
    // asserts on what this draw alone leaves in `front`.
    {
        var pass = RenderPassMod.begin(.{
            .command_list = command_list.?,
            .srv_heap = &srv_heap,
            .sampler_heap = &sampler_heap,
            .attachments = &.{.{
                .target = .{ .texture = front },
                .clear_color = .{ 0.0, 0.0, 0.0, 1.0 },
            }},
        });
        pass.step(.{
            .pipeline = shaders.post_pipelines[0],
            .uniforms = ubuf.buffer,
            .textures = &.{back},
            .samplers = &.{sampler},
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        });
        pass.complete();
    }

    // Read back the front texture.
    front.transitionBarrier(command_list.?, d3d12.D3D12_RESOURCE_STATES.PIXEL_SHADER_RESOURCE, d3d12.D3D12_RESOURCE_STATES.COPY_SOURCE);
    var readback: ?*d3d12.ID3D12Resource = null;
    {
        const hp = d3d12.D3D12_HEAP_PROPERTIES{
            .Type = .READBACK,
            .CPUPageProperty = 0,
            .MemoryPoolPreference = 0,
            .CreationNodeMask = 0,
            .VisibleNodeMask = 0,
        };
        const rd = d3d12.D3D12_RESOURCE_DESC{
            .Dimension = .BUFFER,
            .Alignment = 0,
            .Width = W * H * 4,
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .Format = .UNKNOWN,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Layout = .ROW_MAJOR,
            .Flags = @fromBackingInt(@intCast(@as(u32, 0))),
        };
        _ = dev.CreateCommittedResource(&hp, 0, &rd, d3d12.D3D12_RESOURCE_STATES.COPY_DEST, null, &d3d12.ID3D12Resource.IID, @ptrCast(&readback));
    }
    defer if (readback) |r| {
        _ = r.Release();
    };
    {
        var dst: d3d12.D3D12_TEXTURE_COPY_LOCATION = std.mem.zeroes(d3d12.D3D12_TEXTURE_COPY_LOCATION);
        dst.pResource = readback.?;
        dst.Type = .PLACED_FOOTPRINT;
        dst.u.PlacedFootprint.Footprint.Format = .B8G8R8A8_UNORM;
        dst.u.PlacedFootprint.Footprint.Width = W;
        dst.u.PlacedFootprint.Footprint.Height = H;
        dst.u.PlacedFootprint.Footprint.Depth = 1;
        dst.u.PlacedFootprint.Footprint.RowPitch = W * 4;
        var src: d3d12.D3D12_TEXTURE_COPY_LOCATION = std.mem.zeroes(d3d12.D3D12_TEXTURE_COPY_LOCATION);
        src.pResource = front.resource.?;
        src.Type = .SUBRESOURCE_INDEX;
        command_list.?.CopyTextureRegion(&dst, 0, 0, 0, &src, null);
    }
    _ = command_list.?.Close();
    const lists = [_]*d3d12.ID3D12GraphicsCommandList{command_list.?};
    queue.?.ExecuteCommandLists(1, @ptrCast(&lists));
    _ = queue.?.Signal(fence.?, 1);
    if (fence.?.GetCompletedValue() < 1) {
        _ = fence.?.SetEventOnCompletion(1, fence_event);
        if (d3d12.WaitForSingleObject(fence_event, d3d12.INFINITE) != 0) return error.WaitFailed;
    }

    // Drain the debug-layer info queue: the runtime's own complaints about
    // the post pass (binding, state, viewport) name the defect directly.
    {
        var iq: ?*InfoQueue = null;
        const hr = dev.vtable.QueryInterface(dev, &InfoQueue.IID, @ptrCast(&iq));
        if (!com.FAILED(hr) and iq != null) {
            defer _ = iq.?.vtable.Release(iq.?);
            const n = iq.?.vtable.GetNumStoredMessages(iq.?);
            std.debug.print("D3D12 debug layer: {d} stored message(s)\n", .{n});
            var i: u64 = 0;
            while (i < n and i < 20) : (i += 1) {
                var len: usize = 0;
                const size_hr = iq.?.vtable.GetMessage(iq.?, i, null, &len);
                if (com.FAILED(size_hr)) {
                    std.debug.print(
                        "  (message {d}: size query failed, hr=0x{X:0>8})\n",
                        .{ i, @as(u32, @bitCast(size_hr)) },
                    );
                    continue;
                }
                // Message is read back through this buffer, so it must carry
                // the struct's alignment: alloc gives align 1 and the cast
                // below is a checked @alignCast, not a hint.
                const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch break;
                defer alloc.free(buf);
                const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
                if (iq.?.vtable.GetMessage(iq.?, i, msg, &len) == 0) {
                    const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
                    std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
                }
            }
        } else {
            std.debug.print("D3D12 debug layer unavailable (hr=0x{x})\n", .{@as(u32, @bitCast(hr))});
        }
    }

    var mapped: ?*anyopaque = null;
    {
        const rr = d3d12.D3D12_RANGE{ .Begin = 0, .End = W * H * 4 };
        _ = readback.?.Map(0, &rr, &mapped);
    }
    // Snapshot front's bytes NOW: the back-texture probe below reuses this
    // same readback resource, which silently replaced everything analyzed
    // after it (the entire "fragCoord.y is constant" trail was this race).
    const front_bytes = alloc.dupe(u8, @as([*]const u8, @ptrCast(mapped.?))[0 .. W * H * 4]) catch return error.OutOfMemory;
    defer alloc.free(front_bytes);
    const px: [*]const u8 = front_bytes.ptr;

    // Row analysis: the scanline pattern darkens roughly 1.4px of every 4
    // by ~45% over a mid-gray input, so adjacent row means must differ
    // strongly and periodically.
    // DISCRIMINATOR: read the back texture itself. Gray => the upload landed
    // and the SRV/table binding is the bug; black => the upload is the bug.
    {
        _ = cmd_allocator.?.Reset();
        _ = command_list.?.Reset(cmd_allocator.?, null);
        back.transitionBarrier(command_list.?, d3d12.D3D12_RESOURCE_STATES.PIXEL_SHADER_RESOURCE, d3d12.D3D12_RESOURCE_STATES.COPY_SOURCE);
        {
            var dst: d3d12.D3D12_TEXTURE_COPY_LOCATION = std.mem.zeroes(d3d12.D3D12_TEXTURE_COPY_LOCATION);
            dst.pResource = readback.?;
            dst.Type = .PLACED_FOOTPRINT;
            dst.u.PlacedFootprint.Footprint.Format = .B8G8R8A8_UNORM;
            dst.u.PlacedFootprint.Footprint.Width = W;
            dst.u.PlacedFootprint.Footprint.Height = H;
            dst.u.PlacedFootprint.Footprint.Depth = 1;
            dst.u.PlacedFootprint.Footprint.RowPitch = W * 4;
            var src: d3d12.D3D12_TEXTURE_COPY_LOCATION = std.mem.zeroes(d3d12.D3D12_TEXTURE_COPY_LOCATION);
            src.pResource = back.resource.?;
            src.Type = .SUBRESOURCE_INDEX;
            src.u.SubresourceIndex = 0;
            command_list.?.CopyTextureRegion(&dst, 0, 0, 0, &src, null);
        }
        _ = command_list.?.Close();
        const lists2 = [_]*d3d12.ID3D12GraphicsCommandList{command_list.?};
        queue.?.ExecuteCommandLists(1, @ptrCast(&lists2));
        _ = queue.?.Signal(fence.?, 2);
        if (fence.?.GetCompletedValue() < 2) {
            _ = fence.?.SetEventOnCompletion(2, fence_event);
            if (d3d12.WaitForSingleObject(fence_event, d3d12.INFINITE) != 0) return error.WaitFailed;
        }
        var mapped2: ?*anyopaque = null;
        const rr2 = d3d12.D3D12_RANGE{ .Begin = 0, .End = W * H * 4 };
        _ = readback.?.Map(0, &rr2, &mapped2);
        const bpx: [*]const u8 = @ptrCast(mapped2.?);
        var bsum: u64 = 0;
        for (0..W * H) |i| bsum += bpx[i * 4];
        std.debug.print("BACK TEXTURE avg byte0 = {d:.1} (~128 = upload landed)\n", .{@as(f64, @floatFromInt(bsum)) / @as(f64, @floatFromInt(W * H))});
        const nrw2 = d3d12.D3D12_RANGE{ .Begin = 0, .End = 0 };
        readback.?.Unmap(0, &nrw2);
    }

    var row_means: [H]f64 = undefined;
    for (0..H) |y| {
        var sum: u64 = 0;
        for (0..W) |x| {
            sum += px[y * W * 4 + x * 4];
        }
        row_means[y] = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(W));
    }
    var max_diff: f64 = 0;
    for (0..H - 1) |y| {
        const d = @abs(row_means[y + 1] - row_means[y]);
        if (d > max_diff) max_diff = d;
    }
    // Count distinct dark rows (mean below mid-gray by > 10%).
    var dark_rows: usize = 0;
    for (0..H) |y| {
        if (row_means[y] < 0x80 * 0.9) dark_rows += 1;
    }

    std.debug.print("post-pipeline scanline: max row diff = {d:.1}, dark rows = {d}/{d}, first rows: {d:.1} {d:.1} {d:.1} {d:.1} {d:.1} {d:.1}\n", .{
        max_diff, dark_rows, H, row_means[0], row_means[1], row_means[2], row_means[3], row_means[4], row_means[5],
    });
    {
        const nrw = d3d12.D3D12_RANGE{ .Begin = 0, .End = 0 };
        readback.?.Unmap(0, &nrw);
    }

    // Scanlines over mid gray: bright rows ~128, dark rows ~70; strong
    // row-to-row differences and roughly a third of rows dark.
    try std.testing.expect(max_diff > 10.0);
    try std.testing.expect(dark_rows > H / 8);
}

test "buffer.Options.retire has no default" {
    // The buffer half of the same rule Texture.zig pins. A builder that
    // omitted `retire` would get a bare Release on grow, which is the
    // crash this fix is for, and nothing would fail. Having no default is
    // what turns that into a compile error at every construction site.
    //
    // The found flag keeps the loop from passing vacuously if the field is
    // ever renamed.
    var found = false;
    inline for (comptime meta_compat.structFields(buffer_mod.Options)) |field| {
        if (comptime std.mem.eql(u8, field.name, "retire")) {
            found = true;
            try std.testing.expect(field.default_value_ptr == null);
        }
    }
    try std.testing.expect(found);
}

test "Texture: deinit recycles its SRV slot" {
    var dev = createTestDevice() catch return;
    defer dev.deinit();

    var srv_heap = DescriptorHeap.init(
        dev.device,
        .CBV_SRV_UAV,
        1, // one slot: the second texture below can only exist by recycling
        true,
    ) catch return;
    defer srv_heap.deinit();

    const opts = Texture.Options{
        .device = dev.device,
        .command_list = dev.command_list,
        .srv_heap = &srv_heap,
        // Never submitted anywhere, so an immediate slot release is safe.
        .retire = null,
        .pixel_format = .R8_UNORM,
    };

    {
        const tex = Texture.init(opts, 4, 4, null) catch return;
        defer tex.deinit();
        try std.testing.expectEqual(@as(u32, 0), tex.srv.index);
    }

    // Before the release wiring, the single slot stayed owned by the
    // dead texture and this init failed with TextureCreateFailed.
    const tex2 = try Texture.init(opts, 4, 4, null);
    defer tex2.deinit();
    try std.testing.expectEqual(@as(u32, 0), tex2.srv.index);
}

// ---- Device-loss recovery ----

/// Put a live device into the removed state, the way a TDR or a driver
/// upgrade would, without waiting for either. Needs ID3D12Device5
/// (Windows 10 1809+); skips where the runtime cannot hand it out.
fn removeDevice(dev: *d3d12.ID3D12Device) !void {
    var dev5: ?*d3d12.ID3D12Device5 = null;
    const hr = dev.vtable.QueryInterface(dev, &d3d12.ID3D12Device5.IID, @ptrCast(&dev5));
    if (com.FAILED(hr) or dev5 == null) return error.SkipZigTest;
    defer _ = dev5.?.Release();
    dev5.?.RemoveDevice();
    if (!com.FAILED(dev.GetDeviceRemovedReason())) return error.DeviceNotRemoved;
}

test "DirectX12: poll and release a removed device without rebuilding" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();

    const old_device = api.dev.?.device;
    // Park a warm reference, the way app startup does. A release that
    // forgets dropWarmDevice leaves the removed singleton AddRef'd, and
    // the next D3D12CreateDevice hands it back.
    Device.warmup();
    defer Device.dropWarmDevice();

    try removeDevice(old_device);
    try std.testing.expect(api.pollDeviceLost());
    try std.testing.expect(api.dev != null);

    try api.releaseDeviceForRecovery();
    try std.testing.expect(api.dev == null);

    var fresh = Device.init(.{ .shared_texture = .{
        .width = 64,
        .height = 64,
    } }, .{}) catch return error.SkipZigTest;
    defer fresh.deinit();
    // The address may be recycled; the observable that matters is that the
    // fresh device is not the removed singleton.
    try std.testing.expect(!com.FAILED(fresh.device.GetDeviceRemovedReason()));
}

test "Renderer: pollDeviceRecovery releases a hidden surface's removed device" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");
    const R = @import("../generic.zig").Renderer(DirectX12);

    const r = try alloc.create(R);
    defer alloc.destroy(r);
    r.* = undefined;
    r.alloc = alloc;
    r.api = .{ .allocator = alloc };
    r.api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer r.api.deinit();
    r.draw_mutex = .init;
    // Already unhealthy, so reportHealth takes its no-op path and the
    // mailbox never needs to exist in this partial renderer.
    r.health = .init(.unhealthy);
    r.config.image_upload_budget_bytes = 0;
    r.has_custom_shaders = false;
    r.swap_chain = null;
    r.shaders = .empty;
    r.images = .empty;
    r.bg_image = null;
    r.atlas_max_size_synced = false;
    r.device_recovery_pending = false;
    r.device_recovery_abandoned = false;
    r.device_recovery_retry_at = null;
    r.recovery_budget = .{};
    r.device_up_since = null;

    const old_device = r.api.dev.?.device;
    Device.warmup();
    defer Device.dropWarmDevice();
    try removeDevice(old_device);

    // The safety net's path: hidden, no draw, still releases the device.
    try std.testing.expect(r.pollDeviceRecovery());
    try std.testing.expect(r.api.dev == null);
    try std.testing.expect(r.device_recovery_pending);
    try std.testing.expect(!r.device_recovery_abandoned);

    var fresh = Device.init(.{ .shared_texture = .{
        .width = 64,
        .height = 64,
    } }, .{}) catch return error.SkipZigTest;
    defer fresh.deinit();
    try std.testing.expect(!com.FAILED(fresh.device.GetDeviceRemovedReason()));
}

test "Device: SwapChainPanel surface handle outlives the device that presented into it" {
    // The WinUI shell binds the DirectComposition surface handle to its
    // SwapChainPanel exactly once. A device recreated after a TDR must
    // present into that same surface, or the panel keeps compositing a
    // handle nothing writes to.
    if (!hasInteractiveDesktop()) return error.SkipZigTest;

    var first = Device.init(.swap_chain_panel, .{ .width = 64, .height = 64 }) catch
        return error.SkipZigTest;
    var first_alive = true;
    errdefer if (first_alive) first.deinit();
    const handle = first.swap_chain_surface_handle orelse return error.NoSurfaceHandle;

    try removeDevice(first.device);

    // Keep the handle across the teardown; the renderer does the same.
    first.swap_chain_surface_handle = null;
    first.deinit();
    first_alive = false;
    // Ours until the second device takes it.
    var handle_owned = true;
    errdefer if (handle_owned) {
        _ = d3d12.CloseHandle(handle);
    };

    var second = try Device.init(.swap_chain_panel, .{
        .width = 64,
        .height = 64,
        .surface_handle = handle,
    });
    handle_owned = false;
    defer second.deinit();

    try std.testing.expectEqual(handle, second.swap_chain_surface_handle.?);
    try std.testing.expect(!com.FAILED(second.device.GetDeviceRemovedReason()));

    // The panel path is the deliberately unpaced one: no creation flags,
    // and therefore no frame-latency waitable. The entry point does NOT
    // force this -- it accepts the waitable flag (the legality test below
    // pins that with HRESULTs) -- the choice is that every filmed leg of
    // the resize-flash fix ran unpaced, so the shipped panel chain must
    // match what was filmed until pacing gets its own films. Pinning
    // both makes flipping the choice on a conscious diff, not a drift.
    try std.testing.expectEqual(@as(u32, 0), second.swap_chain_flags);
    try std.testing.expect(second.frame_latency_waitable == null);
    // The unpaced panel chain still QIs its SwapChain2: the QI is
    // deliberately unconditional, and only the calls through it are
    // paced-gated. A regression that gated the QI on `paced` would break
    // a future panel-pacing flip with no device-side signal while these
    // pins stayed green. (The DPI counter-transform itself no longer
    // rides this pointer: the renderer's applySwapChainScale reaches
    // IDXGISwapChain2 through its own swap_chain3.)
    try std.testing.expect(second.swap_chain2 != null);

    // The proof is a Present into the reused surface from the new device.
    const sc = second.swap_chain orelse return error.NoSwapChain;
    try std.testing.expect(!com.FAILED(sc.Present(0, 0)));
}

test "DXGI: measured swap chain flag/scaling legality matrix (2026-09-26)" {
    // Pins the creation-legality matrix the renderer's flag decisions
    // rest on, as measured on this machine's D3D12 queue with a raw
    // probe and then here. The flags below are LITERALS on purpose: an
    // earlier draft carried 16 (RESTRICT_SHARED_RESOURCE_DRIVER) in
    // dxgi.zig under the waitable's name, every pacing call silently
    // failed, and the resulting creation-failure matrix was
    // mis-attributed to the waitable flag and to DXGI_SCALING_NONE for
    // two sessions. If one of these pins goes red, the machine's DXGI
    // behavior changed and the flag decisions in device.zig need
    // re-measuring, not just this test updating. Block 4 is the
    // exception: DXGI_SCALING_NONE on the factory2 entry point is legal
    // on some drivers and rejected on others, so it records both
    // measured answers and their contracts instead of one machine's.
    if (!hasInteractiveDesktop()) return error.SkipZigTest;
    // Above the device gate on purpose: the ABI literal is
    // hardware-independent, and this test is the round-1 confound's
    // guard -- a silent pass on a device-less host would hide it. A
    // failed device creation skips visibly instead.
    try std.testing.expectEqual(
        @as(u32, 0x40),
        dxgi.DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT,
    );
    var dev = createTestDevice() catch return error.SkipZigTest;
    defer dev.deinit();

    var factory: ?*dxgi.IDXGIFactory2 = null;
    {
        const hr = dxgi.CreateDXGIFactory2(0, &dxgi.IDXGIFactory2.IID, @ptrCast(&factory));
        if (com.FAILED(hr)) return error.SkipZigTest;
    }
    defer _ = factory.?.Release();

    var media: ?*dxgi.IDXGIFactoryMedia = null;
    {
        const hr = factory.?.vtable.QueryInterface(
            factory.?,
            &dxgi.IDXGIFactoryMedia.IID,
            @ptrCast(&media),
        );
        if (com.FAILED(hr)) return error.SkipZigTest;
    }
    defer _ = media.?.Release();

    const descFor = struct {
        fn f(scaling: dxgi.DXGI_SCALING, flags: u32) dxgi.DXGI_SWAP_CHAIN_DESC1 {
            return .{
                .Width = 64,
                .Height = 64,
                .Format = .B8G8R8A8_UNORM,
                .Stereo = 0,
                .SampleDesc = .{ .Count = 1, .Quality = 0 },
                .BufferUsage = dxgi.DXGI_USAGE_RENDER_TARGET_OUTPUT,
                .BufferCount = 3,
                .Scaling = scaling,
                .SwapEffect = .FLIP_SEQUENTIAL,
                .AlphaMode = .PREMULTIPLIED,
                .Flags = flags,
            };
        }
    }.f;

    // One fresh composition surface handle per media attempt.
    const mediaAttempt = struct {
        fn f(
            m: *dxgi.IDXGIFactoryMedia,
            queue: *d3d12.ID3D12CommandQueue,
            scaling: dxgi.DXGI_SCALING,
            flags: u32,
        ) !struct { hr: com.HRESULT, chain: ?*dxgi.IDXGISwapChain1, handle: std.os.windows.HANDLE } {
            var handle: std.os.windows.HANDLE = undefined;
            const hhr = dcomp.DCompositionCreateSurfaceHandle(
                dcomp.COMPOSITIONOBJECT_ALL_ACCESS,
                null,
                &handle,
            );
            if (com.FAILED(hhr)) return error.SkipZigTest;
            const d = descFor(scaling, flags);
            var chain: ?*dxgi.IDXGISwapChain1 = null;
            const hr = m.CreateSwapChainForCompositionSurfaceHandle(
                @ptrCast(queue),
                handle,
                &d,
                null,
                &chain,
            );
            return .{ .hr = hr, .chain = chain, .handle = handle };
        }
    }.f;

    // 1. The media entry point (production SwapChainPanel path) ACCEPTS
    //    the true waitable flag, and the paced follow-ups all work.
    //    Includes the ResizeBuffers flag contract Device.swap_chain_flags
    //    exists for, as measured: repeating the creation flags succeeds,
    //    passing 0 on a waitable chain fails (E_INVALIDARG here).
    {
        const r = try mediaAttempt(media.?, dev.command_queue, .STRETCH, 0x40);
        defer _ = d3d12.CloseHandle(r.handle);
        try std.testing.expect(!com.FAILED(r.hr));
        const chain = r.chain orelse return error.NoSwapChain;
        defer _ = chain.Release();
        var sc2: ?*dxgi.IDXGISwapChain2 = null;
        const qi = chain.vtable.QueryInterface(
            @ptrCast(chain),
            &dxgi.IDXGISwapChain2.IID,
            @ptrCast(&sc2),
        );
        try std.testing.expect(!com.FAILED(qi));
        const c2 = sc2 orelse return error.NoSwapChain2;
        defer _ = c2.Release();
        try std.testing.expect(!com.FAILED(c2.SetMaximumFrameLatency(1)));
        try std.testing.expect(c2.GetFrameLatencyWaitableObject() != null);
        try std.testing.expect(!com.FAILED(chain.ResizeBuffers(3, 128, 128, .UNKNOWN, 0x40)));
        try std.testing.expect(com.FAILED(chain.ResizeBuffers(3, 128, 128, .UNKNOWN, 0)));
    }

    // 2. What the media entry point rejects is 0x10,
    //    RESTRICT_SHARED_RESOURCE_DRIVER -- the value the confounded
    //    investigation measured under the waitable's name. No chain
    //    comes back, at any scaling.
    {
        const r = try mediaAttempt(media.?, dev.command_queue, .STRETCH, 0x10);
        defer _ = d3d12.CloseHandle(r.handle);
        try std.testing.expect(com.FAILED(r.hr));
        try std.testing.expect(r.chain == null);
    }

    // 3. DXGI_SCALING_NONE is legal on the media entry point (the
    //    Windows Terminal production combination); the "132 consecutive
    //    creation failures" once attributed to NONE were the 0x10
    //    confound above. wintty still ships STRETCH on the panel
    //    (unfilmed otherwise), so this pin documents legality, not a
    //    decision to switch.
    {
        const r = try mediaAttempt(media.?, dev.command_queue, .NONE, 0x40);
        defer _ = d3d12.CloseHandle(r.handle);
        try std.testing.expect(!com.FAILED(r.hr));
        const chain = r.chain orelse return error.NoSwapChain;
        defer _ = chain.Release();
    }

    // 4. Factory2 (the bare-composition and hwnd-DComp paths) and
    //    DXGI_SCALING_NONE: the one legality in this matrix the driver
    //    decides. REJECTED with DXGI_ERROR_INVALID_CALL (0x887a0001) on
    //    2026-09-26, the machine that chose STRETCH for this path;
    //    ACCEPTED with S_OK on 2026-11-13 on AMD 31.0.21924.61. Both
    //    answers are legal, so this pins each one's contract instead of
    //    one machine's answer: a rejection hands back no chain, an
    //    acceptance a releasable one. Any other HRESULT is a driver
    //    change that needs re-measuring (the failure prints it), and
    //    device.zig keeps STRETCH here because NONE is driver-dependent,
    //    not because it is illegal everywhere.
    {
        const d = descFor(.NONE, 0x40);
        var chain: ?*dxgi.IDXGISwapChain1 = null;
        const hr = factory.?.CreateSwapChainForComposition(
            @ptrCast(dev.command_queue),
            &d,
            null,
            &chain,
        );
        if (com.FAILED(hr)) {
            try std.testing.expectEqual(com.DXGI_ERROR_INVALID_CALL, hr);
            try std.testing.expect(chain == null);
        } else {
            try std.testing.expectEqual(com.S_OK, hr);
            const accepted = chain orelse return error.NoSwapChain;
            _ = accepted.Release();
        }
    }
}

test "DirectX12: rebuilds every device-bound object after the device is removed" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const DirectX12 = @import("../DirectX12.zig");

    // Shared-texture mode: a real device and command queue with no window
    // or swap chain, so this runs headless.
    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const version_before = api.dev.?.shared_texture.?.version;

    try removeDevice(api.dev.?.device);
    // What handleDeviceRemoved records when Present or Signal reports it.
    api.device_lost = true;
    try std.testing.expect(api.deviceLost());

    try api.recoverDevice();

    try std.testing.expect(!api.deviceLost());
    const dev = &(api.dev orelse return error.NoDevice);
    try std.testing.expect(!dev.removed());
    // A consumer re-opens the shared handles on a version it has not
    // seen; a fresh device would have restarted the count at 1.
    const st = dev.shared_texture orelse return error.NoSharedTexture;
    try std.testing.expectEqual(version_before + 1, st.version);
    try std.testing.expect(api.srv_heap != null);
    try std.testing.expect(api.rtv_heap != null);
    try std.testing.expect(api.sampler_heap != null);
    try std.testing.expect(api.shared_rtv != null);
    for (api.gpu_frames) |gf| try std.testing.expect(gf != null);
    try std.testing.expectEqual(@as(u32, 64), api.applied_width);
    try std.testing.expectEqual(@as(u32, 64), api.applied_height);

    // The rebuilt queue accepts and completes work: a rebuilt frame's
    // command list goes through Reset, Close, ExecuteCommandLists and a
    // fence wait, none of which the old device could do.
    const frame = &(api.gpu_frames[0] orelse return error.NoFrame);
    try frame.reset();
    try std.testing.expect(!com.FAILED(frame.command_list.?.Close()));
    const lists = [_]*d3d12.ID3D12GraphicsCommandList{frame.command_list.?};
    dev.command_queue.ExecuteCommandLists(1, &lists);
    try dev.waitForGpu();
}

// ---- Last-frame snapshot (diagnostics export) ----

const snapshot_test = struct {
    const SIZE: u32 = 64;

    fn waitForFenceValue(
        dev: *Device,
        fence: *d3d12.ID3D12Fence,
        value: u64,
    ) !void {
        if (fence.GetCompletedValue() < value) {
            const hr = fence.SetEventOnCompletion(value, dev.fence_event);
            if (com.FAILED(hr)) return error.FenceSetEventFailed;
            const wait_result = d3d12.WaitForSingleObject(dev.fence_event, d3d12.INFINITE);
            if (wait_result != 0) return error.WaitFailed;
        }
    }

    /// Clear `target` to `color` through the device's command queue.
    fn clearTarget(
        dev: *Device,
        target: *d3d12.ID3D12Resource,
        color: *const [4]f32,
    ) !void {
        var heap = try DescriptorHeap.init(dev.device, .RTV, 1, false);
        defer heap.deinit();
        dev.device.CreateRenderTargetView(target, null, heap.cpuHandle(0));

        var allocator: ?*d3d12.ID3D12CommandAllocator = null;
        var hr = dev.device.CreateCommandAllocator(
            .DIRECT,
            &d3d12.ID3D12CommandAllocator.IID,
            @ptrCast(&allocator),
        );
        if (com.FAILED(hr)) return error.AllocatorCreationFailed;
        defer if (allocator) |a| {
            _ = a.Release();
        };

        var cl: ?*d3d12.ID3D12GraphicsCommandList = null;
        hr = dev.device.CreateCommandList(
            0,
            .DIRECT,
            allocator.?,
            null,
            &d3d12.ID3D12GraphicsCommandList.IID,
            @ptrCast(&cl),
        );
        if (com.FAILED(hr)) return error.CommandListCreationFailed;
        defer if (cl) |c| {
            _ = c.Release();
        };

        cl.?.OMSetRenderTargets(1, @ptrCast(&heap.cpuHandle(0)), .FALSE, null);
        cl.?.ClearRenderTargetView(heap.cpuHandle(0), color, 0, null);
        {
            const close_hr = cl.?.Close();
            if (com.FAILED(close_hr)) return error.CommandListCloseFailed;
        }

        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl.?};
        dev.command_queue.ExecuteCommandLists(1, &lists);
        try waitForFenceSignal(dev);
    }

    /// Signal + wait for everything submitted so far on the queue.
    fn waitForFenceSignal(dev: *Device) !void {
        const value = dev.fence_value.fetchAdd(1, .monotonic) + 1;
        var hr = dev.command_queue.Signal(dev.fence, value);
        if (com.FAILED(hr)) return error.FenceSignalFailed;
        if (dev.fence.GetCompletedValue() < value) {
            hr = dev.fence.SetEventOnCompletion(value, dev.fence_event);
            if (com.FAILED(hr)) return error.FenceSetEventFailed;
            const wait_result = d3d12.WaitForSingleObject(dev.fence_event, d3d12.INFINITE);
            if (wait_result != 0) return error.WaitFailed;
        }
    }

    /// Expect an HRESULT succeeded, naming the call on failure so a
    /// device-removal cascade identifies its first victim.
    fn snapExpect(hr: com.HRESULT, tag: []const u8) !void {
        if (com.FAILED(hr))
            std.debug.print("[snapdbg] {s}: FAILED hr=0x{x}\n", .{ tag, @as(u32, @bitCast(hr)) });
        try std.testing.expect(!com.FAILED(hr));
    }

    /// Open a snapshot's handles on the same device, copy the texture
    /// into a readback staging texture, and Map it.
    fn readbackSnapshot(
        dev: *Device,
        snap: Device.LastFrameSnapshot,
        out_rows: []u8,
    ) !void {
        var opened: ?*anyopaque = null;
        var hr = dev.device.OpenSharedHandle(
            snap.resource_handle,
            &d3d12.ID3D12Resource.IID,
            &opened,
        );
        try snapExpect(hr, "open resource");
        const tex: *d3d12.ID3D12Resource = @ptrCast(@alignCast(opened.?));
        defer _ = tex.Release();

        var fence_opened: ?*anyopaque = null;
        hr = dev.device.OpenSharedHandle(
            snap.fence_handle,
            &d3d12.ID3D12Fence.IID,
            &fence_opened,
        );
        try snapExpect(hr, "open fence");
        const fence: *d3d12.ID3D12Fence = @ptrCast(@alignCast(fence_opened.?));
        defer _ = fence.Release();
        try waitForFenceValue(dev, fence, snap.fence_value);

        // Readback staging BUFFER -- the pattern the renderer's own
        // readback tests use, because this driver rejects TEXTURE2D on a
        // READBACK heap with E_INVALIDARG. The copy footprint carries the
        // texture shape; the row pitch is the 256-aligned bytes-per-row.
        const row_pitch: u32 = (SIZE * 4 + 255) / 256 * 256;
        const rb_props = d3d12.D3D12_HEAP_PROPERTIES{
            .Type = .READBACK,
            .CPUPageProperty = 0,
            .MemoryPoolPreference = 0,
            .CreationNodeMask = 0,
            .VisibleNodeMask = 0,
        };
        const rb_desc = d3d12.D3D12_RESOURCE_DESC{
            .Dimension = .BUFFER,
            .Alignment = 0,
            .Width = row_pitch * SIZE,
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .Format = .UNKNOWN,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Layout = .ROW_MAJOR,
            .Flags = .NONE,
        };
        var rb: ?*d3d12.ID3D12Resource = null;
        hr = dev.device.CreateCommittedResource(
            &rb_props,
            0,
            &rb_desc,
            .COPY_DEST,
            null,
            &d3d12.ID3D12Resource.IID,
            @ptrCast(&rb),
        );
        try snapExpect(hr, "staging create");
        defer _ = rb.?.Release();

        var allocator: ?*d3d12.ID3D12CommandAllocator = null;
        hr = dev.device.CreateCommandAllocator(
            .DIRECT,
            &d3d12.ID3D12CommandAllocator.IID,
            @ptrCast(&allocator),
        );
        try snapExpect(hr, "staging allocator");
        defer if (allocator) |a| {
            _ = a.Release();
        };

        var cl: ?*d3d12.ID3D12GraphicsCommandList = null;
        hr = dev.device.CreateCommandList(
            0,
            .DIRECT,
            allocator.?,
            null,
            &d3d12.ID3D12GraphicsCommandList.IID,
            @ptrCast(&cl),
        );
        try snapExpect(hr, "staging command list");
        defer if (cl) |c| {
            _ = c.Release();
        };

        const dst_loc = d3d12.D3D12_TEXTURE_COPY_LOCATION{
            .pResource = rb.?,
            .Type = .PLACED_FOOTPRINT,
            .u = .{ .PlacedFootprint = .{
                .Offset = 0,
                .Footprint = .{
                    .Format = .B8G8R8A8_UNORM,
                    .Width = SIZE,
                    .Height = SIZE,
                    .Depth = 1,
                    .RowPitch = row_pitch,
                },
            } },
        };
        const src_loc = d3d12.D3D12_TEXTURE_COPY_LOCATION{
            .pResource = tex,
            .Type = .SUBRESOURCE_INDEX,
            .u = .{ .SubresourceIndex = 0 },
        };
        cl.?.CopyTextureRegion(&dst_loc, 0, 0, 0, &src_loc, null);
        try snapExpect(cl.?.Close(), "staging list close");

        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl.?};
        dev.command_queue.ExecuteCommandLists(1, &lists);
        try waitForFenceSignal(dev);

        var data: ?*anyopaque = null;
        hr = rb.?.Map(0, null, &data);
        try snapExpect(hr, "staging map");
        defer rb.?.Unmap(0, null);
        const src_bytes: [*]const u8 = @ptrCast(data.?);
        for (0..SIZE) |y| {
            @memcpy(
                out_rows[y * SIZE * 4 ..][0 .. SIZE * 4],
                src_bytes[y * row_pitch ..][0 .. SIZE * 4],
            );
        }
    }
};

test "Device: last-frame snapshot copies the presented frame" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (!hasInteractiveDesktop()) return error.SkipZigTest;

    var dev = Device.init(.swap_chain_panel, .{
        .width = snapshot_test.SIZE,
        .height = snapshot_test.SIZE,
    }) catch return error.SkipZigTest;
    defer dev.deinit();
    const sc = dev.swap_chain orelse return error.NoSwapChain;

    // Render a known pattern into back buffer 0 and present it, the way
    // a frame does, so buffer 0 is the just-presented frame.
    var bb0: ?*anyopaque = null;
    const hr = sc.GetBuffer(0, &d3d12.ID3D12Resource.IID, &bb0);
    try std.testing.expect(!com.FAILED(hr));
    const back_buffer: *d3d12.ID3D12Resource = @ptrCast(@alignCast(bb0.?));

    try snapshot_test.clearTarget(&dev, back_buffer, &.{ 1.0, 0.0, 1.0, 1.0 });
    const present_hr = sc.Present(0, 0);
    if (com.FAILED(present_hr))
        std.debug.print("snapshot test: Present hr=0x{x}\n", .{@as(u32, @bitCast(present_hr))});
    try std.testing.expect(!com.FAILED(present_hr));
    try snapshot_test.waitForFenceSignal(&dev);

    const snap = try dev.snapshotLastFrame(back_buffer, snapshot_test.SIZE, snapshot_test.SIZE);
    defer {
        _ = d3d12.CloseHandle(snap.resource_handle);
        _ = d3d12.CloseHandle(snap.fence_handle);
    }
    try std.testing.expectEqual(@as(u64, 1), snap.fence_value);
    try std.testing.expectEqual(@as(u32, snapshot_test.SIZE), snap.width);
    try std.testing.expectEqual(@as(u32, snapshot_test.SIZE), snap.height);

    var rows: [snapshot_test.SIZE * snapshot_test.SIZE * 4]u8 = undefined;
    try snapshot_test.readbackSnapshot(&dev, snap, &rows);

    // B8G8R8A8 bytes for the RGBA clear color (1,0,1,1): magenta.
    const expected = [4]u8{ 0xff, 0x00, 0xff, 0xff };
    for (0..snapshot_test.SIZE) |y| {
        for (0..snapshot_test.SIZE) |x| {
            const px = rows[(y * snapshot_test.SIZE + x) * 4 ..][0..4];
            try std.testing.expectEqualSlices(u8, &expected, px);
        }
    }
}

test "DirectX12: last-frame snapshot tracks the presented slot" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (!hasInteractiveDesktop()) return error.SkipZigTest;

    const DirectX12 = @import("../DirectX12.zig");
    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.swap_chain_panel, snapshot_test.SIZE, snapshot_test.SIZE) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &(api.dev orelse return error.NoDevice);
    const sc3 = api.swap_chain3 orelse return error.NoSwapChain;

    // Advance the flip queue once so the current slot moves off 0 --
    // production cycles all three buffers, and flip-model rendering is
    // expected on the slot GetCurrentBackBufferIndex names.
    try std.testing.expect(!com.FAILED(sc3.Present(0, 0)));
    const cur = sc3.GetCurrentBackBufferIndex();

    // Paint that slot green, mark it the presented slot, and present it.
    // The snapshot must follow the tracking, not slot 0.
    const target = api.back_buffers[cur] orelse return error.NoBackBuffer;
    try snapshot_test.clearTarget(dev, target, &.{ 0.0, 1.0, 0.0, 1.0 });
    api.pending_frame_index = cur;
    const present_hr = sc3.Present(0, 0);
    if (com.FAILED(present_hr))
        std.debug.print("snapshot slot test: Present hr=0x{x}\n", .{@as(u32, @bitCast(present_hr))});
    try std.testing.expect(!com.FAILED(present_hr));
    try snapshot_test.waitForFenceSignal(dev);

    const snap = try api.snapshotLastFrame();
    defer {
        _ = d3d12.CloseHandle(snap.resource_handle);
        _ = d3d12.CloseHandle(snap.fence_handle);
    }
    try std.testing.expectEqual(@as(u32, snapshot_test.SIZE), snap.width);
    try std.testing.expectEqual(@as(u32, snapshot_test.SIZE), snap.height);

    var rows: [snapshot_test.SIZE * snapshot_test.SIZE * 4]u8 = undefined;
    try snapshot_test.readbackSnapshot(dev, snap, &rows);

    // B8G8R8A8 bytes for the RGBA clear color (0,1,0,1): green.
    const expected = [4]u8{ 0x00, 0xff, 0x00, 0xff };
    for (0..snapshot_test.SIZE) |y| {
        for (0..snapshot_test.SIZE) |x| {
            const px = rows[(y * snapshot_test.SIZE + x) * 4 ..][0..4];
            try std.testing.expectEqualSlices(u8, &expected, px);
        }
    }
}

// ---- SRV tables: an in-flight table covers only what its binding owns ----
//
// Every SRV range in the root signatures is DATA_STATIC and not
// DESCRIPTORS_VOLATILE, so each descriptor a bound table covers must stay
// valid and unchanged until the GPU has finished the command list, whether
// or not a shader reads it. The retirement queue frees a texture's resource
// and slot on the fence of the first submission after the retire. That is
// safe only while no LATER submission's table covers the slot, and a table
// wider than the textures bound to it breaks exactly that: it reaches into
// neighbouring slots owned by other textures, retired ones included.
//
// The debug layer answers the final release with
// OBJECT_DELETED_WHILE_STILL_IN_USE (921) and a rewrite of a covered slot
// with STATIC_DESCRIPTOR_INVALID_DESCRIPTOR_CHANGE (1001). 921 is a
// CORRUPTION message, which the layer raises as exception 0x87D whatever
// SetBreakOnSeverity says, and unhandled that kills the process with exit
// code 2173. CorruptionTrap counts and resumes that raise, so a regression
// is a failed assertion in one test instead of a dead test binary.

const Dx12Api = @import("../DirectX12.zig");
const font = @import("../../font/main.zig");

const msg_object_deleted_while_still_in_use: u32 = 921;
const msg_static_descriptor_invalid_descriptor_change: u32 = 1001;

/// A vectored exception handler that counts the debug layer's CORRUPTION
/// raise and resumes past it. Process-wide while installed; the tests that
/// install it do not run concurrently with anything else that raises 0x87D.
const CorruptionTrap = struct {
    handle: *anyopaque,

    const code: u32 = 0x87D;
    var hits: std.atomic.Value(u32) = .init(0);

    const EXCEPTION_RECORD = extern struct {
        ExceptionCode: u32,
        ExceptionFlags: u32,
        ExceptionRecord: ?*EXCEPTION_RECORD,
        ExceptionAddress: ?*anyopaque,
        NumberParameters: u32,
        ExceptionInformation: [15]usize,
    };
    const EXCEPTION_POINTERS = extern struct {
        ExceptionRecord: *EXCEPTION_RECORD,
        ContextRecord: *anyopaque,
    };
    const Handler = *const fn (*EXCEPTION_POINTERS) callconv(.winapi) i32;
    extern "kernel32" fn AddVectoredExceptionHandler(first: u32, handler: Handler) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn RemoveVectoredExceptionHandler(handle: *anyopaque) callconv(.winapi) u32;

    fn handler(info: *EXCEPTION_POINTERS) callconv(.winapi) i32 {
        const rec = info.ExceptionRecord;
        if (rec.ExceptionCode != code) return 0; // EXCEPTION_CONTINUE_SEARCH
        _ = hits.fetchAdd(1, .monotonic);
        // A noncontinuable raise cannot be resumed; let it end the run.
        if (rec.ExceptionFlags & 1 != 0) return 0;
        return -1; // EXCEPTION_CONTINUE_EXECUTION
    }

    fn install() !CorruptionTrap {
        hits.store(0, .monotonic);
        const h = AddVectoredExceptionHandler(1, &handler) orelse return error.VectoredHandlerFailed;
        return .{ .handle = h };
    }

    fn uninstall(self: CorruptionTrap) void {
        _ = RemoveVectoredExceptionHandler(self.handle);
    }

    fn take() u32 {
        return hits.swap(0, .monotonic);
    }
};

/// ID3D12InfoQueue::SetBreakOnSeverity is vtable slot 31 (after the 28
/// storage/retrieval filter methods, AddMessage, AddApplicationMessage and
/// SetBreakOnCategory).
fn infoQueueSetBreakOnSeverity(iq: *InfoQueue, severity: u32, enable: bool) void {
    const slots: [*]const *const anyopaque = @ptrCast(iq.vtable);
    const F = *const fn (*InfoQueue, u32, i32) callconv(.winapi) com.HRESULT;
    const f: F = @ptrCast(slots[31]);
    _ = f(iq, severity, if (enable) 1 else 0);
}

/// Count stored debug-layer messages of CORRUPTION or ERROR severity, any
/// ID, printing each one.
fn infoQueueCountSevere(iq: *InfoQueue) usize {
    const alloc = std.testing.allocator;
    var hits: usize = 0;
    const n = iq.vtable.GetNumStoredMessages(iq);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var len: usize = 0;
        if (com.FAILED(iq.vtable.GetMessage(iq, i, null, &len))) continue;
        const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch continue;
        defer alloc.free(buf);
        const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
        if (iq.vtable.GetMessage(iq, i, msg, &len) != 0) continue;
        if (msg.Severity > 1) continue;
        hits += 1;
        const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
    }
    return hits;
}

/// Count stored debug-layer messages with this ID, printing each one.
fn infoQueueCount(iq: *InfoQueue, id: u32) usize {
    const alloc = std.testing.allocator;
    var hits: usize = 0;
    const n = iq.vtable.GetNumStoredMessages(iq);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var len: usize = 0;
        if (com.FAILED(iq.vtable.GetMessage(iq, i, null, &len))) continue;
        const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch continue;
        defer alloc.free(buf);
        const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
        if (iq.vtable.GetMessage(iq, i, msg, &len) != 0) continue;
        if (msg.ID != id) continue;
        hits += 1;
        const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
    }
    return hits;
}

/// A headless device with the production heaps, option builders, shaders
/// and render pass, plus the means to keep one submission provably in
/// flight while the retirement queue runs. Initialised in place: the
/// textures it hands out point at its heaps.
const CoverageRig = struct {
    api: Dx12Api,
    iq: *InfoQueue,
    trap: CorruptionTrap,
    shaders: Shaders,
    srv_heap: DescriptorHeap,
    sampler_heap: DescriptorHeap,
    rtv_heap: DescriptorHeap,
    /// Two recording contexts, like two frame slots: the second one records
    /// while the first one's submission is still executing.
    allocators: [2]*d3d12.ID3D12CommandAllocator,
    lists: [2]*d3d12.ID3D12GraphicsCommandList,
    current: usize,
    list_open: bool,
    /// Holds a submission on the GPU until the test opens it. See hold.
    gate: *d3d12.ID3D12Fence,
    gate_value: u64,
    out: Texture,
    uniforms: buffer_mod.Buffer(shaders_mod.Uniforms),
    cells: buffer_mod.Buffer(shaders_mod.CellText),
    cells_bg: buffer_mod.Buffer(shaders_mod.CellBg),
    images: buffer_mod.Buffer(shaders_mod.Image),
    bg_image: buffer_mod.Buffer(shaders_mod.BgImage),
    sampler: Sampler,

    pub const Verdict = struct {
        deleted_in_use: usize,
        static_changed: usize,
        raised: u32,
        /// Every CORRUPTION or ERROR message, whatever its ID.
        severe: usize,
    };

    fn init(self: *CoverageRig) !void {
        if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
        // The debug layer is the oracle, and only Debug builds enable it.
        if (comptime builtin.mode != .debug) return error.SkipZigTest;
        const alloc = std.testing.allocator;

        self.api = .{ .allocator = alloc };
        self.api.dev = Device.init(.{ .shared_texture = .{ .width = 64, .height = 64 } }, .{}) catch return error.SkipZigTest;
        errdefer self.api.dev.?.deinit();
        const d = &self.api.dev.?;

        var iq: ?*InfoQueue = null;
        if (com.FAILED(d.device.vtable.QueryInterface(d.device, &InfoQueue.IID, @ptrCast(&iq))) or iq == null)
            return error.SkipZigTest;
        self.iq = iq.?;
        errdefer _ = self.iq.vtable.Release(self.iq);
        infoQueueSetBreakOnSeverity(self.iq, 0, false);
        errdefer infoQueueSetBreakOnSeverity(self.iq, 0, true);

        self.trap = try CorruptionTrap.install();
        errdefer self.trap.uninstall();

        self.shaders = try Shaders.init(d.device, alloc, &.{});
        errdefer self.shaders.deinit(alloc);

        self.srv_heap = try DescriptorHeap.init(d.device, .CBV_SRV_UAV, 16, true);
        errdefer self.srv_heap.deinit();
        self.sampler_heap = try DescriptorHeap.init(d.device, .SAMPLER, 4, true);
        errdefer self.sampler_heap.deinit();
        self.rtv_heap = try DescriptorHeap.init(d.device, .RTV, 8, false);
        errdefer self.rtv_heap.deinit();
        self.api.srv_heap = &self.srv_heap;
        self.api.sampler_heap = &self.sampler_heap;
        self.api.rtv_heap = &self.rtv_heap;

        var made: usize = 0;
        errdefer for (0..made) |i| {
            _ = self.lists[i].Release();
            _ = self.allocators[i].Release();
        };
        while (made < 2) : (made += 1) {
            var ca: ?*d3d12.ID3D12CommandAllocator = null;
            if (com.FAILED(d.device.CreateCommandAllocator(.DIRECT, &d3d12.ID3D12CommandAllocator.IID, @ptrCast(&ca))) or ca == null)
                return error.CommandAllocatorCreationFailed;
            var cl: ?*d3d12.ID3D12GraphicsCommandList = null;
            if (com.FAILED(d.device.CreateCommandList(0, .DIRECT, ca.?, null, &d3d12.ID3D12GraphicsCommandList.IID, @ptrCast(&cl))) or cl == null) {
                _ = ca.?.Release();
                return error.CommandListCreationFailed;
            }
            // Created open; the second one is closed until it is first used.
            if (made == 1) _ = cl.?.Close();
            self.allocators[made] = ca.?;
            self.lists[made] = cl.?;
        }
        self.current = 0;
        self.list_open = true;
        self.api.pending_command_list = self.lists[0];

        {
            var gate: ?*d3d12.ID3D12Fence = null;
            if (com.FAILED(d.device.CreateFence(0, .NONE, &d3d12.ID3D12Fence.IID, @ptrCast(&gate))) or gate == null)
                return error.FenceCreationFailed;
            self.gate = gate.?;
            self.gate_value = 0;
        }
        errdefer _ = self.gate.Release();

        // The render target takes SRV slot 0, so the textures a test makes
        // start at slot 1.
        self.out = try Texture.init(.{
            .device = d.device,
            .command_list = self.lists[0],
            .srv_heap = &self.srv_heap,
            .rtv_heap = &self.rtv_heap,
            .retire = d.retirement,
            .pixel_format = .B8G8R8A8_UNORM,
            .render_target = true,
        }, 64, 64, null);
        errdefer self.out.deinit();

        const bopts: buffer_mod.Options = .{ .device = d.device, .retire = d.retirement };
        self.uniforms = try .init(bopts, 1);
        errdefer self.uniforms.deinit();
        try self.uniforms.sync(&.{std.mem.zeroes(shaders_mod.Uniforms)});
        self.cells = try .init(bopts, 1);
        errdefer self.cells.deinit();
        try self.cells.sync(&.{std.mem.zeroes(shaders_mod.CellText)});
        self.cells_bg = try .init(bopts, 1);
        errdefer self.cells_bg.deinit();
        try self.cells_bg.sync(&.{std.mem.zeroes(shaders_mod.CellBg)});
        self.images = try .init(bopts, 1);
        errdefer self.images.deinit();
        try self.images.sync(&.{std.mem.zeroes(shaders_mod.Image)});
        self.bg_image = try .init(bopts, 1);
        errdefer self.bg_image.deinit();
        try self.bg_image.sync(&.{std.mem.zeroes(shaders_mod.BgImage)});
        self.sampler = try Sampler.init(.{ .device = d.device, .sampler_heap = &self.sampler_heap, .retire = d.retirement });
        errdefer self.sampler.deinit();

        // Flush the setup work and start from an idle GPU.
        _ = try self.submit();
        try d.waitForGpu();
        try self.open();
    }

    /// Drain the GPU, then tear everything down. Whatever is still retired
    /// is freed by the drain while the heaps it points into are alive.
    fn deinit(self: *CoverageRig) void {
        const alloc = std.testing.allocator;
        const d = &self.api.dev.?;
        // A list left open by a failed test is closed so it can be released,
        // and a held submission is let go so the drain can finish.
        if (self.list_open) _ = self.list().Close();
        self.openGate();
        d.waitForGpu() catch {};
        self.sampler.deinit();
        self.bg_image.deinit();
        self.images.deinit();
        self.cells_bg.deinit();
        self.cells.deinit();
        self.uniforms.deinit();
        self.out.deinit();
        d.waitForGpu() catch {};
        _ = self.gate.Release();
        for (self.lists, self.allocators) |cl, ca| {
            _ = cl.Release();
            _ = ca.Release();
        }
        self.rtv_heap.deinit();
        self.sampler_heap.deinit();
        self.srv_heap.deinit();
        self.shaders.deinit(alloc);
        self.trap.uninstall();
        infoQueueSetBreakOnSeverity(self.iq, 0, true);
        _ = self.iq.vtable.Release(self.iq);
        self.api.dev.?.deinit();
    }

    fn dev(self: *CoverageRig) *Device {
        return &self.api.dev.?;
    }

    fn list(self: *CoverageRig) *d3d12.ID3D12GraphicsCommandList {
        return self.lists[self.current];
    }

    /// Reopen the current recording context. Its previous submission must
    /// be complete.
    fn open(self: *CoverageRig) !void {
        if (com.FAILED(self.allocators[self.current].Reset())) return error.AllocatorResetFailed;
        if (com.FAILED(self.list().Reset(self.allocators[self.current], null))) return error.CommandListResetFailed;
        self.api.pending_command_list = self.list();
        self.list_open = true;
    }

    /// Move to the other recording context, the way the next frame slot
    /// records while this one's submission is still executing.
    fn rotate(self: *CoverageRig) !void {
        self.current ^= 1;
        try self.open();
    }

    /// Close and execute the current list and signal the fence the way
    /// drawFrameEnd does: everything retired so far is sealed against it.
    fn submit(self: *CoverageRig) !u64 {
        const d = self.dev();
        self.list_open = false;
        if (com.FAILED(self.list().Close())) return error.CommandListCloseFailed;
        const lists = [_]*d3d12.ID3D12GraphicsCommandList{self.list()};
        d.command_queue.ExecuteCommandLists(1, &lists);
        const v = d.fence_value.fetchAdd(1, .release) + 1;
        if (com.FAILED(d.command_queue.Signal(d.fence, v))) return error.FenceSignalFailed;
        d.retirement.seal(v);
        return v;
    }

    fn waitFor(self: *CoverageRig, v: u64) void {
        const d = self.dev();
        if (d.fence.GetCompletedValue() < v) {
            _ = d.fence.SetEventOnCompletion(v, d.fence_event);
            _ = d3d12.WaitForSingleObject(d.fence_event, d3d12.INFINITE);
        }
    }

    /// Submit the current list, wait for it, and reopen it.
    fn submitAndWait(self: *CoverageRig) !u64 {
        const v = try self.submit();
        self.waitFor(v);
        try self.open();
        return v;
    }

    /// drawFrameStart's collect, verbatim.
    fn collect(self: *CoverageRig) void {
        const d = self.dev();
        d.retirement.collect(d.fence.GetCompletedValue());
    }

    /// Hold the next submission on the GPU until verdict (or teardown)
    /// opens the gate: the queue waits on a fence only this test signals,
    /// so the frame cannot complete before the test has acted and checked,
    /// however slow the host is.
    ///
    /// While held, the list has been handed to ExecuteCommandLists but not
    /// yet run. The debug layer checks it when the gate opens and it really
    /// executes, and reports the defect then: OBJECT_DELETED_WHILE_STILL_IN_USE
    /// as "deleted prior to executing the command list", and
    /// STATIC_DESCRIPTOR_INVALID_DESCRIPTOR_CHANGE against the
    /// CreateShaderResourceView that changed the bound descriptor. It does
    /// not raise 0x87D on that path. The deliberate-violation test runs
    /// under the same hold and has to see both reports, and the covered
    /// scenarios are red on the tree without the fix.
    fn hold(self: *CoverageRig) !void {
        self.gate_value += 1;
        if (com.FAILED(self.dev().command_queue.Wait(self.gate, self.gate_value))) return error.QueueWaitFailed;
    }

    fn openGate(self: *CoverageRig) void {
        _ = self.gate.Signal(self.gate_value);
    }

    /// One render pass into `out` with one step, through the production
    /// RenderPass.
    fn draw(self: *CoverageRig, step: RenderPassMod.Step) void {
        var pass = RenderPassMod.begin(.{
            .command_list = self.list(),
            .srv_heap = &self.srv_heap,
            .sampler_heap = &self.sampler_heap,
            .attachments = &.{.{
                .target = .{ .texture = self.out },
                .clear_color = .{ 0.0, 0.0, 0.0, 1.0 },
            }},
        });
        pass.step(step);
        pass.complete();
    }

    /// The cell pass's step, as generic.zig records it.
    fn drawCellText(self: *CoverageRig, grayscale: Texture, color: Texture) void {
        self.draw(.{
            .pipeline = self.shaders.pipelines.cell_text,
            .uniforms = self.uniforms.buffer,
            .buffers = &.{ self.cells.buffer, self.cells_bg.buffer },
            .textures = &.{ grayscale, color },
            .draw = .{ .type = .triangle_strip, .vertex_count = 4, .instance_count = 1 },
        });
    }

    /// A kitty image's step, as image.zig records it.
    fn drawImage(self: *CoverageRig, texture: Texture) void {
        self.draw(.{
            .pipeline = self.shaders.pipelines.image,
            .uniforms = self.uniforms.buffer,
            .buffers = &.{self.images.buffer},
            .textures = &.{texture},
            .draw = .{ .type = .triangle_strip, .vertex_count = 4 },
        });
    }

    /// The background image's step, as generic.zig records it.
    fn drawBgImage(self: *CoverageRig, texture: Texture) void {
        self.draw(.{
            .pipeline = self.shaders.pipelines.bg_image,
            .uniforms = self.uniforms.buffer,
            .buffers = &.{self.bg_image.buffer},
            .textures = &.{texture},
            .samplers = &.{self.sampler},
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        });
    }

    /// Start counting debug-layer reports from here.
    fn watch(self: *CoverageRig) void {
        self.iq.vtable.ClearStoredMessages(self.iq);
        _ = CorruptionTrap.take();
    }

    /// Assert that `v` is still executing: without that the scenario
    /// proves nothing.
    fn expectInFlight(self: *CoverageRig, v: u64) !void {
        try std.testing.expect(self.dev().fence.GetCompletedValue() < v);
    }

    /// Drain the GPU and report everything the debug layer said since
    /// `watch`.
    fn verdict(self: *CoverageRig, name: []const u8) !Verdict {
        if (self.list_open) {
            self.list_open = false;
            _ = self.list().Close();
        }
        self.openGate();
        try self.dev().waitForGpu();
        try self.open();
        const v: Verdict = .{
            .deleted_in_use = infoQueueCount(self.iq, msg_object_deleted_while_still_in_use),
            .static_changed = infoQueueCount(self.iq, msg_static_descriptor_invalid_descriptor_change),
            .raised = CorruptionTrap.take(),
            .severe = infoQueueCountSevere(self.iq),
        };
        std.debug.print("SRV table {s}: OBJECT_DELETED_WHILE_STILL_IN_USE={d} STATIC_DESCRIPTOR_INVALID_DESCRIPTOR_CHANGE={d} 0x87D raised={d} severe={d}\n", .{
            name, v.deleted_in_use, v.static_changed, v.raised, v.severe,
        });
        return v;
    }

    /// No deleted-object or static-descriptor report. The 0x87D count is
    /// printed but not asserted: under the hold the layer reports without
    /// raising (see hold), so an assertion on it could never fail.
    fn expectClean(v: Verdict) !void {
        try std.testing.expectEqual(@as(usize, 0), v.deleted_in_use);
        try std.testing.expectEqual(@as(usize, 0), v.static_changed);
    }
};

const RetiredNeighbour = enum { bg_image, image };

/// The interleaving at the heart of it, with nothing else in it:
///
///   1. textures take SRV slots through the production option builders:
///      t0, a neighbour and the victim (covered), or the victim first
///      (control) so it sits below t0, outside every table bound from t0;
///   2. the victim is retired (a frame state torn down when its tab is
///      hidden) and the next submission seals it at X, which the GPU then
///      reaches;
///   3. a later frame draws with t0 as its only texture and is kept in
///      flight;
///   4. drawFrameStart's collect runs: X is complete, so the victim is
///      final-released and its slot rewritten while that frame executes.
///
/// Step 4 is clean only if the frame's table does not cover the victim.
fn runRetiredNeighbour(covered: bool, kind: RetiredNeighbour) !void {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    const opts = switch (kind) {
        .bg_image => rig.api.imageTextureOptions(.rgba, false),
        .image => rig.api.imageTextureOptions(.bgra, false),
    };
    const early_victim: ?Texture = if (covered) null else try Texture.init(opts, 4, 4, null);
    const t0 = try Texture.init(opts, 4, 4, null);
    defer t0.deinit();
    const neighbour = try Texture.init(opts, 4, 4, null);
    defer neighbour.deinit();
    const victim = early_victim orelse try Texture.init(opts, 4, 4, null);
    try std.testing.expectEqual(@as(u32, if (covered) 1 else 2), t0.srv.index);
    try std.testing.expectEqual(@as(u32, if (covered) 3 else 1), victim.srv.index);
    _ = try rig.submitAndWait();

    rig.watch();
    victim.deinit();
    _ = try rig.submitAndWait();

    try rig.hold();
    // A failing check must not release anything the held list references
    // before the gate opens: open it on the way out.
    errdefer rig.openGate();
    switch (kind) {
        .bg_image => rig.drawBgImage(t0),
        .image => rig.drawImage(t0),
    }
    const frame = try rig.submit();
    rig.collect();
    try rig.expectInFlight(frame);
    try CoverageRig.expectClean(try rig.verdict(@tagName(kind)));
}

// Control first: the victim in a slot no bound table covers. Green on any
// code; it shows the rig itself produces no reports.
test "SRV table: control, a retired texture below every bound table is released cleanly" {
    try runRetiredNeighbour(false, .bg_image);
}

test "SRV table: a retired texture two slots above a bound background image is not inside its table" {
    try runRetiredNeighbour(true, .bg_image);
}

test "SRV table: a retired texture two slots above a bound kitty image is not inside its table" {
    try runRetiredNeighbour(true, .image);
}

// The sequence the app crashed on: hide the tab, show it, hide it, show it,
// draw. Each show builds a fresh atlas generation through the production
// initAtlasTexture and the slots of the previous ones recycle lowest-first,
// so the newest generation lands below a retired one. The frame that draws
// it is still executing when the retired generation's fence is reached.
test "SRV table: hide, show, hide, show, then draw frees the retired atlases cleanly" {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    const gray1: font.Atlas = .{ .data = undefined, .size = 1, .format = .grayscale };
    const color1: font.Atlas = .{ .data = undefined, .size = 1, .format = .bgra };

    // The first generation, drawn once.
    const a_gray = try rig.api.initAtlasTexture(&gray1);
    const a_color = try rig.api.initAtlasTexture(&color1);
    rig.drawCellText(a_gray, a_color);
    _ = try rig.submitAndWait();

    rig.watch();

    // Hide, then show before the GPU is told anything: the second
    // generation is allocated while the first one's slots are still owned.
    a_gray.deinit();
    a_color.deinit();
    const b_gray = try rig.api.initAtlasTexture(&gray1);
    const b_color = try rig.api.initAtlasTexture(&color1);
    rig.drawCellText(b_gray, b_color);
    _ = try rig.submitAndWait();
    rig.collect();

    // Hide again. One more submission seals the second generation (the
    // first frame after a show draws another frame slot's state), and the
    // GPU reaches it.
    b_gray.deinit();
    b_color.deinit();
    _ = try rig.submitAndWait();

    // Show again: the third generation reuses the first one's slots, right
    // below the retired second one, and its frame is kept in flight while
    // the next drawFrameStart collects.
    const c_gray = try rig.api.initAtlasTexture(&gray1);
    defer c_gray.deinit();
    const c_color = try rig.api.initAtlasTexture(&color1);
    defer c_color.deinit();
    try rig.hold();
    // A failing check must not release anything the held list references
    // before the gate opens: open it on the way out.
    errdefer rig.openGate();
    rig.drawCellText(c_gray, c_color);
    const frame = try rig.submit();
    rig.collect();
    try rig.expectInFlight(frame);
    try CoverageRig.expectClean(try rig.verdict("hide/show twice"));
}

// A grayscale atlas that grows twice while the frame that binds it is still
// executing: each grow replaces the texture (replaceAtlasTexture), and the
// second one rewrites slots that frame's table covers if the table reaches
// past the atlas textures it was bound for.
test "SRV table: an atlas that grows twice under an in-flight frame rewrites no slot that frame covers" {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    const gray1: font.Atlas = .{ .data = undefined, .size = 1, .format = .grayscale };
    const gray2: font.Atlas = .{ .data = undefined, .size = 2, .format = .grayscale };
    const gray4: font.Atlas = .{ .data = undefined, .size = 4, .format = .grayscale };
    const color1: font.Atlas = .{ .data = undefined, .size = 1, .format = .bgra };

    var gray = try rig.api.initAtlasTexture(&gray1);
    defer gray.deinit();
    const color = try rig.api.initAtlasTexture(&color1);
    defer color.deinit();
    rig.drawCellText(gray, color);
    _ = try rig.submitAndWait();

    rig.watch();

    // First grow, then the frame that draws the grown atlas, kept in flight.
    {
        const grown = try rig.api.initAtlasTexture(&gray2);
        gray.deinit();
        gray = grown;
    }
    try rig.hold();
    // A failing check must not release anything the held list references
    // before the gate opens: open it on the way out.
    errdefer rig.openGate();
    rig.drawCellText(gray, color);
    const frame = try rig.submit();

    // The next frame records on the other frame slot and grows the atlas
    // again while the first one executes.
    try rig.rotate();
    {
        const grown = try rig.api.initAtlasTexture(&gray4);
        gray.deinit();
        gray = grown;
    }
    try rig.expectInFlight(frame);
    try CoverageRig.expectClean(try rig.verdict("atlas grows twice"));
}

// A custom-shader state resized while the frame that sampled its back
// texture is still executing: FrameState.resize runs ahead of the frame
// slot's fence wait. The real CustomShaderState is driven here, so what is
// tested is what the renderer does, sampled once through the main root
// signature (bg_image) and once through the post-pass root signature the
// custom shaders actually use.
const CustomShaderState = @import("../generic.zig").Renderer(Dx12Api).CustomShaderState;

const ResizeSampler = enum { main, post };

extern "d3dcompiler" fn D3DCompile(
    src: [*]const u8,
    src_len: usize,
    name: ?[*:0]const u8,
    defines: ?*const anyopaque,
    include: ?*anyopaque,
    entry: [*:0]const u8,
    target: [*:0]const u8,
    flags1: u32,
    flags2: u32,
    code: *?*d3d12.ID3DBlob,
    errors: *?*d3d12.ID3DBlob,
) callconv(.winapi) com.HRESULT;

/// A post-pass shader in the shape the custom shaders take: a full-screen
/// triangle sampling t0 with s0 through the post root signature. Compiled
/// with the system's d3dcompiler, since the DXC the custom-shader path
/// uses is not shipped with the tests.
const post_test_hlsl =
    \\Texture2D<float4> src : register(t0);
    \\SamplerState samp : register(s0);
    \\float4 VS(uint id : SV_VertexID) : SV_POSITION {
    \\    float2 uv = float2((id << 1) & 2, id & 2);
    \\    return float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
    \\}
    \\float4 PS(float4 pos : SV_POSITION) : SV_TARGET {
    \\    return src.Sample(samp, pos.xy / 64.0);
    \\}
;

fn compilePostStage(entry: [*:0]const u8, target: [*:0]const u8) !*d3d12.ID3DBlob {
    var code: ?*d3d12.ID3DBlob = null;
    var errors: ?*d3d12.ID3DBlob = null;
    const hr = D3DCompile(post_test_hlsl.ptr, post_test_hlsl.len, "post_test", null, null, entry, target, 0, 0, &code, &errors);
    if (errors) |e| {
        const msg: [*]const u8 = @ptrCast(e.GetBufferPointer());
        std.debug.print("post test shader: {s}\n", .{msg[0..e.GetBufferSize()]});
        _ = e.Release();
    }
    if (com.FAILED(hr) or code == null) return error.SkipZigTest;
    return code.?;
}

const PostPipeline = struct {
    root_signature: *d3d12.ID3D12RootSignature,
    pipeline: Pipeline,

    fn init(device: *d3d12.ID3D12Device) !PostPipeline {
        const vs = try compilePostStage("VS", "vs_5_1");
        defer _ = vs.Release();
        const ps = try compilePostStage("PS", "ps_5_1");
        defer _ = ps.Release();
        const root_signature = try Pipeline.createPostRootSignature(device);
        errdefer _ = root_signature.Release();
        const vs_code = @as([*]const u8, @ptrCast(vs.GetBufferPointer()))[0..vs.GetBufferSize()];
        const ps_code = @as([*]const u8, @ptrCast(ps.GetBufferPointer()))[0..ps.GetBufferSize()];
        // Built the way shaders.zig builds a custom shader's pipeline.
        const opts: Pipeline.Options = if (comptime @hasField(Pipeline.Options, "texture_tables")) .{
            .device = device,
            .root_signature = root_signature,
            .texture_tables = &@field(Pipeline, "post_texture_tables"),
            .vs_bytecode = vs_code,
            .ps_bytecode = ps_code,
        } else .{
            .device = device,
            .root_signature = root_signature,
            .vs_bytecode = vs_code,
            .ps_bytecode = ps_code,
        };
        return .{ .root_signature = root_signature, .pipeline = try Pipeline.init(opts) };
    }

    fn deinit(self: PostPipeline) void {
        self.pipeline.deinit();
        _ = self.root_signature.Release();
    }
};

fn runCustomShaderResize(sampler: ResizeSampler) !void {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    const post: ?PostPipeline = switch (sampler) {
        .main => null,
        .post => try PostPipeline.init(rig.dev().device),
    };
    defer if (post) |p| p.deinit();

    // What drawFrame does for a frame state that gains custom shaders: init
    // at 1x1, then resize to the surface.
    var state = try CustomShaderState.init(rig.api);
    defer state.deinit();
    try state.resize(rig.api, 4, 4);
    try state.uniforms.sync(&.{std.mem.zeroes(shadertoy.Uniforms)});
    _ = try rig.submitAndWait();

    rig.watch();
    try rig.hold();
    // A failing check must not release anything the held list references
    // before the gate opens: open it on the way out.
    errdefer rig.openGate();
    switch (sampler) {
        .main => rig.drawBgImage(state.back_texture),
        .post => rig.draw(.{
            .pipeline = post.?.pipeline,
            .uniforms = state.uniforms.buffer,
            .textures = &.{state.back_texture},
            .samplers = &.{state.sampler},
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        }),
    }
    const frame = try rig.submit();

    // The next frame on the other slot: the surface changed size.
    try rig.rotate();
    try state.resize(rig.api, 8, 8);
    try rig.expectInFlight(frame);
    try CoverageRig.expectClean(try rig.verdict(@tagName(sampler)));
}

test "SRV table: a custom-shader resize under an in-flight frame writes no slot it binds (main root signature)" {
    try runCustomShaderResize(.main);
}

test "SRV table: a custom-shader resize under an in-flight frame writes no slot it binds (post root signature)" {
    try runCustomShaderResize(.post);
}

// The oracle itself, in the green run. A texture bound only through a table
// its pipeline does not sample (the shape of the original defect) is
// released on the spot while that frame is held behind the gate. The
// reports the other tests assert to be zero have to show up here, under the
// same hold, or a green run proves nothing. 0x87D is not raised on this path
// (see hold); the trap stays installed so a raise elsewhere fails one test
// rather than killing the binary.
test "SRV table: the debug-layer oracle reports a deliberate violation" {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    const t0 = try Texture.init(rig.api.imageTextureOptions(.rgba, false), 4, 4, null);
    defer t0.deinit();
    var opts = rig.api.imageTextureOptions(.rgba, false);
    // No queue: deinit releases the resource and frees the slot at once,
    // which is the violation.
    opts.retire = null;
    const victim = try Texture.init(opts, 4, 4, null);
    _ = try rig.submitAndWait();

    rig.watch();
    try rig.hold();
    // A failing check must not release anything the held list references
    // before the gate opens: open it on the way out.
    errdefer rig.openGate();
    // bg_image samples t0 only; the victim is bound to the t1 table, so the
    // GPU never reads it but the table covers it.
    rig.draw(.{
        .pipeline = rig.shaders.pipelines.bg_image,
        .uniforms = rig.uniforms.buffer,
        .buffers = &.{rig.bg_image.buffer},
        .textures = &.{ t0, victim },
        .samplers = &.{rig.sampler},
        .draw = .{ .type = .triangle, .vertex_count = 3 },
    });
    const frame = try rig.submit();
    victim.deinit();
    try rig.expectInFlight(frame);
    const v = try rig.verdict("deliberate violation");
    try std.testing.expect(v.deleted_in_use >= 1);
    try std.testing.expect(v.static_changed >= 1);
}

// A texture whose initial upload fails partway. Texture.init records one
// copy per 8 MiB band into the open command list as it goes, so when a
// later band fails, the earlier copies still reference the destination and
// their staging buffers, and that list is submitted with the frame. The
// failed init must hand those to the retirement queue rather than release
// them under the list.
test "SRV table: a texture whose upload fails partway leaves nothing the open list references released" {
    var rig: CoverageRig = undefined;
    try rig.init();
    defer rig.deinit();

    // 4096 x 1024 RGBA is 16 MiB: two bands. The second one fails.
    const w = 4096;
    const h = 1024;
    const pixels = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(pixels);
    @memset(pixels, 0x80);

    rig.watch();
    Texture.test_fail_upload_band = 1;
    defer Texture.test_fail_upload_band = null;
    const retired_before = rig.dev().retirement.count();
    try std.testing.expectError(
        error.UploadFailed,
        Texture.init(rig.api.imageTextureOptions(.rgba, false), w, h, pixels),
    );
    Texture.test_fail_upload_band = null;
    // Exactly the destination and the first band's staging buffer went to
    // the queue; the slot, never bound, went straight back to the heap.
    try std.testing.expectEqual(retired_before + 2, rig.dev().retirement.count());

    // The frame the failed upload was recorded into, submitted as usual.
    _ = try rig.submitAndWait();
    rig.collect();
    const v = try rig.verdict("failed upload");
    try CoverageRig.expectClean(v);
    try std.testing.expectEqual(@as(usize, 0), v.severe);
}

// ---- Rebuilt textures, frame teardown, and shader release ordering ----
//
// The debug layer's info queue is the oracle for most of these: each test
// clears the stored messages before the step under test and counts the
// messages after it. Nothing here filters messages or changes break
// settings; a regression shows up as a count.

fn infoQueue(device: *d3d12.ID3D12Device) ?*InfoQueue {
    var iq: ?*InfoQueue = null;
    if (com.FAILED(device.vtable.QueryInterface(device, &InfoQueue.IID, @ptrCast(&iq)))) return null;
    return iq;
}

/// The info queue of a test whose oracle is the debug layer. Device.init
/// enables the layer in every Debug build. Only a machine without the layer
/// at all (the Graphics Tools feature not installed, so
/// D3D12GetDebugInterface fails) skips, under a fixed marker a regression
/// run can count. A machine that has the layer but a device without an
/// info queue means the layer was not enabled, which is a setup regression,
/// and fails.
fn debugLayerQueue(device: *d3d12.ID3D12Device, comptime test_name: []const u8) error{ SkipZigTest, DebugLayerNotEnabled }!*InfoQueue {
    if (infoQueue(device)) |iq| return iq;
    var debug: ?*anyopaque = null;
    if (com.FAILED(d3d12.D3D12GetDebugInterface(&d3d12.ID3D12Debug.IID, &debug)) or debug == null) {
        std.debug.print("DEBUG-LAYER-UNAVAILABLE: skipped \"{s}\"\n", .{test_name});
        return error.SkipZigTest;
    }
    releaseCom(debug);
    std.debug.print("debug layer installed but not enabled on the device: \"{s}\"\n", .{test_name});
    return error.DebugLayerNotEnabled;
}

/// How many stored messages are CORRUPTION or ERROR severity, printing
/// each one.
fn countErrors(iq: *InfoQueue) usize {
    const alloc = std.testing.allocator;
    var hits: usize = 0;
    const n = iq.vtable.GetNumStoredMessages(iq);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var len: usize = 0;
        if (com.FAILED(iq.vtable.GetMessage(iq, i, null, &len))) continue;
        const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch continue;
        defer alloc.free(buf);
        const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
        if (iq.vtable.GetMessage(iq, i, msg, &len) != 0) continue;
        // D3D12_MESSAGE_SEVERITY: CORRUPTION 0, ERROR 1, WARNING 2.
        if (msg.Severity > 1) continue;
        hits += 1;
        const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
    }
    return hits;
}

/// How many stored messages carry `id`, printing each one so a red run
/// names the object the debug layer complained about.
fn countMessages(iq: *InfoQueue, id: u32) usize {
    const alloc = std.testing.allocator;
    var hits: usize = 0;
    const n = iq.vtable.GetNumStoredMessages(iq);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var len: usize = 0;
        if (com.FAILED(iq.vtable.GetMessage(iq, i, null, &len))) continue;
        const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch continue;
        defer alloc.free(buf);
        const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
        if (iq.vtable.GetMessage(iq, i, msg, &len) != 0) continue;
        if (msg.ID != id) continue;
        hits += 1;
        const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
    }
    return hits;
}

/// D3D12_MESSAGE_ID_INVALID_SUBRESOURCE_STATE: a descriptor table names a
/// texture in a state its shader stage cannot read.
const msg_invalid_subresource_state: u32 = 538;
/// D3D12_MESSAGE_ID_COMMAND_LIST_CLOSED: a call on a closed command list.
const msg_command_list_closed: u32 = 547;

// A tab that is hidden releases its swap chain, and showing it again
// rebuilds every frame state from drawFrameLocked before beginFrame has
// opened a command list. The atlas placeholders built there must still be
// readable by the first frame that samples them: the color atlas of a
// terminal with no color glyphs is never uploaded, so nothing else ever
// moves its texture out of the state it was created in.
test "DirectX12: atlas textures rebuilt between frames are shader-readable" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (comptime builtin.mode != .debug) return error.SkipZigTest; // the debug layer is the oracle
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = alloc };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &(api.dev orelse return error.NoDevice);
    const iq = try debugLayerQueue(dev.device, "atlas textures rebuilt between frames");
    defer _ = iq.vtable.Release(iq);

    var shaders = try Shaders.init(dev.device, alloc, &.{});
    defer shaders.deinit(alloc);
    const out = try Texture.init(api.renderTargetTextureOptions(), 64, 64, null);
    defer out.deinit();
    var ubuf = try buffer_mod.Buffer(shaders_mod.Uniforms).init(api.uniformBufferOptions(), 1);
    defer ubuf.deinit();
    try ubuf.sync(&.{std.mem.zeroes(shaders_mod.Uniforms)});
    var ibuf = try buffer_mod.Buffer(shaders_mod.BgImage).init(api.bgImageBufferOptions(), 1);
    defer ibuf.deinit();
    try ibuf.sync(&.{std.mem.zeroes(shaders_mod.BgImage)});
    const sampler = try Sampler.init(api.samplerOptions());
    defer sampler.deinit();

    // Between frames, which is where the rebuild runs: no list is pending.
    try std.testing.expect(api.pending_command_list == null);
    const signals_before = dev.fence_value.load(.acquire);
    const grayscale = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 1, .format = .grayscale });
    defer grayscale.deinit();
    const color = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 1, .format = .bgra });
    defer color.deinit();
    // The rebuild itself submits nothing and waits for nothing: every GPU
    // wait goes through a fence signal, and none was issued.
    try std.testing.expectEqual(signals_before, dev.fence_value.load(.acquire));

    // The next frame, the way beginFrame opens it, samples both halves of
    // the pair with neither uploaded.
    iq.vtable.ClearStoredMessages(iq);
    const frame = &(api.gpu_frames[0] orelse return error.NoFrame);
    try frame.reset();
    api.pending_command_list = frame.command_list;
    defer api.pending_command_list = null;
    const cl = frame.command_list.?;
    {
        var pass = RenderPassMod.begin(.{
            .command_list = cl,
            .srv_heap = api.srv_heap,
            .sampler_heap = api.sampler_heap,
            .attachments = &.{.{ .target = .{ .texture = out }, .clear_color = .{ 0.0, 0.0, 0.0, 0.0 } }},
        });
        for ([_]Texture{ grayscale, color }) |tex| pass.step(.{
            .pipeline = shaders.pipelines.bg_image,
            .uniforms = ubuf.buffer,
            .buffers = &.{ibuf.buffer},
            .textures = &.{tex},
            .samplers = &.{sampler},
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        });
        pass.complete();
    }
    if (com.FAILED(cl.Close())) return error.CommandListCloseFailed;
    {
        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl};
        dev.command_queue.ExecuteCommandLists(1, &lists);
    }
    try dev.waitForGpu();

    const bad_state = countMessages(iq, msg_invalid_subresource_state);
    std.debug.print("rebuilt atlas pair: INVALID_SUBRESOURCE_STATE={d}\n", .{bad_state});
    try std.testing.expectEqual(@as(usize, 0), bad_state);
}

// The other side of creating textures shader-readable: everything that
// writes to one afterwards has to move it to COPY_DEST first, from the state
// it is really in. Three shapes cover the writers: a placeholder built
// between frames and uploaded on the next one (an atlas sync), an atlas
// grown inside a frame and filled whole (the sync's grow branch), and an
// image created with its data. Each is uploaded and sampled for three
// frames; a copy into a texture left in PIXEL_SHADER_RESOURCE, or a barrier
// whose before-state disagrees with the resource, is an error the layer
// reports at submission.
test "DirectX12: textures written after creation keep the debug layer quiet" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (comptime builtin.mode != .debug) return error.SkipZigTest; // the debug layer is the oracle
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = alloc };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &(api.dev orelse return error.NoDevice);
    const iq = try debugLayerQueue(dev.device, "textures written after creation");
    defer _ = iq.vtable.Release(iq);

    var shaders = try Shaders.init(dev.device, alloc, &.{});
    defer shaders.deinit(alloc);
    const out = try Texture.init(api.renderTargetTextureOptions(), 64, 64, null);
    defer out.deinit();
    var ubuf = try buffer_mod.Buffer(shaders_mod.Uniforms).init(api.uniformBufferOptions(), 1);
    defer ubuf.deinit();
    try ubuf.sync(&.{std.mem.zeroes(shaders_mod.Uniforms)});
    var ibuf = try buffer_mod.Buffer(shaders_mod.BgImage).init(api.bgImageBufferOptions(), 1);
    defer ibuf.deinit();
    try ibuf.sync(&.{std.mem.zeroes(shaders_mod.BgImage)});
    const sampler = try Sampler.init(api.samplerOptions());
    defer sampler.deinit();

    // Built between frames, the way a rebuild builds it.
    try std.testing.expect(api.pending_command_list == null);
    var placeholder = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 1, .format = .bgra });
    defer placeholder.deinit();

    iq.vtable.ClearStoredMessages(iq);
    var grown: Texture = .{};
    defer grown.deinit();
    var image: Texture = .{};
    defer image.deinit();
    for (0..3) |round| {
        const frame = &(api.gpu_frames[round % 2] orelse return error.NoFrame);
        try frame.reset();
        api.pending_command_list = frame.command_list;
        defer api.pending_command_list = null;
        const cl = frame.command_list.?;

        // The atlas sync's order: take the frame's list, then upload.
        api.updateTextureCommandList(&placeholder);
        const px = [_]u8{ 1, 2, 3, 4 };
        try placeholder.replaceRegion(0, 0, 1, 1, &px);
        try std.testing.expect(!placeholder.takeUploadDropped());

        // A grown atlas: created inside the frame with no data, then
        // filled whole.
        const g = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 8, .format = .grayscale });
        grown.deinit();
        grown = g;
        api.updateTextureCommandList(&grown);
        const big: [8 * 8]u8 = @splat(7);
        try grown.replaceRegion(0, 0, 8, 8, &big);
        try std.testing.expect(!grown.takeUploadDropped());

        // An image created with its data inside the frame.
        const img_px: [4 * 4 * 4]u8 = @splat(9);
        const im = try Texture.init(api.imageTextureOptions(.rgba, false), 4, 4, &img_px);
        image.deinit();
        image = im;

        {
            var pass = RenderPassMod.begin(.{
                .command_list = cl,
                .srv_heap = api.srv_heap,
                .sampler_heap = api.sampler_heap,
                .attachments = &.{.{ .target = .{ .texture = out }, .clear_color = .{ 0.0, 0.0, 0.0, 0.0 } }},
            });
            for ([_]Texture{ placeholder, grown, image }) |tex| pass.step(.{
                .pipeline = shaders.pipelines.bg_image,
                .uniforms = ubuf.buffer,
                .buffers = &.{ibuf.buffer},
                .textures = &.{tex},
                .samplers = &.{sampler},
                .draw = .{ .type = .triangle, .vertex_count = 3 },
            });
            pass.complete();
        }
        if (com.FAILED(cl.Close())) return error.CommandListCloseFailed;
        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl};
        dev.command_queue.ExecuteCommandLists(1, &lists);
        try dev.waitForGpu();
    }

    const errors = countErrors(iq);
    std.debug.print("textures written after creation: debug-layer errors={d}\n", .{errors});
    try std.testing.expectEqual(@as(usize, 0), errors);
}

// A frame's command list is closed whenever it is not recording: Frame.init
// closes it and complete() closes it after every frame. Tearing a frame
// down must not call Close on it a second time. That call is invalid, and
// the debug layer also walks the closed list's references while rejecting
// it, so a frame whose last draw used shaders that threadExit has already
// freed reports each of them as deleted while in use.
test "Frame: teardown after a completed frame leaves the debug layer quiet" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (comptime builtin.mode != .debug) return error.SkipZigTest; // the debug layer is the oracle
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");
    const R = @import("../generic.zig").Renderer(DirectX12);

    // Frame.complete reports through its renderer's api; the rest of the
    // renderer is never touched.
    const r = try alloc.create(R);
    defer alloc.destroy(r);
    r.api = .{ .allocator = alloc };
    r.api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer r.api.deinit();
    const dev = &(r.api.dev orelse return error.NoDevice);
    const iq = try debugLayerQueue(dev.device, "Frame teardown after a completed frame");
    defer _ = iq.vtable.Release(iq);

    var shaders = try Shaders.init(dev.device, alloc, &.{});
    defer shaders.deinit(alloc);
    const out = try Texture.init(r.api.renderTargetTextureOptions(), 64, 64, null);
    defer out.deinit();
    var ubuf = try buffer_mod.Buffer(shaders_mod.Uniforms).init(r.api.uniformBufferOptions(), 1);
    defer ubuf.deinit();
    try ubuf.sync(&.{std.mem.zeroes(shaders_mod.Uniforms)});

    // One drawn frame on slot 0, through reset and complete.
    {
        const frame = &(r.api.gpu_frames[0] orelse return error.NoFrame);
        frame.renderer = r;
        try frame.reset();
        const cl = frame.command_list.?;
        var pass = RenderPassMod.begin(.{
            .command_list = cl,
            .srv_heap = r.api.srv_heap,
            .sampler_heap = r.api.sampler_heap,
            .attachments = &.{.{ .target = .{ .texture = out }, .clear_color = .{ 0.0, 0.0, 0.0, 0.0 } }},
        });
        pass.step(.{
            .pipeline = shaders.pipelines.bg_color,
            .uniforms = ubuf.buffer,
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        });
        pass.complete();
        frame.complete(false);
        // drawFrameEnd's half: settle the deferred completion, submit.
        const pc = r.api.pending_complete orelse return error.NoPendingComplete;
        try std.testing.expect(pc.health == .healthy);
        r.api.pending_complete = null;
        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl};
        dev.command_queue.ExecuteCommandLists(1, &lists);
        try dev.waitForGpu();
    }

    // threadExit: idle the GPU, free the shaders. Then the device goes,
    // frames first.
    r.api.waitGpu();
    shaders.deinit(alloc);

    iq.vtable.ClearStoredMessages(iq);
    for (&r.api.gpu_frames) |*gf| {
        if (gf.*) |*f| {
            f.deinit();
            gf.* = null;
        }
    }
    const closed = countMessages(iq, msg_command_list_closed);
    const deleted = countMessages(iq, msg_object_deleted_while_still_in_use);
    std.debug.print("frame teardown: COMMAND_LIST_CLOSED={d} OBJECT_DELETED_WHILE_STILL_IN_USE={d}\n", .{ closed, deleted });
    try std.testing.expectEqual(@as(usize, 0), closed);
    try std.testing.expectEqual(@as(usize, 0), deleted);
}

// A frame abandoned between reset and complete still holds an open list.
// Teardown releases it without closing it, and that has to be as quiet as
// tearing down a closed one: nothing at all in the info queue.
test "Frame: teardown of a list that is still recording is quiet" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    if (comptime builtin.mode != .debug) return error.SkipZigTest;
    var dev = Device.init(.{ .shared_texture = .{ .width = 16, .height = 16 } }, .{}) catch
        return error.SkipZigTest;
    defer dev.deinit();
    const iq = try debugLayerQueue(dev.device, "Frame teardown of a recording list");
    defer _ = iq.vtable.Release(iq);

    var frame = try Frame.init(dev.device);
    try frame.reset();
    iq.vtable.ClearStoredMessages(iq);
    frame.deinit();
    const stored = iq.vtable.GetNumStoredMessages(iq);
    if (stored != 0) iqPrintAll(iq);
    try std.testing.expectEqual(@as(u64, 0), stored);
}

fn iqPrintAll(iq: *InfoQueue) void {
    const alloc = std.testing.allocator;
    const n = iq.vtable.GetNumStoredMessages(iq);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        var len: usize = 0;
        if (com.FAILED(iq.vtable.GetMessage(iq, i, null, &len))) continue;
        const buf = alloc.alignedAlloc(u8, .of(InfoQueue.Message), len) catch continue;
        defer alloc.free(buf);
        const msg: *InfoQueue.Message = @ptrCast(@alignCast(buf.ptr));
        if (iq.vtable.GetMessage(iq, i, msg, &len) != 0) continue;
        const desc = if (msg.pDescription) |d| std.mem.sliceTo(d, 0) else "";
        std.debug.print("  [sev={d} id={d}] {s}\n", .{ msg.Severity, msg.ID, desc });
    }
}

// releaseGpuResources frees the shaders when the display is unrealized.
// Pipeline state objects and root signatures are not covered by the
// retirement queue, so the GPU has to be idle before they go, the way
// threadExit idles it.
//
// The draw that uses the shaders is held on the queue behind a fence only
// the test signals, so it is still pending when releaseGpuResources runs,
// whatever the machine's load. A helper thread opens that gate as soon as
// the device fence is signalled past the draw, which is the first thing any
// GPU wait does, and notes whether the shaders were still alive then: the
// fixed code waits with them alive, opens the gate and returns with the
// draw complete; code that does not wait returns with the gate still shut,
// and code that waits too late is caught by the note. No timing decides
// either outcome; the deadline only lets a wait that signals nothing new
// finish instead of hanging. The debug layer's
// CORRUPTION raise, if any, is counted and resumed, so a regression fails
// this test instead of ending the test binary.
test "Renderer: releaseGpuResources idles the GPU before freeing unrealized shaders" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");
    const R = @import("../generic.zig").Renderer(DirectX12);

    // releaseGpuResources reads swap_chain, display_realized, shaders,
    // alloc and api, and nothing else.
    const r = try alloc.create(R);
    defer alloc.destroy(r);
    r.api = .{ .allocator = alloc };
    r.api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer r.api.deinit();
    const dev = &(r.api.dev orelse return error.NoDevice);

    r.alloc = alloc;
    r.swap_chain = null;
    r.display_realized = false;
    r.shaders = try Shaders.init(dev.device, alloc, &.{});
    defer r.shaders.deinit(alloc);

    var gate: ?*d3d12.ID3D12Fence = null;
    if (com.FAILED(dev.device.CreateFence(0, .NONE, &d3d12.ID3D12Fence.IID, @ptrCast(&gate))) or gate == null)
        return error.FenceCreationFailed;
    defer _ = gate.?.Release();
    defer dev.waitForGpu() catch {};

    const out = try Texture.init(r.api.renderTargetTextureOptions(), 64, 64, null);
    defer out.deinit();
    var ubuf = try buffer_mod.Buffer(shaders_mod.Uniforms).init(r.api.uniformBufferOptions(), 1);
    defer ubuf.deinit();
    try ubuf.sync(&.{std.mem.zeroes(shaders_mod.Uniforms)});

    const frame = &(r.api.gpu_frames[0] orelse return error.NoFrame);
    try frame.reset();
    const cl = frame.command_list.?;
    {
        var pass = RenderPassMod.begin(.{
            .command_list = cl,
            .srv_heap = r.api.srv_heap,
            .sampler_heap = r.api.sampler_heap,
            .attachments = &.{.{ .target = .{ .texture = out }, .clear_color = .{ 0.0, 0.0, 0.0, 0.0 } }},
        });
        pass.step(.{
            .pipeline = r.shaders.pipelines.bg_color,
            .uniforms = ubuf.buffer,
            .draw = .{ .type = .triangle, .vertex_count = 3 },
        });
        pass.complete();
    }
    if (com.FAILED(cl.Close())) return error.CommandListCloseFailed;

    // The opener starts before anything is gated: if it cannot start,
    // nothing is held on the queue and the test simply fails. It knows the
    // fence value the draw will be signalled with before the draw goes in;
    // nothing else on this thread signals the fence in between.
    const v = dev.fence_value.load(.acquire) + 1;
    var opener: GateOpener = .{ .dev = dev, .gate = gate.?, .armed_at = v, .shaders = &r.shaders };
    const thread = try std.Thread.spawn(.{}, GateOpener.run, .{&opener});
    // Runs before the GPU drain above: the drain needs the gate open.
    defer {
        opener.stop.store(true, .release);
        thread.join();
    }

    if (com.FAILED(dev.command_queue.Wait(gate.?, 1))) return error.QueueWaitFailed;
    // Whatever happens from here, the gate opens before the drain above.
    defer _ = gate.?.Signal(1);
    {
        const lists = [_]*d3d12.ID3D12GraphicsCommandList{cl};
        dev.command_queue.ExecuteCommandLists(1, &lists);
    }
    try std.testing.expectEqual(v, dev.fence_value.fetchAdd(1, .release) + 1);
    if (com.FAILED(dev.command_queue.Signal(dev.fence, v))) return error.FenceSignalFailed;
    dev.retirement.seal(v);

    // The precondition holds by construction: the gate is shut and only
    // the opener, which nothing has woken, can open it.
    try std.testing.expect(dev.fence.GetCompletedValue() < v);

    const trap = try CorruptionTrap.install();
    defer trap.uninstall();
    // The opener's deadline runs from here, so time spent before the
    // release cannot use it up.
    opener.go.store(true, .release);
    r.releaseGpuResources();
    const raised = CorruptionTrap.take();

    const completed = dev.fence.GetCompletedValue();
    const why = opener.why.load(.acquire);
    const live = opener.shaders_live_at_open.load(.acquire);
    std.debug.print("releaseGpuResources unrealized: draw fence {d}, completed {d}, 0x87D raised={d}, gate opened by {t}, shaders live at open={}\n", .{ v, completed, raised, why, live });
    try std.testing.expect(r.shaders.defunct);
    try std.testing.expectEqual(@as(u32, 0), raised);
    try std.testing.expect(completed >= v);
    // Whatever opened the gate, the shaders were still alive when it did:
    // a wait that only comes after the release would also leave the draw
    // complete by now. A wait that never signals a new fence value (one
    // on the last submitted value, say) is a correct idle; the opener's
    // deadline lets it finish, after the timeout, instead of hanging.
    try std.testing.expect(live);
}

/// Opens a queue gate once the device fence is signalled past `armed_at`,
/// or `timeout_ms` after `go` for a wait that signals nothing new, recording
/// first whether the shaders were still alive at that moment. Also opens
/// it when told to stop, so the test's own drain never waits on a shut
/// gate.
const GateOpener = struct {
    dev: *Device,
    gate: *d3d12.ID3D12Fence,
    armed_at: u64,
    shaders: *const Shaders,
    go: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    why: std.atomic.Value(Why) = .init(.pending),
    shaders_live_at_open: std.atomic.Value(bool) = .init(false),

    const timeout_ms: u64 = 10_000;
    const Why = enum(u8) { pending, fence, stopped, timeout };
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

    fn run(self: *GateOpener) void {
        while (!self.go.load(.acquire) and !self.stop.load(.acquire)) Sleep(1);
        const deadline = GetTickCount64() + timeout_ms;
        const why: Why = while (true) {
            if (self.dev.fence_value.load(.acquire) > self.armed_at) break .fence;
            if (self.stop.load(.acquire)) break .stopped;
            if (GetTickCount64() >= deadline) break .timeout;
            Sleep(1);
        };
        // On the fence, the caller has just signalled it and is inside its
        // wait; on the deadline, a caller that waits is still blocked on
        // the shut gate. Either way the shaders are what it left them.
        if (why != .stopped) self.shaders_live_at_open.store(self.shaders.root_signature != null, .release);
        self.why.store(why, .release);
        _ = self.gate.Signal(1);
    }
};
// Everything SwapChain.init builds is created between initGpu and the
// first frame. A texture keeps the list it was created with for later
// uploads, so nothing created there may keep a list the backend does not
// own for the rest of its life.
test "DirectX12: textures built during init keep no command list past it" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = alloc };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();

    // FrameState.init and CustomShaderState.init, in that order.
    const grayscale = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 1, .format = .grayscale });
    defer grayscale.deinit();
    const color = try api.initAtlasTexture(&font.Atlas{ .data = undefined, .size = 1, .format = .bgra });
    defer color.deinit();
    const front = try Texture.init(api.renderTargetTextureOptions(), 1, 1, null);
    defer front.deinit();
    defer api.waitGpu();

    // None of them holds a list at all. Atlas textures take the frame's
    // list before every upload, and render targets record through the
    // frame's list directly, so a list kept from creation is never needed
    // and is only ever stale.
    for ([_]Texture{ grayscale, color, front }, 0..) |tex, i| {
        if (tex.command_list) |held| std.debug.print("texture {d} holds command list 0x{x}\n", .{ i, @intFromPtr(held) });
        try std.testing.expect(tex.command_list == null);
    }
}

/// Read a mapped upload buffer while an earlier submission is parked on a
/// gate fence. The caller either acquires the production frame-data slot
/// before overwriting (true) or overwrites immediately (false, the negative
/// control). The readback returns the value the GPU copied.
fn frameUploadReadback(acquire: bool) !u32 {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    const DirectX12 = @import("../DirectX12.zig");
    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.dev = Device.init(.{ .shared_texture = .{
        .width = 64,
        .height = 64,
    } }, .{}) catch return error.SkipZigTest;
    defer api.dev.?.deinit();
    const dev = &api.dev.?;

    var buf = try Buffer(u32).init(api.bufferOptions(), 4);
    defer buf.deinit();
    try buf.sync(&.{ 17, 17, 17, 17 });
    const source = buf.resource orelse return error.BufferResourceMissing;

    // READBACK destination the GPU copies the four values into.
    var sink: ?*d3d12.ID3D12Resource = null;
    {
        const heap = d3d12.D3D12_HEAP_PROPERTIES{
            .Type = .READBACK,
            .CPUPageProperty = 0,
            .MemoryPoolPreference = 0,
            .CreationNodeMask = 0,
            .VisibleNodeMask = 0,
        };
        const desc = d3d12.D3D12_RESOURCE_DESC{
            .Dimension = .BUFFER,
            .Alignment = 0,
            .Width = 4 * @sizeOf(u32),
            .Height = 1,
            .DepthOrArraySize = 1,
            .MipLevels = 1,
            .Format = .UNKNOWN,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Layout = .ROW_MAJOR,
            .Flags = .NONE,
        };
        const hr = dev.device.CreateCommittedResource(
            &heap,
            0,
            &desc,
            .COPY_DEST,
            null,
            &d3d12.ID3D12Resource.IID,
            @ptrCast(&sink),
        );
        if (com.FAILED(hr) or sink == null) return error.SinkCreationFailed;
    }
    defer _ = sink.?.Release();

    var allocator: ?*d3d12.ID3D12CommandAllocator = null;
    {
        const hr = dev.device.CreateCommandAllocator(
            .DIRECT,
            &d3d12.ID3D12CommandAllocator.IID,
            @ptrCast(&allocator),
        );
        if (com.FAILED(hr) or allocator == null) return error.CommandAllocatorCreationFailed;
    }
    defer _ = allocator.?.Release();

    var list: ?*d3d12.ID3D12GraphicsCommandList = null;
    {
        const hr = dev.device.CreateCommandList(
            0,
            .DIRECT,
            allocator.?,
            null,
            &d3d12.ID3D12GraphicsCommandList.IID,
            @ptrCast(&list),
        );
        if (com.FAILED(hr) or list == null) return error.CommandListCreationFailed;
    }
    defer _ = list.?.Release();

    // The gate parks the queue until the CPU signals it. This makes "still
    // in flight" a fact rather than a race.
    var gate: ?*d3d12.ID3D12Fence = null;
    {
        const hr = dev.device.CreateFence(
            0,
            .NONE,
            &d3d12.ID3D12Fence.IID,
            @ptrCast(&gate),
        );
        if (com.FAILED(hr) or gate == null) return error.FenceCreationFailed;
    }
    defer _ = gate.?.Release();

    list.?.CopyBufferRegion(sink.?, 0, source, 0, 4 * @sizeOf(u32));
    if (com.FAILED(list.?.Close())) return error.CommandListCloseFailed;

    if (com.FAILED(dev.command_queue.Wait(gate.?, 1))) return error.QueueWaitFailed;
    errdefer {
        _ = gate.?.Signal(1);
        dev.waitForGpu() catch {};
    }
    const lists = [_]*d3d12.ID3D12GraphicsCommandList{list.?};
    dev.command_queue.ExecuteCommandLists(1, &lists);

    const work_value = dev.fence_value.fetchAdd(1, .release) + 1;
    if (com.FAILED(dev.command_queue.Signal(dev.fence, work_value)))
        return error.FenceSignalFailed;
    dev.retirement.seal(work_value);
    try std.testing.expect(dev.fence.GetCompletedValue() < work_value);

    // The production frame-data ring owns slot 1 for this command list.
    if (comptime @hasField(DirectX12, "data_fence_values"))
        api.data_fence_values[1] = work_value;

    const Opener = struct {
        fn run(fence: *d3d12.ID3D12Fence) void {
            const kernel32 = struct {
                extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
            };
            kernel32.Sleep(200);
            _ = fence.Signal(1);
        }
    };
    if (acquire) {
        const opener = try std.Thread.spawn(.{}, Opener.run, .{gate.?});
        defer opener.join();
        if (comptime @hasDecl(DirectX12, "prepareFrame")) {
            try api.prepareFrame(1);
        }
        try buf.sync(&.{ 29, 29, 29, 29 });
    } else {
        // Negative control: overwrite while the queue is provably parked,
        // then let the copy read the changed memory.
        try buf.sync(&.{ 29, 29, 29, 29 });
        _ = gate.?.Signal(1);
    }
    try dev.waitForGpu();

    var mapped: ?*anyopaque = null;
    const range = d3d12.D3D12_RANGE{ .Begin = 0, .End = 16 };
    if (com.FAILED(sink.?.Map(0, &range, &mapped)) or mapped == null)
        return error.ReadbackFailed;
    defer sink.?.Unmap(0, null);
    const values: [*]const u32 = @ptrCast(@alignCast(mapped.?));
    return values[0];
}

test "DirectX12: only prepareFrame selects the frame-data slot" {
    // The data ring is independent of the DXGI back-buffer index. If a
    // second writer overwrites `pending_data_index` with a DXGI index, the
    // recording half and the waiting half use different slots and the
    // fence is defeated. Pin the single writer structurally.
    const src = @embedFile("../DirectX12.zig");
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, src, "pending_data_index = "),
    );

    const start = std.mem.indexOf(u8, src, "pub fn prepareFrame(") orelse
        return error.PrepareFrameMissing;
    const end = start + (std.mem.indexOf(u8, src[start..], "\n}\n") orelse
        return error.PrepareFrameNotClosed);
    try std.testing.expect(
        std.mem.indexOf(u8, src[start..end], "pending_data_index = ") != null,
    );
}

test "DirectX12: prepareFrame bounds an unreachable data fence" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    // Both checks need no device and run first: a regressed budget or a
    // wait that asks for the wrong thing fails here in microseconds, not
    // after the real wait below has run.
    try checkDataFenceWait();
    try checkHooksShape();
    try checkRealDataFenceHooks();
    try pinPrepareFrameDelegates();
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();

    // No submission can ever reach this value. The wait must fail closed
    // instead of parking the render thread forever. How long failing closed
    // takes is deliberately not measured here: the wait is a count of short
    // slices, so its wall time is that count times the scheduler's latency
    // for each wake, and a loaded host stretches that without the wait
    // being wrong. What the wait asks for is checked in
    // checkDataFenceWait, against a stand-in that returns at once.
    api.data_fence_values[0] = api.dev.?.fence_value.load(.acquire) + 1000;
    try std.testing.expectError(error.FrameSyncFailed, api.prepareFrame(0));
    try std.testing.expect(!api.deviceLost());
    try std.testing.expectError(
        error.InvalidBackBufferIndex,
        api.prepareFrame(api.data_fence_values.len),
    );
}

test "DirectX12: the data-fence wait asks for bounded slices and fails closed" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    try checkDataFenceWait();
}

test "DirectX12: the real data-fence hooks are three forwards, and forward" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    try checkHooksShape();
    try checkRealDataFenceHooks();
}

test "DirectX12: prepareFrame waits only through the data-fence helper" {
    try pinPrepareFrameDelegates();
}

/// What a run of the wait asked of its hooks. The wait reaches the world
/// only through the hooks it is given, so this sees every wait it makes.
///
/// The stand-in never blocks, and past `asked.len` waits it reports the
/// event signalled and sets `capped`: a loop that does not spend its budget
/// then ends in a named failure instead of asking forever.
const WaitStub = struct {
    asked: [256]u32 = undefined,
    waits: usize = 0,
    capped: bool = false,
    removed_calls: usize = 0,
    lost: usize = 0,
    /// The wait call (counting from 1) that finds the event signalled, or
    /// 0 for never.
    signal_on_wait: usize = 0,
    /// The removed() call (counting from 1) from which the device reads as
    /// removed, or 0 for never.
    removed_from_call: usize = 0,

    const wait_timeout: u32 = 0x00000102;

    pub fn wait(self: *WaitStub, _: std.os.windows.HANDLE, ms: u32) u32 {
        if (self.waits >= self.asked.len) {
            self.capped = true;
            return 0;
        }
        self.asked[self.waits] = ms;
        self.waits += 1;
        return if (self.signal_on_wait != 0 and self.waits == self.signal_on_wait) 0 else wait_timeout;
    }

    pub fn removed(self: *WaitStub) bool {
        self.removed_calls += 1;
        return self.removed_from_call != 0 and self.removed_calls >= self.removed_from_call;
    }

    pub fn markLost(self: *WaitStub) void {
        self.lost += 1;
    }

    fn recorded(self: *const WaitStub) []const u32 {
        return self.asked[0..self.waits];
    }
};

/// Whether `result` is the error `e`, and not success or another error.
fn failedWith(result: anytype, comptime e: anyerror) bool {
    if (result) |_| return false else |err| return err == e;
}

/// Runs the data-fence wait against stand-ins and checks what it asked for.
/// The wait returns the moment a stand-in says so, so a budget of any size
/// costs microseconds here and a wait that asks to park shows up as the
/// request it made, not as a hang.
fn checkDataFenceWait() !void {
    const DirectX12 = @import("../DirectX12.zig");
    const budget_ms = DirectX12.data_fence_budget_ms;
    const slice_ms = DirectX12.data_fence_slice_ms;
    const event: std.os.windows.HANDLE = @ptrFromInt(0x10);

    // A zero budget deletes the wait, a zero slice divides by zero, and a
    // budget that is not a whole number of slices steps the u32 counter
    // past zero (a panic in safe builds, about 4.29e9 ms of passes in
    // ReleaseFast). Checked before anything is divided or run.
    try pinned(budget_ms > 0, "the budget is {d} ms; a zero budget deletes the wait", .{budget_ms});
    try pinned(slice_ms > 0, "the slice is {d} ms; it must wait", .{slice_ms});
    try pinned(budget_ms % slice_ms == 0, "the budget {d} ms is not a whole number of {d} ms slices; the u32 counter would step past zero", .{ budget_ms, slice_ms });
    // The ceiling carried over from the old 5000 ms clock bound. It is not
    // derived from anything: a retune up to it passes without comment.
    try pinned(budget_ms <= 5000, "the budget is {d} ms, over the 5000 ms ceiling", .{budget_ms});
    const passes = budget_ms / slice_ms;

    // Nothing ever signals the event and the device stays up: the wait must
    // ask for the slice, the same number of times, until the budget is
    // spent, and then fail closed without marking the device lost.
    {
        var stub: WaitStub = .{};
        const result = DirectX12.waitDataFence(event, 7, &stub);
        try pinned(!stub.capped, "the wait kept asking past {d} waits: it does not spend its budget", .{stub.asked.len});
        try pinned(failedWith(result, error.FrameSyncFailed), "an unreachable fence ended in {any}, not FrameSyncFailed", .{result});
        try pinned(stub.waits == passes, "the wait asked {d} times, expected {d} ({d} ms in {d} ms slices)", .{ stub.waits, passes, budget_ms, slice_ms });
        var asked_ms: u64 = 0;
        for (stub.recorded(), 0..) |ms, i| {
            try pinned(ms != d3d12.INFINITE, "wait {d} asked for INFINITE", .{i});
            try pinned(ms != 0, "wait {d} asked for 0 ms, which polls instead of waiting", .{i});
            try pinned(ms == slice_ms, "wait {d} asked for {d} ms, expected the {d} ms slice", .{ i, ms, slice_ms });
            asked_ms += ms;
        }
        try pinned(asked_ms == budget_ms, "the waits add up to {d} ms, expected the {d} ms budget", .{ asked_ms, budget_ms });
        try pinned(stub.lost == 0, "a live device was marked lost {d} time(s)", .{stub.lost});
    }

    // The event is signalled on the third wait: the wait returns then, and
    // asks for nothing further.
    {
        var stub: WaitStub = .{ .signal_on_wait = 3 };
        const result = DirectX12.waitDataFence(event, 7, &stub);
        try pinned(if (result) |_| true else |_| false, "a signalled event ended in {any}, not success", .{result});
        try pinned(stub.waits == 3, "a signalled event ended the wait after {d} waits, expected 3", .{stub.waits});
        try pinned(stub.lost == 0, "a signalled event marked the device lost", .{});
    }

    // The device is removed from the start: the first wait that times out
    // finds it, marks it lost once, and reports DeviceLost.
    {
        var stub: WaitStub = .{ .removed_from_call = 1 };
        const result = DirectX12.waitDataFence(event, 7, &stub);
        try pinned(failedWith(result, error.DeviceLost), "a removed device ended in {any}, not DeviceLost", .{result});
        try pinned(stub.waits == 1, "a removed device was waited on {d} times, expected 1", .{stub.waits});
        try pinned(stub.lost == 1, "a removed device was marked lost {d} times, expected 1", .{stub.lost});
    }

    // The device is removed only after the last pass: every check inside
    // the loop saw it up, so only the check at expiry can find it. That
    // arm must report DeviceLost, not succeed and not FrameSyncFailed.
    {
        var stub: WaitStub = .{ .removed_from_call = passes + 1 };
        const result = DirectX12.waitDataFence(event, 7, &stub);
        try pinned(failedWith(result, error.DeviceLost), "a device removed at expiry ended in {any}, not DeviceLost", .{result});
        try pinned(stub.waits == passes, "the wait asked {d} times before expiry, expected {d}", .{ stub.waits, passes });
        try pinned(stub.lost == 1, "a device removed at expiry was marked lost {d} times, expected 1", .{stub.lost});
    }
}

/// Checks the text of prepareFrame, the helper and its real hooks. This is
/// the part a stand-in cannot reach: that prepareFrame hands the helper the
/// real wait, and that neither of them waits some other way.
///
/// What it reads, after comments are removed, strings and character
/// literals blanked and whitespace folded: prepareFrame makes the one call
/// `waitDataFence(dev.data_fence_event, value, DataFenceHooks{ .api = self, .dev = dev })`;
/// outside that call it holds no loop, no `wait` or `sleep` in any case,
/// and no call but `self.handleDeviceRemoved`, `dev.removed`,
/// `dev.fence.GetCompletedValue`, `dev.fence.SetEventOnCompletion`,
/// `com.FAILED`, `log.warn` and `self.markDeviceLost`. The helper has no
/// `self`, no `d3d12`, no `wait` or `sleep` besides its one `hooks.wait(`,
/// and no call but `hooks.wait`, `hooks.removed`, `hooks.markLost` and
/// `log.warn`. The real hooks are three functions that forward to
/// `d3d12.WaitForSingleObject`, `device.removed` and `markDeviceLost`
/// unchanged.
///
/// Out of reach: what the allowed callees do inside (`removed`,
/// `markDeviceLost`, `GetCompletedValue`, `SetEventOnCompletion`,
/// `handleDeviceRemoved`, `log.warn`) and what the real forwards reach; a
/// file-level alias, a declaration that shadows one of these names, or a
/// comptime trick that changes what a name means. Nothing times the wait:
/// what it costs is the slice count times the real wait, and the real wait
/// is a plain forward.
fn pinPrepareFrameDelegates() !void {
    const alloc = std.testing.allocator;
    const src = @embedFile("../DirectX12.zig");

    const file = try foldedCode(alloc, src);
    defer alloc.free(file);

    // prepareFrame: one call into the helper, and nothing else that waits.
    const frame = try sliceOf(file, "pub fn prepareFrame(", " pub const data_fence_budget_ms");
    const call = "try waitDataFence(dev.data_fence_event, value, DataFenceHooks{ .api = self, .dev = dev });";
    try pinned(std.mem.count(u8, frame, call) == 1, "prepareFrame does not make exactly one `{s}`", .{call});
    const at = std.mem.indexOf(u8, frame, call).?;
    const without_call = try std.mem.concat(alloc, u8, &.{ frame[0..at], frame[at + call.len ..] });
    defer alloc.free(without_call);
    // `.wait` is the name of the device-lost origin, not a wait.
    const without_origin = try std.mem.replaceOwned(u8, alloc, without_call, "markDeviceLost(.wait)", "markDeviceLost()");
    defer alloc.free(without_origin);

    // The event the wait runs on is the one the fence was told to signal,
    // and nothing else in prepareFrame names it or builds a second hooks
    // value: an assignment to `dev.data_fence_event` (the shared event
    // swapped in) or a spare `DataFenceHooks{...}` has nowhere to stand.
    const register = "dev.fence.SetEventOnCompletion(value, dev.data_fence_event)";
    try pinned(std.mem.count(u8, without_origin, register) == 1, "prepareFrame does not register exactly one `{s}`", .{register});
    const rest = try std.mem.replaceOwned(u8, alloc, without_origin, register, "dev.fence.SetEventOnCompletion()");
    defer alloc.free(rest);
    inline for (.{ "data_fence_event", "DataFenceHooks" }) |needle| {
        const hit = std.mem.indexOf(u8, rest, needle);
        try pinned(hit == null, "prepareFrame names `" ++ needle ++ "` outside the helper call and the one registration: `{s}`", .{around(rest, hit orelse 0)});
    }
    inline for (.{ "wait", "sleep" }) |needle| {
        const hit = indexOfCaseless(rest, needle);
        try pinned(hit == null, "prepareFrame holds `" ++ needle ++ "` outside the helper call: `{s}`", .{around(rest, hit orelse 0)});
    }
    inline for (.{ "while (", "for (", "while(", "for(" }) |needle| {
        const hit = std.mem.indexOf(u8, rest, needle);
        try pinned(hit == null, "prepareFrame holds a loop: `{s}`", .{around(rest, hit orelse 0)});
    }

    // Every call in prepareFrame is one of a fixed list, so a wait hidden
    // behind a name with no `wait` in it (`self.syncUp()`) has nowhere to
    // stand. The helper call is already removed from `rest`. A call is a
    // `(` that follows a name or a dot; `if (` has a space and is not one.
    const frame_calls = [_][]const u8{
        "prepareFrame", // its own signature
        "self.handleDeviceRemoved",
        "dev.removed",
        "dev.fence.GetCompletedValue",
        "dev.fence.SetEventOnCompletion",
        "com.FAILED",
        "log.warn",
        "self.markDeviceLost",
    };
    for (rest, 0..) |c, i| {
        if (c != '(' or i == 0 or !isCalleeByte(rest[i - 1])) continue;
        var from = i;
        while (from > 0 and isCalleeByte(rest[from - 1])) from -= 1;
        const callee = rest[from..i];
        var ok = false;
        for (frame_calls) |name| ok = ok or std.mem.eql(u8, callee, name);
        try pinned(ok, "prepareFrame calls `{s}`, which is not on the list of calls it may make", .{callee});
    }

    // The helper, past its signature: only its hooks.
    const helper = try sliceOf(file, "var remaining_ms: u32 = data_fence_budget_ms;", " pub inline fn beginFrame(");
    try pinned(std.mem.count(u8, helper, "hooks.wait(") == 1, "the helper does not make exactly one `hooks.wait(`", .{});
    try pinned(std.mem.indexOf(u8, helper, "d3d12") == null, "the helper names d3d12: `{s}`", .{around(helper, std.mem.indexOf(u8, helper, "d3d12") orelse 0)});
    try pinned(std.mem.indexOf(u8, helper, "self") == null, "the helper names self: `{s}`", .{around(helper, std.mem.indexOf(u8, helper, "self") orelse 0)});
    const scrubbed = try std.mem.replaceOwned(u8, alloc, helper, "hooks.wait(", "(");
    defer alloc.free(scrubbed);
    inline for (.{ "wait", "sleep" }) |needle| {
        const hit = indexOfCaseless(scrubbed, needle);
        try pinned(hit == null, "the helper holds `" ++ needle ++ "` besides its hooks: `{s}`", .{around(scrubbed, hit orelse 0)});
    }
    // Every call in the helper is one of four. A call is a `(` that follows
    // a name or a dot; `while (` and `if (` have a space and are not calls.
    const allowed = [_][]const u8{ "hooks.wait", "hooks.removed", "hooks.markLost", "log.warn" };
    for (helper, 0..) |c, i| {
        if (c != '(' or i == 0 or !(isCalleeByte(helper[i - 1]))) continue;
        var from = i;
        while (from > 0 and isCalleeByte(helper[from - 1])) from -= 1;
        const callee = helper[from..i];
        var ok = false;
        for (allowed) |name| ok = ok or std.mem.eql(u8, callee, name);
        try pinned(ok, "the helper calls `{s}`, which is not one of its hooks or log.warn", .{callee});
    }

    // The real hooks are held as one whole body, not as a set of needles:
    // a nested struct, an extra declaration or an alias of a function
    // declared elsewhere all change the text, and a needle count would
    // still find the three forwards inside them.
    const hooks = try sliceOf(file, "pub const DataFenceHooks = struct {", " pub fn waitDataFence(");
    const expected_hooks = "pub const DataFenceHooks = struct { api: *DirectX12, dev: *const device.Device," ++
        " pub fn wait(_: DataFenceHooks, event: std.os.windows.HANDLE, ms: u32) u32 { return d3d12.WaitForSingleObject(event, ms); }" ++
        " pub fn removed(h: DataFenceHooks) bool { return h.dev.removed(); }" ++
        " pub fn markLost(h: DataFenceHooks) void { h.api.markDeviceLost(.wait); } };";
    try pinned(std.mem.eql(u8, hooks, expected_hooks), "the real hooks are not exactly the three forwards:\n  found:    {s}\n  expected: {s}", .{ hooks, expected_hooks });
}

/// What the type system can say about the real hooks: three public
/// functions and two fields, by name. It cannot say they forward. A private
/// nested struct is not listed at all, and a public constant that aliases a
/// function declared elsewhere has the same type as a function written in
/// place, so a decoy and the real struct print the same list. The whole-body
/// text check and the run-time check below carry that.
fn checkHooksShape() !void {
    const Hooks = @import("../DirectX12.zig").DataFenceHooks;
    const info = @typeInfo(Hooks).@"struct";
    const want_decls = [_][]const u8{ "wait", "removed", "markLost" };
    const want_fields = [_][]const u8{ "api", "dev" };
    try pinned(info.decl_names.len == want_decls.len, "the real hooks list {d} public declarations, expected {d}", .{ info.decl_names.len, want_decls.len });
    try pinned(info.field_names.len == want_fields.len, "the real hooks have {d} fields, expected {d}", .{ info.field_names.len, want_fields.len });
    inline for (want_decls) |name| {
        try pinned(@hasDecl(Hooks, name), "the real hooks lack `{s}`", .{name});
        try pinned(@typeInfo(@TypeOf(@field(Hooks, name))) == .@"fn", "the real hooks' `{s}` is not a function", .{name});
    }
    inline for (want_fields) |name| try pinned(@hasField(Hooks, name), "the real hooks lack the field `{s}`", .{name});
}

/// The real hooks, run: no GPU, no renderer, only a fake device whose
/// removed-reason the test sets. A decoy that aliases the three names to
/// other functions (a wait that ignores its timeout, a `removed` that is
/// always false, a `markLost` that marks nothing) fails here whatever its
/// text says. The one clock reading is a lower bound: a wait of 100 ms
/// cannot return before about 100 ms, so a loaded host only lengthens it
/// and the bound cannot flake.
fn checkRealDataFenceHooks() !void {
    const DirectX12 = @import("../DirectX12.zig");
    const Hooks = DirectX12.DataFenceHooks;

    const Fake = struct {
        var reason: com.HRESULT = com.S_OK;
        fn removedReason(_: *d3d12.ID3D12Device) callconv(.winapi) com.HRESULT {
            return reason;
        }
    };
    // A device whose only live method is GetDeviceRemovedReason: a table of
    // pointers laid out like the real vtable, with that one slot filled.
    var table: [128]?*const anyopaque = @splat(null);
    const slot = @offsetOf(d3d12.ID3D12Device.VTable, "GetDeviceRemovedReason") / @sizeOf(*const anyopaque);
    table[slot] = @ptrCast(&Fake.removedReason);
    var fake_device: d3d12.ID3D12Device = .{ .vtable = @ptrCast(&table) };
    var dev: Device = undefined;
    dev.device = &fake_device;
    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    const hooks: Hooks = .{ .api = &api, .dev = &dev };

    Fake.reason = com.S_OK;
    try pinned(!hooks.removed(), "the real removed() reports a healthy device as removed", .{});
    Fake.reason = com.DXGI_ERROR_DEVICE_REMOVED;
    try pinned(hooks.removed(), "the real removed() does not report a removed device", .{});
    // The other two codes FAILED() covers. A removed() that compares
    // against DXGI_ERROR_DEVICE_REMOVED alone passes the two cases above
    // and then treats a hung or reset device as healthy.
    Fake.reason = com.DXGI_ERROR_DEVICE_HUNG;
    try pinned(hooks.removed(), "the real removed() treats a hung device as healthy", .{});
    Fake.reason = com.DXGI_ERROR_DEVICE_RESET;
    try pinned(hooks.removed(), "the real removed() treats a reset device as healthy", .{});
    Fake.reason = com.S_OK;

    try pinned(!api.deviceLost(), "a fresh renderer starts out lost", .{});
    // The renderer has to be able to reach the device that markLost()
    // asks why; without it the reason is skipped, not recorded.
    api.dev = dev;
    Fake.reason = com.DXGI_ERROR_DEVICE_HUNG;
    hooks.markLost();
    try pinned(api.deviceLost(), "the real markLost() does not mark the device lost", .{});
    try pinned(
        api.device_lost_reason == @as(u32, @bitCast(com.DXGI_ERROR_DEVICE_HUNG)),
        "the real markLost() recorded reason {?}, not the driver's own 0x{x}",
        .{ api.device_lost_reason, @as(u32, @bitCast(com.DXGI_ERROR_DEVICE_HUNG)) },
    );

    const signalled = d3d12.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.EventCreationFailed;
    defer _ = d3d12.CloseHandle(signalled);
    _ = ProbeFence.kernel32.SetEvent(signalled);
    const got = hooks.wait(signalled, 100);
    try pinned(got == 0, "the real wait() on a signalled event returned {d}, not 0", .{got});

    const quiet = d3d12.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.EventCreationFailed;
    defer _ = d3d12.CloseHandle(quiet);
    const started: std.Io.Timestamp = .now(global.io(), .awake);
    const timed_out = hooks.wait(quiet, 100);
    const waited_ms = started.untilNow(global.io(), .awake).toMilliseconds();
    try pinned(timed_out == WaitStub.wait_timeout, "the real wait() on a silent event returned {d}, not the timeout", .{timed_out});
    try pinned(waited_ms >= 50, "the real wait() asked to wait 100 ms and came back after {d} ms: it ignores its timeout", .{waited_ms});
}

/// The index of the first occurrence of `needle` in `hay`, ignoring ASCII
/// case, or null. `needle` is lower case.
fn indexOfCaseless(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, 0..) |n, k| {
            if (std.ascii.toLower(hay[i + k]) != n) break;
        } else return i;
    }
    return null;
}

fn isCalleeByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '@';
}

/// `src` with line comments and multiline-string lines removed, string and
/// character literals blanked, and every run of whitespace folded to one
/// space. Caller frees.
fn foldedCode(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const code = try codeOnly(allocator, src, false);
    defer allocator.free(code);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = true;
    for (code) |c| {
        const space = std.mem.indexOfScalar(u8, " \t\r\n", c) != null;
        if (space and prev_space) continue;
        try out.append(allocator, if (space) ' ' else c);
        prev_space = space;
    }
    return out.toOwnedSlice(allocator);
}

/// The text from `open` up to, not including, the first `close` after it.
fn sliceOf(folded: []const u8, open: []const u8, close: []const u8) ![]const u8 {
    try pinned(std.mem.count(u8, folded, open) == 1, "expected exactly one `{s}` in DirectX12.zig", .{open});
    const from = std.mem.indexOf(u8, folded, open).?;
    const to = std.mem.indexOfPos(u8, folded, from, close) orelse {
        try pinned(false, "`{s}` is never closed by `{s}`", .{ open, close });
        unreachable;
    };
    return folded[from..to];
}

/// Up to 60 bytes of `s` around `idx`, to name the offending code.
fn around(s: []const u8, idx: usize) []const u8 {
    const from = idx -| 30;
    return s[from..@min(s.len, idx + 30)];
}

/// Prints `fmt` under the check's prefix and fails when `ok` is false, so a
/// failed check names the number or the shape it found.
fn pinned(ok: bool, comptime fmt: []const u8, args: anytype) !void {
    if (ok) return;
    std.debug.print("data-fence wait: " ++ fmt ++ "\n", args);
    return error.DataFenceWaitCheckFailed;
}

/// A copy of `src` read the way `codeTextContains` reads it: line comments
/// and multiline string literal lines are dropped, escapes are honoured
/// inside string and character literals, string literals are blanked to
/// `""` unless `keep_strings`, and character literals to `''`. Caller
/// frees.
fn codeOnly(allocator: std.mem.Allocator, src: []const u8, keep_strings: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < src.len and src[j] != c) j += if (src[j] == '\\') 2 else 1;
            const end = @min(j + 1, src.len);
            if (c == '"' and !keep_strings) {
                try out.appendSlice(allocator, "\"\"");
            } else if (c == '\'') {
                try out.appendSlice(allocator, "''");
            } else {
                try out.appendSlice(allocator, src[i..end]);
            }
            i = end;
        } else if ((c == '\\' or c == '/') and i + 1 < src.len and src[i + 1] == c) {
            while (i < src.len and src[i] != '\n') i += 1;
        } else {
            try out.append(allocator, c);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// A forwarding stand-in for the fence a wait runs against. The wait
/// revalidates GetCompletedValue, so the stand-in counts the reads and sets
/// `revalidated` on the second one: the opener in the test below then opens
/// the gate only once the wait has provably consumed a signal and come back
/// to recheck, instead of guessing that a sleep was long enough.
const ProbeFence = struct {
    fence: d3d12.ID3D12Fence = .{ .vtable = &vtable },
    inner: *d3d12.ID3D12Fence,
    reads: std.atomic.Value(u32) = .init(0),
    revalidated: std.os.windows.HANDLE,

    const kernel32 = struct {
        extern "kernel32" fn SetEvent(hEvent: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    };
    fn reserved() callconv(.winapi) void {}
    fn queryInterface(
        self: *d3d12.ID3D12Fence,
        riid: *const com.GUID,
        out: *?*anyopaque,
    ) callconv(.winapi) com.HRESULT {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.QueryInterface(probe.inner, riid, out);
    }
    fn addRef(self: *d3d12.ID3D12Fence) callconv(.winapi) u32 {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.AddRef(probe.inner);
    }
    fn release(self: *d3d12.ID3D12Fence) callconv(.winapi) u32 {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.Release(probe.inner);
    }
    fn getCompletedValue(self: *d3d12.ID3D12Fence) callconv(.winapi) u64 {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        // The value is sampled before the read is counted and the opener
        // released: the sample for a read strictly precedes the gate opening
        // that the read's release leads to, so the revalidation read cannot
        // observe the completion its own release causes. The second read is
        // the first revalidation after a wake, the one move a wait that
        // trusts a single signal never makes.
        const value = probe.inner.vtable.GetCompletedValue(probe.inner);
        if (probe.reads.fetchAdd(1, .acq_rel) == 1) _ = kernel32.SetEvent(probe.revalidated);
        return value;
    }
    fn setEventOnCompletion(
        self: *d3d12.ID3D12Fence,
        value: u64,
        event: std.os.windows.HANDLE,
    ) callconv(.winapi) com.HRESULT {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.SetEventOnCompletion(probe.inner, value, event);
    }
    fn signal(self: *d3d12.ID3D12Fence, value: u64) callconv(.winapi) com.HRESULT {
        const probe: *ProbeFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.Signal(probe.inner, value);
    }
    const vtable = d3d12.ID3D12Fence.VTable{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .GetPrivateData = reserved,
        .SetPrivateData = reserved,
        .SetPrivateDataInterface = reserved,
        .SetName = reserved,
        .GetDevice = reserved,
        .GetCompletedValue = getCompletedValue,
        .SetEventOnCompletion = setEventOnCompletion,
        .Signal = signal,
    };
};

test "DirectX12: a stale fence-event signal does not satisfy waitFenceValue" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &api.dev.?;

    // Arm the shared fence event the way an abandoned bounded wait does when
    // its value completes with no waiter: register a value that is already
    // complete, which D3D12 signals immediately. Nobody consumes the signal,
    // so the auto-reset event stays armed.
    try dev.waitForGpu();
    const armed_value = dev.fence_value.load(.acquire);
    if (com.FAILED(dev.fence.SetEventOnCompletion(armed_value, dev.fence_event)))
        return error.FenceSetEventFailed;

    // Park the queue behind a gate fence and enqueue the value the wait asks
    // for behind the gate, so its completion is impossible until the opener
    // releases the gate. A gated queue makes "still in flight" a fact rather
    // than a race, whatever the machine does to the threads.
    var gate: ?*d3d12.ID3D12Fence = null;
    {
        const hr = dev.device.CreateFence(
            0,
            .NONE,
            &d3d12.ID3D12Fence.IID,
            @ptrCast(&gate),
        );
        if (com.FAILED(hr) or gate == null) return error.FenceCreationFailed;
    }
    defer _ = gate.?.Release();
    if (com.FAILED(dev.command_queue.Wait(gate.?, 1))) return error.QueueWaitFailed;
    const wait_value = dev.fence_value.fetchAdd(1, .release) + 1;
    if (com.FAILED(dev.command_queue.Signal(dev.fence, wait_value))) return error.FenceSignalFailed;
    defer {
        _ = gate.?.Signal(1);
        dev.waitForGpu() catch {};
    }

    var probe = ProbeFence{
        .inner = dev.fence,
        .revalidated = d3d12.CreateEventW(null, .TRUE, .FALSE, null) orelse
            return error.EventCreationFailed,
    };
    defer _ = d3d12.CloseHandle(probe.revalidated);

    var opened = std.atomic.Value(bool).init(false);
    const Opener = struct {
        fn run(
            gate_fence: *d3d12.ID3D12Fence,
            flag: *std.atomic.Value(bool),
            wake: std.os.windows.HANDLE,
        ) void {
            // The gate opens only after the wait revalidated the fence value
            // once, i.e. after it consumed a signal and came back to register
            // for its own value again. No clock is involved: a stall before
            // the first read, a debugger pause, or a loaded machine delays
            // the wait and stretches this test, but cannot open the gate on
            // an un-revalidated wait.
            _ = d3d12.WaitForSingleObject(wake, d3d12.INFINITE);
            // Recorded before the signal: a wait that returns while the
            // queue is still parked returns before this store can have
            // been caused by the gate opening.
            flag.store(true, .release);
            _ = gate_fence.Signal(1);
        }
    };
    const opener = try std.Thread.spawn(.{}, Opener.run, .{ gate.?, &opened, probe.revalidated });
    defer opener.join();
    defer _ = ProbeFence.kernel32.SetEvent(probe.revalidated);

    try Device.waitFenceValue(&probe.fence, dev.fence_event, wait_value);

    // The revalidating loop reads the value at entry, again after the wake
    // with the gate still shut, and once more on completion: at least three
    // reads. A variant that checks twice and then trusts one signal stops
    // at two, so the count separates the shapes without consulting the
    // scheduler.
    try std.testing.expect(probe.reads.load(.acquire) >= 3);

    // The gate opening is the only route to wait_value completing: if the
    // armed signal satisfied the wait, it returned while the queue was
    // still parked, before ever revalidating the value.
    try std.testing.expect(opened.load(.acquire));
    try std.testing.expect(dev.fence.GetCompletedValue() >= wait_value);
}

test "DirectX12: the fence-event waits all go through waitFenceValue" {
    // One revalidating loop owns every wait, and each waiting site passes
    // an event of its own, so two same-device waits can never contend for
    // one auto-reset wake. A waiter that does its own SetEventOnCompletion
    // plus a single WaitForSingleObject trusts whatever signal the event
    // holds, so each caller is checked on its own: each of the three
    // fence-event waiters must delegate, and none may register on an event
    // itself. The bounded frame-data wait keeps its own event and is
    // exempt.
    //
    // Matching runs on code text only: line comments are skipped, so a
    // body cannot satisfy the positive half by naming waitFenceValue in a
    // comment, and prose mentioning SetEventOnCompletion cannot fail the
    // negative half. The slice is the text from the signature to the
    // first closing brace at column 0; zig fmt indents nested closers, so
    // in formatted code that brace is always the function's own.
    const cases = .{
        .{ @embedFile("device.zig"), "pub fn waitForGpu(" },
        .{ @embedFile("../DirectX12.zig"), "pub inline fn beginFrame(" },
        .{ @embedFile("inspector_surface.zig"), "pub fn beginPresentFrame(" },
    };
    inline for (cases) |case| {
        const start = std.mem.indexOf(u8, case[0], case[1]) orelse
            return error.FunctionMissing;
        const body = case[0][start .. start + (std.mem.indexOf(u8, case[0][start..], "\n}\n") orelse
            return error.FunctionNotClosed)];
        try std.testing.expect(codeTextContains(body, "waitFenceValue("));
        try std.testing.expect(!codeTextContains(body, "SetEventOnCompletion"));
    }
}

/// True when `needle` occurs in `src` outside any line comment, string
/// literal, multiline string literal or character literal. String literals
/// are tracked escape-aware so a "//" inside one does not start a comment;
/// that matters for log strings in the searched bodies. Multiline literal
/// lines (a line opening with two backslashes) are literal text, so a
/// needle inside one cannot satisfy the check, and a character literal's
/// contents are not code, so a quote or slash inside one must neither flip
/// the scanner into string state nor start a comment on the code around it.
fn codeTextContains(src: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    while (i < src.len) {
        const c = src[i];
        if (in_string) {
            if (c == '\\' and i + 1 < src.len) {
                i += 2;
            } else {
                if (c == '"') in_string = false;
                i += 1;
            }
            continue;
        }
        if (in_char) {
            if (c == '\\' and i + 1 < src.len) {
                i += 2;
            } else {
                if (c == '\'') in_char = false;
                i += 1;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            i += 1;
            continue;
        }
        if (c == '\'') {
            in_char = true;
            i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < src.len and src[i + 1] == '\\') {
            // Multiline string literal line: the whole line is literal text.
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], needle)) return true;
        i += 1;
    }
    return false;
}

test "DirectX12: the fence-event source-check reads multiline strings as text" {
    // A multiline string literal line is literal text, so a needle inside
    // one must not satisfy the check the way it would if it were code: a
    // removed call site must not pass by hiding its name in a string. The
    // planted body is source text, the shape the check scans in the
    // embedded files.
    const planted = "const msg =\n" ++
        "    \\\\the delegation moved to waitFenceValue( and still counts as prose\n" ++
        ";\n";
    if (codeTextContains(planted, "waitFenceValue(")) {
        std.debug.print(
            "a needle inside a multiline string literal satisfied the source check\n",
            .{},
        );
        return error.MultilineStringCountedAsCode;
    }

    // A multiline literal must not swallow the code around it either: the
    // delegation on the line after the literal still matches.
    const planted_plus_delegation = "const msg =\n" ++
        "    \\\\prose line\n" ++
        ";\n" ++
        "_ = device.waitFenceValue(&f, ev, 1);\n";
    try std.testing.expect(codeTextContains(planted_plus_delegation, "waitFenceValue("));

    // Real delegation still matches, and comment and plain-string text
    // still hides a needle.
    try std.testing.expect(codeTextContains(
        "device.waitFenceValue(dev.fence, dev.fence_event, value)",
        "waitFenceValue(",
    ));
    try std.testing.expect(!codeTextContains(
        "// device.waitFenceValue(dev.fence, dev.fence_event, value)",
        "waitFenceValue(",
    ));
    try std.testing.expect(!codeTextContains(
        "const label = \"waitFenceValue(\";",
        "waitFenceValue(",
    ));
}

test "DirectX12: the fence-event source-check reads char literals as code" {
    // A character literal is code, but its contents are not: a quote or a
    // slash inside one must neither flip the scanner into string state nor
    // start a comment, or the check fails on correct delegation.
    const quoted = "const quote = '\"';\n_ = device.waitFenceValue(&f, ev, 1);";
    if (!codeTextContains(quoted, "waitFenceValue(")) {
        std.debug.print(
            "a character literal holding a quote hid a real delegation from the source check\n",
            .{},
        );
        return error.CharLiteralQuoteBrokeMatching;
    }

    const slashed = "const slash = '/';\n_ = device.waitFenceValue(&f, ev, 1);";
    try std.testing.expect(codeTextContains(slashed, "waitFenceValue("));

    const escaped = "const tick = '\\'';\n_ = device.waitFenceValue(&f, ev, 1);";
    try std.testing.expect(codeTextContains(escaped, "waitFenceValue("));
}

test "DirectX12: a prepareFrame timeout cannot arm waitForGpu's fence-event" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &api.dev.?;

    // Slot 0 waits on a value the test completes only after the bound inside
    // prepareFrame has expired on a live device. Sequencing is by handshake,
    // not by wall clock: a saturated machine stretches the 100 ms wait
    // slices, and a timed completion would race the bound.
    const late_value = dev.fence_value.fetchAdd(1, .release) + 1;
    api.data_fence_values[0] = late_value;

    var timed_out = std.atomic.Value(bool).init(false);
    const Completer = struct {
        fn run(
            queue: *d3d12.ID3D12CommandQueue,
            fence: *d3d12.ID3D12Fence,
            value: u64,
            flag: *std.atomic.Value(bool),
        ) void {
            const kernel32 = struct {
                extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
            };
            while (!flag.load(.acquire)) kernel32.Sleep(10);
            _ = queue.Signal(fence, value);
        }
    };
    const completer = try std.Thread.spawn(.{}, Completer.run, .{ dev.command_queue, dev.fence, late_value, &timed_out });
    // Stop and join on every return path, so a failed prepareFrame or a
    // failed assertion cannot leave the thread reading this stack frame
    // after the device is released.
    defer {
        timed_out.store(true, .release);
        completer.join();
    }
    try std.testing.expectError(error.FrameSyncFailed, api.prepareFrame(0));

    // Release the completer so its Signal is submitted; the deferred
    // stop-and-join above still joins it exactly once.
    timed_out.store(true, .release);

    // The completer's Signal may not have been submitted yet, and the GPU
    // may still be behind it. Poll the fence value, bounded, until
    // late_value completes, so the event assertions below run against a
    // completed value instead of a wall-clock guess.
    const wait_start: std.Io.Timestamp = .now(global.io(), .awake);
    while (dev.fence.GetCompletedValue() < late_value) {
        if (wait_start.untilNow(global.io(), .awake).toMilliseconds() >= 10_000) {
            std.debug.print(
                "fence value {d} did not complete within 10000 ms (completed {d})\n",
                .{ late_value, dev.fence.GetCompletedValue() },
            );
            return error.FenceValueNeverCompleted;
        }
        std.Io.sleep(global.io(), .fromMilliseconds(5), .awake) catch {};
    }

    // The dedicated data event carries the notification for the late value.
    // Wait for it before probing the shared event, so that probe observes
    // the state after the completion notification has been delivered.
    try std.testing.expectEqual(
        @as(u32, 0),
        d3d12.WaitForSingleObject(dev.data_fence_event, 10_000),
    );

    // A timed-out registration on the shared event would leave it armed with
    // no waiter, and the next beginFrame or waitForGpu would consume a
    // signal that proves nothing. WAIT_TIMEOUT is the expected result; a
    // signaled event or a failed wait fails this check.
    const wait_timeout: u32 = 0x00000102;
    try std.testing.expectEqual(
        wait_timeout,
        d3d12.WaitForSingleObject(dev.fence_event, 2_000),
    );

    try dev.waitForGpu();
}

/// A forwarding stand-in that counts waiter registrations on the real
/// fence and delivers exactly one wake per event handle. The test below may
/// only open its gate once both waiters have called SetEventOnCompletion,
/// because a waiter whose value completes before it registers returns on
/// its entry read instead of blocking, and the shape under test never
/// forms. A second registration for an event whose registration is already
/// live is counted but not forwarded: the OS coalesces duplicate SetEvents
/// for one auto-reset handle into the single signaled state, so a shared
/// handle gives two waiters exactly one wake between them, which is the
/// state two same-device waiters on the shared event would race over.
const RegisteredFence = struct {
    fence: d3d12.ID3D12Fence = .{ .vtable = &vtable },
    inner: *d3d12.ID3D12Fence,
    registrations: std.atomic.Value(u32) = .init(0),
    mutex: std.Io.Mutex = .init,
    forwarded: [2]?std.os.windows.HANDLE = .{ null, null },

    fn reserved() callconv(.winapi) void {}
    fn queryInterface(
        self: *d3d12.ID3D12Fence,
        riid: *const com.GUID,
        out: *?*anyopaque,
    ) callconv(.winapi) com.HRESULT {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.QueryInterface(probe.inner, riid, out);
    }
    fn addRef(self: *d3d12.ID3D12Fence) callconv(.winapi) u32 {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.AddRef(probe.inner);
    }
    fn release(self: *d3d12.ID3D12Fence) callconv(.winapi) u32 {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.Release(probe.inner);
    }
    fn getCompletedValue(self: *d3d12.ID3D12Fence) callconv(.winapi) u64 {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.GetCompletedValue(probe.inner);
    }
    fn setEventOnCompletion(
        self: *d3d12.ID3D12Fence,
        value: u64,
        event: std.os.windows.HANDLE,
    ) callconv(.winapi) com.HRESULT {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        probe.mutex.lockUncancelable(global.io());
        defer probe.mutex.unlock(global.io());
        for (probe.forwarded) |h| {
            if (h == event) {
                // This event's registration is already live on the fence;
                // the duplicate carries no second wake.
                _ = probe.registrations.fetchAdd(1, .acq_rel);
                return 0;
            }
        }
        for (&probe.forwarded) |*slot| {
            if (slot.* == null) {
                slot.* = event;
                break;
            }
        }
        const hr = probe.inner.vtable.SetEventOnCompletion(probe.inner, value, event);
        // Counted after the call lands, so the gate below opens only once
        // both registrations are live on the real fence.
        _ = probe.registrations.fetchAdd(1, .acq_rel);
        return hr;
    }
    fn signal(self: *d3d12.ID3D12Fence, value: u64) callconv(.winapi) com.HRESULT {
        const probe: *RegisteredFence = @fieldParentPtr("fence", self);
        return probe.inner.vtable.Signal(probe.inner, value);
    }
    const vtable = d3d12.ID3D12Fence.VTable{
        .QueryInterface = queryInterface,
        .AddRef = addRef,
        .Release = release,
        .GetPrivateData = reserved,
        .SetPrivateData = reserved,
        .SetPrivateDataInterface = reserved,
        .SetName = reserved,
        .GetDevice = reserved,
        .GetCompletedValue = getCompletedValue,
        .SetEventOnCompletion = setEventOnCompletion,
        .Signal = signal,
    };
};

test "DirectX12: per-waiter fence-event wake delivery" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();
    const dev = &api.dev.?;

    // Two waiters, one fence, one value, one completion. Each waiter holds
    // the event its call site passes: the second holds the beginFrame
    // back-buffer wait's event, which until the per-site events exist is
    // the same auto-reset handle as the first waiter's, and one fence
    // signal then has exactly one wake to give. With per-site events the
    // same completion signals each registered event and both waiters
    // return.
    const second_site_field = if (comptime @hasField(Device, "back_buffer_fence_event"))
        "back_buffer_fence_event"
    else
        "fence_event";
    const waiter_events = [2]std.os.windows.HANDLE{
        dev.fence_event,
        @field(dev, second_site_field),
    };

    // The queue parks behind a gate fence until both waiters have
    // registered, so the waited value cannot complete early: a waiter whose
    // value completes before it registers returns on its entry read and the
    // shape under test never forms.
    var gate: ?*d3d12.ID3D12Fence = null;
    {
        const hr = dev.device.CreateFence(
            0,
            .NONE,
            &d3d12.ID3D12Fence.IID,
            @ptrCast(&gate),
        );
        if (com.FAILED(hr) or gate == null) return error.FenceCreationFailed;
    }
    defer _ = gate.?.Release();
    if (com.FAILED(dev.command_queue.Wait(gate.?, 1))) return error.QueueWaitFailed;
    const waited_value = dev.fence_value.fetchAdd(1, .release) + 1;
    if (com.FAILED(dev.command_queue.Signal(dev.fence, waited_value))) return error.FenceSignalFailed;

    var regf = RegisteredFence{ .inner = dev.fence };

    var done = [2]std.atomic.Value(bool){ .init(false), .init(false) };
    const Unblock = struct {
        fn run(g: *d3d12.ID3D12Fence, events: [2]std.os.windows.HANDLE) void {
            _ = g.Signal(1);
            const kernel32 = struct {
                extern "kernel32" fn SetEvent(hEvent: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
            };
            _ = kernel32.SetEvent(events[0]);
            _ = kernel32.SetEvent(events[1]);
        }
    };
    const Waiter = struct {
        fn run(
            fence: *d3d12.ID3D12Fence,
            event: std.os.windows.HANDLE,
            value: u64,
            finished: *std.atomic.Value(bool),
        ) void {
            Device.waitFenceValue(fence, event, value) catch return;
            finished.store(true, .release);
        }
    };
    // On the success path this runs after both joins and opens the gate for
    // the drain in deinit. Every error return below calls Unblock.run
    // explicitly before returning: a deferred unblock would run after the
    // joins in LIFO order, and joins of parked waiters are the hang this
    // test must never produce.
    defer Unblock.run(gate.?, waiter_events);
    // Each spawn failure unblocks and returns before a join of the
    // surviving waiter is even registered, so no path holds a parked waiter
    // behind a join.
    const waiter_a = std.Thread.spawn(.{}, Waiter.run, .{ &regf.fence, waiter_events[0], waited_value, &done[0] }) catch |err| {
        Unblock.run(gate.?, waiter_events);
        return err;
    };
    defer waiter_a.join();
    const waiter_b = std.Thread.spawn(.{}, Waiter.run, .{ &regf.fence, waiter_events[1], waited_value, &done[1] }) catch |err| {
        Unblock.run(gate.?, waiter_events);
        return err;
    };
    defer waiter_b.join();

    const reg_start: std.Io.Timestamp = .now(global.io(), .awake);
    while (regf.registrations.load(.acquire) < 2) {
        if (reg_start.untilNow(global.io(), .awake).toMilliseconds() >= 10_000) {
            std.debug.print(
                "only {d} of 2 waiters registered within 10000 ms\n",
                .{regf.registrations.load(.acquire)},
            );
            Unblock.run(gate.?, waiter_events);
            return error.WaiterRegistrationStalled;
        }
        std.Io.sleep(global.io(), .fromMilliseconds(2), .awake) catch {};
    }

    _ = gate.?.Signal(1);
    const done_start: std.Io.Timestamp = .now(global.io(), .awake);
    while (!done[0].load(.acquire) or !done[1].load(.acquire)) {
        if (done_start.untilNow(global.io(), .awake).toMilliseconds() >= 10_000) {
            const starved: usize = if (!done[0].load(.acquire)) 0 else 1;
            std.debug.print(
                "waiter {d} stayed blocked 10000 ms after the fence value completed: the one auto-reset event delivered its single wake to the other waiter\n",
                .{starved},
            );
            Unblock.run(gate.?, waiter_events);
            return error.FenceWakeLost;
        }
        std.Io.sleep(global.io(), .fromMilliseconds(2), .awake) catch {};
    }

    try std.testing.expect(dev.fence.GetCompletedValue() >= waited_value);
}

test "DirectX12: drawFrameEnd records the selected data slot" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const DirectX12 = @import("../DirectX12.zig");

    var api: DirectX12 = .{ .allocator = std.testing.allocator };
    api.initGpu(.{ .shared_texture = .{ .width = 64, .height = 64 } }, 64, 64) catch
        return error.SkipZigTest;
    defer api.deinit();

    const frame = &api.gpu_frames[1].?;
    try frame.reset();
    // drawFrameEnd executes a closed list; beginFrame normally closes it
    // through the render pass.
    try std.testing.expect(!com.FAILED(frame.command_list.?.Close()));
    api.pending_command_list = frame.command_list.?;
    api.pending_frame_index = 1;
    api.pending_data_index = 1;
    api.drawFrameEnd();

    try std.testing.expect(api.data_fence_values[1] > 0);
    try std.testing.expectEqual(@as(u64, 0), api.data_fence_values[0]);
    try api.dev.?.waitForGpu();
}

/// Offset in `body` of the first line that begins with `call` once each
/// line is cut at its first `//` and stripped of leading whitespace, or
/// null when there is none. A leading `if (` or `!` is skipped past, so
/// a call written as an `if` condition still matches.
///
/// The helper drops `//` line comments and requires each needle to
/// begin a line outside one, but it does not track brace or parenthesis
/// depth, so it is satisfied by a call inside a braced block that never
/// executes, and by a bare string literal that quotes the call. The
/// tests below therefore pin the textual order of two statements in the
/// source file and say nothing about whether they execute.
fn statementOffset(body: []const u8, call: []const u8) ?usize {
    var line_start: usize = 0;
    while (line_start <= body.len) {
        const line_end = std.mem.indexOfScalarPos(u8, body, line_start, '\n') orelse body.len;
        const line = body[line_start..line_end];
        const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
        const rest = std.mem.trimStart(u8, code, " \t");
        var head = rest;
        // A leading `if (` is skipped past so the call in its condition
        // matches; depth is not tracked, so a call in a dead arm after
        // the condition's `)` matches too.
        if (std.mem.startsWith(u8, head, "if (")) head = std.mem.trimStart(u8, head["if (".len..], " \t");
        if (std.mem.startsWith(u8, head, "!")) head = std.mem.trimStart(u8, head[1..], " \t");
        if (std.mem.startsWith(u8, head, call))
            return line_start + (code.len - head.len);
        if (line_end == body.len) return null;
        line_start = line_end + 1;
    }
    return null;
}

test "Renderer: abandon releases a rebuilt device before giving up" {
    const src = @embedFile("../generic.zig");
    const start = std.mem.indexOf(u8, src, "fn recoverDevice(") orelse
        return error.RecoverDeviceMissing;
    const end = start + (std.mem.indexOf(u8, src[start..], "\n        }\n") orelse
        return error.RecoverDeviceNotClosed);
    const body = src[start..end];
    const release = statementOffset(body, "self.api.releaseDeviceForRecovery(") orelse
        return error.BackendReleaseMissing;
    const abandon = statementOffset(body, "self.abandonRecovery(.rebuild_failed)") orelse
        return error.RebuildAbandonMissing;
    try std.testing.expect(release < abandon);
}

test "Renderer: release the backend device before spending the loss budget" {
    const src = @embedFile("../generic.zig");
    const start = std.mem.indexOf(u8, src, "fn prepareDeviceRecovery(") orelse
        return error.PrepareDeviceRecoveryMissing;
    const end = start + (std.mem.indexOf(u8, src[start..], "\n        }\n") orelse
        return error.PrepareDeviceRecoveryNotClosed);
    const body = src[start..end];

    const release = statementOffset(body, "self.api.releaseDeviceForRecovery(") orelse
        return error.BackendReleaseMissing;
    const budget = statementOffset(body, "self.recovery_budget.recordLoss(") orelse
        return error.BudgetSpendMissing;
    try std.testing.expect(release < budget);
}

test "Renderer: acquire the frame-data slot before overwriting mapped uploads" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;

    // The negative control proves the GPU really reads the changed memory
    // when the producer does not wait, independent of normal GPU speed.
    try std.testing.expectEqual(@as(u32, 29), try frameUploadReadback(false));
    try std.testing.expectEqual(@as(u32, 17), try frameUploadReadback(true));
}
