// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Signed full-cube faces may share indirect light through air. Models and
// absorbing volumes retain every fine patch, including at the edge of a grid.
static void reuseKeyCases(Ctx *ctx, NSString *source) {
    NSString *test = [source stringByAppendingString:
        @"\nkernel void check_reuse_key(device const uint *storage [[buffer(0)]], device uint *out [[buffer(1)]],\n"
         "                            device uint *schedule [[buffer(2)]], uint3 id [[thread_position_in_grid]]) {\n"
         "    if (id.y == 0 && id.z < 16) {\n"
         "        uint2 tile = uint2(id.x & 3, id.x >> 2) + uint2(28, 40);\n"
         "        uint a = giReuseRefresh(tile * 8, id.z), b = giReuseRefresh(tile * 8 + 7, id.z);\n"
         "        schedule[id.x + 16 * id.z] = a == b ? (a & 15) : 16;\n"
         "    }\n"
         "    uint axis = id.y / 2;\n"
         "    float3 normal = 0, local = .5;\n"
         "    normal[axis] = (id.y & 1) ? 1. : -1.;\n"
         "    local[(axis + 1) % 3] = (float(id.x & 3) + .5) * .25;\n"
         "    local[(axis + 2) % 3] = (float(id.x >> 2) + .5) * .25;\n"
         "    uint material = id.z & 7, depth = id.z / 8 + 1;\n"
         "    float3 p = float3(float(material) + .1, .1, .1);\n"
         "    if (material == 7) p.x = -1;\n"
         "    uint key = giReuseKey(884735u, normal, local);\n"
         "    out[id.x + 16 * (id.y + 6 * id.z)] = giSuffixKey(key, depth, p, giGrid(storage), 8u);\n"
         "}\n"];
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.languageVersion = MTLLanguageVersion3_0;
    NSError *error = nil;
    id<MTLLibrary> lib = [ctx->device newLibraryWithSource:test options:options error:&error];
    check(lib != nil, error.localizedDescription.UTF8String);
    id<MTLFunction> fn = [lib newFunctionWithName:@"check_reuse_key"];
    id<MTLComputePipelineState> pipeline = [ctx->device newComputePipelineStateWithFunction:fn error:&error];
    check(pipeline != nil, error.localizedDescription.UTF8String);
    enum { groups = 8 * 7, count = 16 * 6 * groups };
    id<MTLBuffer> cells = [ctx->device newBufferWithLength:16 + 512 * 4 + 8 * sizeof(GiCell) options:MTLResourceStorageModeShared];
    uint32_t *buffer = cells.contents;
    buffer[0] = 512;
    GiGrid grid = giGrid(buffer);
    for (int i = 0; i < 7; i++) grid.indices[i] = i;
    grid.materials[1].albedo[3] = 2; // partial opaque model
    grid.materials[2].albedo[3] = 3; // cutout foliage
    grid.materials[3].sky[2] = 1; // full stained glass
    grid.materials[4].sky[2] = 2; // partial-height water
    grid.materials[5].sky[2] = 3; // thin stained pane
    grid.materials[6].albedo[3] = 1; // adjacent opaque
    id<MTLBuffer> out = [ctx->device newBufferWithLength:count * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLBuffer> schedule = [ctx->device newBufferWithLength:256 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [ctx->queue commandBuffer];
    id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
    [c setComputePipelineState:pipeline];
    [c setBuffer:cells offset:0 atIndex:0];
    [c setBuffer:out offset:0 atIndex:1];
    [c setBuffer:schedule offset:0 atIndex:2];
    [c dispatchThreads:MTLSizeMake(16, 6, groups) threadsPerThreadgroup:MTLSizeMake(16, 2, 1)];
    [c endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    check(cb.status == MTLCommandBufferStatusCompleted, cb.error.description.UTF8String);
    uint32_t *keys = out.contents;
    for (int z = 0; z < groups; ++z) {
        for (int face = 0; face < 6; ++face) {
            for (int patch = 0; patch < 16; ++patch) {
                uint32_t expected = 884736u + ((unsigned)face << 20) + ((unsigned)(patch & 3) << 23)
                                  + ((unsigned)(patch >> 2) << 26);
                if (!(z & 7)) expected &= ~((1u << 23) | (1u << 26));
                expected |= (unsigned)(1 + z / 8) << 28;
                check(keys[patch + 16 * (face + 6 * z)] == expected,
                      "unique depth, face and fine patch for partial optical geometry");
            }
        }
    }
    uint32_t *ranks = schedule.contents;
    for (int i = 0; i < 16; ++i) {
        unsigned spatial = 0, temporal = 0;
        for (int j = 0; j < 16; ++j) {
            check(ranks[j + i * 16] < 16, "all pixels in a refresh group agree");
            spatial |= 1u << ranks[j + i * 16];
            temporal |= 1u << ranks[i + j * 16];
        }
        check(spatial == 0xffffu && temporal == 0xffffu, "all path budgets cover every cache refresh group");
    }
    [schedule release];
    puts("PASS every 4x4 region and every 16 frames refresh every group exactly once");
    printf("PASS %d depth/face/coverage keys including partial geometry and absorbers\n",count);
    [out release];
    [cells release];
    [pipeline release];
    [fn release];
    [lib release];
    [options release];
}
