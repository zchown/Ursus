const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const brd = root.brd;
const utils = root.utils;

pub const net_path = "nets/Alkaid-1280.bin";

pub const hidden_size = 1280;
pub const pairwise_size = hidden_size / 2;
pub const l1_size = 2 * pairwise_size;
pub const l2_size = 16;
pub const l2_in_size = 2 * l2_size;
pub const l3_size = 32;

pub const features_per_bucket = 2 * utils.num_pieces * utils.num_squares;

pub const NUM_KING_BUCKETS: usize = 16;
const NUM_OUTPUT_BUCKETS: usize = 8;
const EVAL_SCALE: f32 = 128.0;
const KING_BUCKETS_BASE: [32]u8 = [_]u8{
    0,  1,  2,  3,
    4,  5,  6,  7,
    8,  8,  9,  9,
    10, 10, 11, 11,
    12, 12, 13, 13,
    12, 12, 13, 13,
    14, 14, 15, 15,
    14, 14, 15, 15,
};

pub const num_features = NUM_KING_BUCKETS * features_per_bucket;

comptime {
    std.debug.assert(hidden_size % 2 == 0);
    std.debug.assert(l1_size == hidden_size);
}

const QA: i16 = 255;
const Q1: i32 = 128;
const Q: i32 = 64;
const ft_shift: u4 = 8;

const l1_dequant: f32 = 1.0 / @as(f32, @floatFromInt(Q1 << ft_shift));

const l1_bias_scale: i64 = Q * 256;
const l2_weight_scale: i64 = Q;
const l2_bias_scale: i64 = Q * Q * Q;
const l3_weight_scale: i64 = Q;
const l3_bias_scale: i64 = Q * Q * Q * Q;

const cache_line = std.atomic.cache_line;

inline fn flipRank(sq: u8) u8 {
    return (sq ^ 56);
}

inline fn flipFile(sq: u8) u8 {
    return (sq ^ 7);
}

inline fn shouldMirror(king_sq: u8) bool {
    return (king_sq & 7) >= 4;
}

fn orient(view: utils.Color, view_king_sq: u8, sq: u8) u8 {
    var oriented_sq: u8 = sq;
    if (view == utils.Color.Black) {
        oriented_sq = flipRank(oriented_sq);
    }
    if (shouldMirror(view_king_sq)) {
        oriented_sq = flipFile(oriented_sq);
    }
    return oriented_sq;
}

fn kingBucket(view: utils.Color, view_king_sq: u8) usize {
    const sq = orient(view, view_king_sq, view_king_sq);
    // ensure 0-32 index
    const rank: usize = sq >> 3;
    const file: usize = sq & 7;
    return KING_BUCKETS_BASE[rank * 4 + file];
}

pub fn featureIndex(
    view: utils.Color,
    view_king_sq: u8,
    piece_color: utils.Color,
    piece_type: utils.Pieces,
    sq: u8,
) usize {
    const oriented_sq = orient(view, view_king_sq, sq);
    const king_bucket = kingBucket(view, view_king_sq);
    const is_enemy: usize = @intFromBool(piece_color != view);
    const piece_index = is_enemy * utils.num_pieces + @as(usize, @intFromEnum(piece_type));
    return king_bucket * features_per_bucket + piece_index * utils.num_squares + @as(usize, oriented_sq);
}

// extern so that it can't be reordered by the compiler
pub const NetworkWeights = extern struct {
    // align to cache line for purposes of simd
    ft_weights: [num_features][hidden_size]i16 align(cache_line),
    ft_biases: [hidden_size]i16 align(cache_line),

    l1_weights: [l1_size][NUM_OUTPUT_BUCKETS][l2_size]i8 align(cache_line),
    l1_biases: [NUM_OUTPUT_BUCKETS][l2_size]i32 align(cache_line),

    l2_weights: [l2_in_size][NUM_OUTPUT_BUCKETS][l3_size]i32 align(cache_line),
    l2_biases: [NUM_OUTPUT_BUCKETS][l3_size]i32 align(cache_line),

    l3_weights: [l3_size][NUM_OUTPUT_BUCKETS]i32 align(cache_line),
    l3_biases: [NUM_OUTPUT_BUCKETS]i32,
};

// double check size
pub const net_data_bytes: usize = blk: {
    var n: usize = 0;
    n += num_features * hidden_size * @sizeOf(i16);
    n += hidden_size * @sizeOf(i16);
    n += l1_size * NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i8);
    n += NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i32);
    n += l2_in_size * NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32);
    n += NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32);
    n += l3_size * NUM_OUTPUT_BUCKETS * @sizeOf(i32);
    n += NUM_OUTPUT_BUCKETS * @sizeOf(i32);
    break :blk n;
};

comptime {
    var off: usize = 0;
    std.debug.assert(@offsetOf(NetworkWeights, "ft_weights") == off);
    off += num_features * hidden_size * @sizeOf(i16);
    std.debug.assert(@offsetOf(NetworkWeights, "ft_biases") == off);
    off += hidden_size * @sizeOf(i16);
    std.debug.assert(@offsetOf(NetworkWeights, "l1_weights") == off);
    off += l1_size * NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i8);
    std.debug.assert(@offsetOf(NetworkWeights, "l1_biases") == off);
    off += NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i32);
    std.debug.assert(@offsetOf(NetworkWeights, "l2_weights") == off);
    off += l2_in_size * NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32);
    std.debug.assert(@offsetOf(NetworkWeights, "l2_biases") == off);
    off += NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32);
    std.debug.assert(@offsetOf(NetworkWeights, "l3_weights") == off);
    off += l3_size * NUM_OUTPUT_BUCKETS * @sizeOf(i32);
    std.debug.assert(@offsetOf(NetworkWeights, "l3_biases") == off);
    off += NUM_OUTPUT_BUCKETS * @sizeOf(i32);
    std.debug.assert(off == net_data_bytes);

    const actual_len = @embedFile(net_path).len;
    if (actual_len < net_data_bytes or actual_len > @sizeOf(NetworkWeights)) @compileError(std.fmt.comptimePrint(
        \\net file size mismatch
        \\  file     : {d} bytes
        \\  expected : {d} bytes of data ({d} with tail padding)
        \\  diff     : {d} bytes
        \\expected breakdown:
        \\  ft_weights {d}  (i16)
        \\  ft_biases  {d}  (i16)
        \\  l1_weights {d}  (i8)
        \\  l1_biases  {d}  (i32)
        \\  l2_weights {d}  (i32)
        \\  l2_biases  {d}  (i32)
        \\  l3_weights {d}  (i32)
        \\  l3_biases  {d}  (i32)
    , .{
        actual_len,
        net_data_bytes,
        @sizeOf(NetworkWeights),
        @as(i64, @intCast(actual_len)) - @as(i64, @intCast(net_data_bytes)),
        num_features * hidden_size * @sizeOf(i16),
        hidden_size * @sizeOf(i16),
        l1_size * NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i8),
        NUM_OUTPUT_BUCKETS * l2_size * @sizeOf(i32),
        l2_in_size * NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32),
        NUM_OUTPUT_BUCKETS * l3_size * @sizeOf(i32),
        l3_size * NUM_OUTPUT_BUCKETS * @sizeOf(i32),
        NUM_OUTPUT_BUCKETS * @sizeOf(i32),
    }));
}

const net_tail_padding: usize = @sizeOf(NetworkWeights) - @embedFile(net_path).len;

const embedded_nnue_bytes align(@alignOf(NetworkWeights)) =
    @embedFile(net_path).* ++ [_]u8{0} ** net_tail_padding;

const net_weights: *const NetworkWeights = @ptrCast(&embedded_nnue_bytes);

var l1_biases_f: [NUM_OUTPUT_BUCKETS][l2_size]f32 = undefined;
var l2_weights_f: [NUM_OUTPUT_BUCKETS][l2_in_size][l3_size]f32 = undefined;
var l2_biases_f: [NUM_OUTPUT_BUCKETS][l3_size]f32 = undefined;
var l3_weights_f: [NUM_OUTPUT_BUCKETS][l3_size]f32 = undefined;
var l3_biases_f: [NUM_OUTPUT_BUCKETS]f32 = undefined;

fn dequant(x: i32, scale: i64) f32 {
    return @floatCast(@as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(scale)));
}

pub fn initWeights() void {
    const w = net_weights;
    for (0..NUM_OUTPUT_BUCKETS) |b| {
        for (0..l2_size) |o| {
            l1_biases_f[b][o] = dequant(w.l1_biases[b][o], l1_bias_scale);
        }
        for (0..l3_size) |o| {
            for (0..l2_in_size) |j| {
                l2_weights_f[b][j][o] = dequant(w.l2_weights[j][b][o], l2_weight_scale);
            }
            l2_biases_f[b][o] = dequant(w.l2_biases[b][o], l2_bias_scale);
            l3_weights_f[b][o] = dequant(w.l3_weights[o][b], l3_weight_scale);
        }
        l3_biases_f[b] = dequant(w.l3_biases[b], l3_bias_scale);
    }
}

pub const Accumulator = struct {
    vals: [hidden_size]i16 align(cache_line),

    fn addFeature(self: *Accumulator, feature_idx: usize) void {
        const row = &net_weights.ft_weights[feature_idx];
        for (&self.vals, row) |*v, w| v.* +%= w;
    }

    fn subFeature(self: *Accumulator, feature_idx: usize) void {
        const row = &net_weights.ft_weights[feature_idx];
        for (&self.vals, row) |*v, w| v.* -%= w;
    }
};

fn refreshPerspective(gs: *const brd.GameState, state: *NNUEState, view: utils.Color) void {
    const c = @intFromEnum(view);
    const king_sq: u8 = gs.cur_position.kingSquare(view);
    state.king_squares[c] = king_sq;

    const acc = &state.accumulators[c];
    acc.vals = net_weights.ft_biases;

    for (std.meta.tags(utils.Color)) |piece_color| {
        for (std.meta.tags(utils.Pieces)) |piece| {
            if (piece == .None) continue;
            var bb = gs.cur_position.getPieceColorBoard(piece, piece_color);
            while (bb != 0) {
                const sq: u8 = @intCast(@ctz(bb));
                acc.addFeature(featureIndex(view, king_sq, piece_color, piece, sq));
                bb &= bb - 1;
            }
        }
    }

    state.needs_refresh[c] = false;
    state.computed[c] = true;
}

const FeatureDelta = struct {
    color: utils.Color,
    piece: utils.Pieces,
    sq: u8,
};

const Dirty = struct {
    adds: [2]FeatureDelta = undefined,
    subs: [2]FeatureDelta = undefined,
    num_adds: u8 = 0,
    num_subs: u8 = 0,
};

const NNUEState = struct {
    accumulators: [utils.num_colors]Accumulator,
    king_squares: [utils.num_colors]u8,
    dirty: Dirty,
    needs_refresh: [utils.num_colors]bool,
    computed: [utils.num_colors]bool,
};

fn kingSlot(view: utils.Color, king_sq: u8) usize {
    const mirror: usize = @intFromBool(shouldMirror(king_sq));
    return mirror * NUM_KING_BUCKETS + kingBucket(view, king_sq);
}

pub const NNUEStack = struct {
    states: [utils.max_game_moves + 1]NNUEState,
    current: usize,

    pub fn init() NNUEStack {
        var s: NNUEStack = undefined;
        s.current = 0;
        s.states[0].dirty = .{};
        s.states[0].king_squares = [_]u8{0} ** utils.num_colors;
        s.states[0].needs_refresh = [_]bool{false} ** utils.num_colors;
        s.states[0].computed = [_]bool{false} ** utils.num_colors;
        return s;
    }

    pub inline fn top(self: *NNUEStack) *NNUEState {
        return &self.states[self.current];
    }

    pub fn push(self: *NNUEStack) void {
        const parent = &self.states[self.current];
        const next = &self.states[self.current + 1];
        next.king_squares = parent.king_squares;
        next.dirty = .{};
        next.needs_refresh = [_]bool{false} ** utils.num_colors;
        next.computed = [_]bool{false} ** utils.num_colors;
        self.current += 1;
    }

    pub inline fn pop(self: *NNUEStack) void {
        if (self.current > 0) self.current -= 1;
    }

    pub fn pushAndUpdate(self: *NNUEStack, gs: *const brd.GameState, m: brd.Move) void {
        const parent = &self.states[self.current];
        const next = &self.states[self.current + 1];

        next.dirty = .{};
        const changes = gs.dirtyPieces(m);
        for (changes.removedSlice()) |r| {
            next.dirty.subs[next.dirty.num_subs] = .{ .color = r.piece.color, .piece = r.piece.piece, .sq = r.sq };
            next.dirty.num_subs += 1;
        }
        for (changes.addedSlice()) |a| {
            next.dirty.adds[next.dirty.num_adds] = .{ .color = a.piece.color, .piece = a.piece.piece, .sq = a.sq };
            next.dirty.num_adds += 1;
        }

        next.king_squares = parent.king_squares;
        for (next.dirty.adds[0..next.dirty.num_adds]) |a| {
            if (a.piece == .King) next.king_squares[@intFromEnum(a.color)] = a.sq;
        }

        for (0..utils.num_colors) |c| {
            const view: utils.Color = @enumFromInt(c);
            next.needs_refresh[c] = kingSlot(view, parent.king_squares[c]) != kingSlot(view, next.king_squares[c]);
            next.computed[c] = false;
        }

        self.current += 1;
    }

    fn ensureComputed(self: *NNUEStack, gs: *const brd.GameState) void {
        for (0..utils.num_colors) |c| {
            if (self.states[self.current].computed[c]) continue;
            const view: utils.Color = @enumFromInt(c);

            var first = self.current;
            while (first > 0 and !self.states[first - 1].computed[c]) first -= 1;

            var must_refresh = (first == 0);
            var k = first;
            while (k <= self.current) : (k += 1) {
                if (self.states[k].needs_refresh[c]) must_refresh = true;
            }

            if (must_refresh) {
                refreshPerspective(gs, &self.states[self.current], view);
            } else {
                var j = first;
                while (j <= self.current) : (j += 1) {
                    applyDelta(&self.states[j], &self.states[j - 1], view);
                }
            }
        }
    }
};

fn applyDelta(state: *NNUEState, parent: *const NNUEState, view: utils.Color) void {
    const c = @intFromEnum(view);
    const king_sq = state.king_squares[c];
    const acc = &state.accumulators[c];
    acc.* = parent.accumulators[c];

    for (state.dirty.subs[0..state.dirty.num_subs]) |s| {
        acc.subFeature(featureIndex(view, king_sq, s.color, s.piece, s.sq));
    }
    for (state.dirty.adds[0..state.dirty.num_adds]) |a| {
        acc.addFeature(featureIndex(view, king_sq, a.color, a.piece, a.sq));
    }
    state.computed[c] = true;
}

pub fn refreshStack(stack: *NNUEStack, gs: *const brd.GameState) void {
    const state = stack.top();
    refreshPerspective(gs, state, .White);
    refreshPerspective(gs, state, .Black);
    state.dirty = .{};
}

fn materialBucket(gs: *const brd.GameState) usize {
    const piece_count: usize = @popCount(gs.cur_position.getOccupancy());
    return @min((piece_count -| 2) / 4, NUM_OUTPUT_BUCKETS - 1);
}

fn pairwise(acc: *const Accumulator, out: *[pairwise_size]u8) void {
    for (0..pairwise_size) |i| {
        const a: u16 = @intCast(std.math.clamp(acc.vals[i], 0, QA));
        const b: u16 = @intCast(std.math.clamp(acc.vals[i + pairwise_size], 0, QA));
        out[i] = @intCast((a * b) >> ft_shift);
    }
}

pub fn evaluate(stack: *NNUEStack, side_to_move: utils.Color, gs: *const brd.GameState) i32 {
    stack.ensureComputed(gs);
    const state = stack.top();
    const bucket = materialBucket(gs);
    const stm: usize = @intFromEnum(side_to_move);
    const nstm = stm ^ 1;

    var ft_out: [l1_size]u8 = undefined;
    pairwise(&state.accumulators[stm], ft_out[0..pairwise_size]);
    pairwise(&state.accumulators[nstm], ft_out[pairwise_size..l1_size]);

    var sums = [_]i32{0} ** l2_size;
    for (ft_out, 0..) |x, j| {
        if (x == 0) continue;
        const w = &net_weights.l1_weights[j][bucket];
        for (0..l2_size) |o| sums[o] += @as(i32, x) * w[o];
    }

    var hl2: [l2_in_size]f32 = undefined;
    for (0..l2_size) |o| {
        const x = @as(f32, @floatFromInt(sums[o])) * l1_dequant + l1_biases_f[bucket][o];
        hl2[o] = std.math.clamp(x, 0.0, 1.0);
        hl2[l2_size + o] = @min(x * x, 1.0);
    }

    var hl3: [l3_size]f32 = l2_biases_f[bucket];
    for (0..l2_in_size) |j| {
        for (0..l3_size) |o| hl3[o] += l2_weights_f[bucket][j][o] * hl2[j];
    }
    for (&hl3) |*v| v.* = std.math.clamp(v.*, 0.0, 1.0);

    var dot: f32 = 0.0;
    for (0..l3_size) |o| dot += l3_weights_f[bucket][o] * hl3[o];
    const out = l3_biases_f[bucket] + dot;

    const scaled = @round(out * EVAL_SCALE);
    return @intFromFloat(std.math.clamp(scaled, -32000.0, 32000.0));
}
