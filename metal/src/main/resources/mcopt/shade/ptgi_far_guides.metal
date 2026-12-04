// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Exterior height columns traced independently of the exact local voxel scene. The four
// underlying block extents reject subsurface raster fragments, roofs and unobserved edges.
struct GiFarCell { int bounds[4]; uint topColor[4], wallColor[4], emission[4], flags; };
struct GiFarParams { float4 origin; uint4 info; };
static float3 giFarRgb(uint c) {
    float3 q = float3(c & 255u, (c >> 8) & 255u, (c >> 16) & 255u) / 255.0;
    return q * q;
}
static uint giFarCellIndex(float2 xz, uint side) {
    int2 xy = int2(floor(xz * .5));
    return any(xy < 0) || any(xy >= int(side)) ? 0xffffffffu : uint(xy.x + xy.y * int(side));
}
static uint giFarSub(float2 xz) {
    uint2 bits=uint2(floor(xz))&1u;
    return bits.x+2u*bits.y;
}
static bool giFarBounds(float2 xz, uint side, device const GiFarCell *cells, thread int2 &bounds, thread uint &index, bool primary) {
    index = giFarCellIndex(xz, side);
    if (index == 0xffffffffu) return false;
    uint pos=giFarSub(xz);
    device const GiFarCell &c = cells[index];
    if ((c.flags & (1u << (pos + (primary ? 8u : 0u)))) == 0) return false;
    int value = c.bounds[pos];
    bounds = int2(short(value & 65535), value >> 16);
    return true;
}
static bool giFarReceiver(float3 at, float3 n, uint side, device const GiFarCell *cells, thread float3 &origin, thread uint &metadata) {
    if (n.y < -.5) return false;
    int2 bounds, neighbor; uint i, j;
    if (!giFarBounds((at - n * .04).xz, side, cells, bounds, i, true)) return false;
    metadata=cells[i].flags;
    float top = bounds.x;
    if (n.y > .5) {
        if (abs(at.y - top) > .15) return false;
        origin.y = top;
    } else {
        if (!giFarBounds((at + n * .04).xz, side, cells, neighbor, j, false) || bounds.x <= neighbor.x) return false;
        if (at.y < float(max(bounds.y,neighbor.x)) - .02 || at.y > top + .02) return false;
    }
    origin += n * .005;
    return true;
}

static float giFarEdgeWeight(uint flags) {
    return smoothstep(0.0, 7.0, float((flags >> 4u) & 15u));
}

static bool giFarKnownSky(float3 origin, float3 direction, uint side, device const GiFarCell *cells) {
    if (direction.y <= 0) return false;
    // A ray crossing an absent chunk below the nearby horizon cannot establish visibility.
    for (int k = 1; k <= 3; k++) {
        float dist = 12.0 * float(k*k);
        if (direction.y * dist > 32.0) break;
        uint i = giFarCellIndex((origin + direction * dist).xz, side);
        if (i == 0xffffffffu || !(cells[i].flags & 15u)) return false;
    }
    return true;
}
