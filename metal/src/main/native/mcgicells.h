// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#pragma once
#include "mcgi.h"
#include <stdlib.h>
#include <string.h>

// Immutable section snapshots keep identical 144-byte transport records once, including exact sky and face data.
// A section whose records are mostly unique stays dense. The upload ABI remains a flat array of 4096 GiCells.
enum {
	GI_SECTION_CELLS = 16 * 16 * 16,
	GI_PALETTE_LIMIT = 3 * GI_SECTION_CELLS / 4,
	GI_HASH_SLOTS = 2 * GI_SECTION_CELLS
};
typedef struct {
	GiCell *materials;
	uint16_t *indices;
	uint32_t count;
} GiSectionCells;

static const GiCell *giSectionCell(const GiSectionCells *section, uint32_t i) {
	return section->materials + (section->indices ? section->indices[i] : i);
}

static uint32_t giRecordHash(const GiCell *cell) {
	// Compare the full byte records on hash collisions. memcpy permits unaligned, alias-safe 64-bit loads.
	uint64_t h = 0x9e3779b97f4a7c15ULL;
	const char *bytes = (const char *)cell;
	for (size_t i = 0; i < sizeof(*cell); i += sizeof(uint64_t)) {
		uint64_t word;
		memcpy(&word, bytes + i, sizeof(word));
		h = (h ^ word) * 0x100000001b3ULL;
	}
	h ^= h >> 32;
	h *= 0xdf6e5a3b4c7e5601ULL;
	return h >> 32;
}

static BOOL giPackSection(GiSectionCells *section, const GiCell *cells) {
	uint16_t table[GI_HASH_SLOTS] = {0}, representatives[GI_PALETTE_LIMIT], indices[GI_SECTION_CELLS];
	uint32_t count = 0;
	for (int i = 0; i < 4096; i++) {
		// Air and continuous terrain layers comprise long runs of equal cells.
		if (i && !memcmp(cells + i, cells + i - 1, sizeof(*cells))) {
			indices[i] = indices[i - 1];
			continue;
		}
		uint32_t slot = giRecordHash(cells + i) & (GI_HASH_SLOTS - 1);
		while (table[slot] && memcmp(cells + representatives[table[slot] - 1], cells + i, sizeof(*cells)))
			slot = (slot + 1) & (GI_HASH_SLOTS - 1);
		if (!table[slot]) {
			// Highly varied modded records keep a straight array after three quarters of the section is unique.
			if (count == GI_PALETTE_LIMIT) {
				section->count = 4096;
				section->materials = malloc(4096 * sizeof(*cells));
				if (!section->materials)
					return NO;
				memcpy(section->materials, cells, 4096 * sizeof(*cells));
				return YES;
			}
			representatives[count] = i;
			table[slot] = ++count;
		}
		indices[i] = table[slot] - 1;
	}
	section->count = count;
	section->materials = malloc(count * sizeof(*cells));
	section->indices = malloc(sizeof(indices));
	if (!section->materials || !section->indices) {
		free(section->materials);
		free(section->indices);
		*section = (GiSectionCells){0};
		return NO;
	}
	memcpy(section->indices, indices, sizeof(indices));
	for (uint32_t k = 0; k < count; k++)
		section->materials[k] = cells[representatives[k]];
	return YES;
}

static BOOL giSameSection(const GiSectionCells *old, const GiCell *cells) {
	if (!old->indices)
		return !memcmp(old->materials, cells, 4096 * sizeof(*cells));
	for (int i = 0; i < 4096; i++)
		if (memcmp(giSectionCell(old, i), cells + i, sizeof(*cells)))
			return NO;
	return YES;
}

// One bound GPU buffer. A 16-byte header is followed by optional 32-bit cell indices and the aligned GiCell array.
// Both CPU and shader readers use this layout. Whole scenes choose dense storage when the palette offers no savings.
typedef struct {
	uint32_t *indices;
	GiCell *materials;
} GiGrid;

static GiGrid giGrid(void *storage) {
	uint32_t *header = storage, *payload = header + 4;
	return (GiGrid){.indices = *header ? payload : NULL, .materials = (GiCell *)(payload + *header)};
}

static const GiCell *giGridCell(GiGrid grid, uint32_t i) {
	return grid.materials + (grid.indices ? grid.indices[i] : i);
}
