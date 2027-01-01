// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#import "mcmetal.h"
#include <assert.h>

void *mc_create(char *, int, char *, int);
void *mc_shadow_new(Ctx *, const char *, int, int, int, char *, int);
void mc_shadow_free(void *);
id<MTLTexture> mc_shadow_texture(void *);
int mc_shadow_spread_init(void *);
void mc_shadow_swap(void *);
int mc_shadow_tint_init(void *, int, char *, int);
id<MTLTexture> mc_shadow_tint_texture(void *);
void *mc_shadow_maps(void *, int, int);
void mc_shadow_maps_finish(void *, void *);
void *mc_water_new(Ctx *);
void mc_water_free(void *);
id<MTLTexture> mc_water_waves(Ctx *, void *, int);

int main(int argc, char **argv) {
	@autoreleasepool {
		char name[256], err[2048];
		Ctx *ctx = mc_create(name, sizeof name, err, sizeof err);
		assert(ctx);
		NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:NULL];
		assert(src);
		for (int bits = 16; bits <= 32; bits *= 2) {
			void *s = mc_shadow_new(ctx, src.UTF8String, 2048, 2, bits, err, sizeof err);
			assert(s && !mc_shadow_tint_init(s, 1024, err, sizeof err));
			id<MTLTexture> initial = mc_shadow_texture(s);
			void *pending = mc_shadow_maps(s, 1536, 2048);
			assert(pending && initial == mc_shadow_texture(s));
			mc_shadow_maps_finish(NULL, pending);
			assert(initial == mc_shadow_texture(s) && mc_shadow_tint_texture(s).width == 1024);
			int widths[] = {1536, 2048, 3072, 4096, 1024, 2048};
			for (int i = 0; i < 6; i++) {
				assert(!mc_shadow_spread_init(s));
				mc_shadow_swap(s);
				int tint = i == 2 ? 2048 : 1024;
				id<MTLTexture> prev = mc_shadow_tint_texture(s);
				BOOL keep = prev.width == tint;
				void *maps = mc_shadow_maps(s, widths[i], tint);
				assert(maps);
				mc_shadow_maps_finish(s, maps);
				assert(mc_shadow_texture(s).width == widths[i] && mc_shadow_texture(s).arrayLength == 2);
				assert(mc_shadow_tint_texture(s).width == tint);
				if (keep) assert(prev == mc_shadow_tint_texture(s));
				assert(!mc_shadow_spread_init(s));
				mc_shadow_swap(s);
				assert(mc_shadow_texture(s).width == widths[i]);
			}
			mc_shadow_free(s);
		}
		void *water = mc_water_new(ctx);
		assert(water);
		for (int i = 0; i < 6; i++) {
			int size = (i & 1) ? 1024 : 512;
			id<MTLTexture> waves = mc_water_waves(ctx, water, size);
			assert(waves.width == size && waves == mc_water_waves(ctx, water, size));
		}
		mc_water_free(water);
		printf("PASS %s: staged shadow resize, rollback, spread, tint, wave resize and reuse\n", name);
	}
}
