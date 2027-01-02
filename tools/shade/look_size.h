// Copyright 2027 mcopt-shade contributors. SPDX-License-Identifier: Apache-2.0
#pragma once
// Java ShadeLook.SIZE and Metal sizeof(ShadeLook), including the padding in non-GI and non-SSR variants.
enum { SHADE_LOOK_BYTES = 1488, SHADE_LOOK_FLOATS = SHADE_LOOK_BYTES / sizeof(float) };
