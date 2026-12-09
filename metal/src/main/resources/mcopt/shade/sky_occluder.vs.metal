// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// minecraft:pipeline/sky_occluder (vertex; vanilla's fragment is kept). 26.4 draws a full-screen triangle after the stars
// that fades the sky below the horizon into the flat fog colour (from -1 degree down; underwater from 40 down, below the
// world from 15). The game draws it only with the overworld's sky box, which is what the shading calls the overworld
// (ShadeFrameUpdater): there the atmosphere (sky.fs.metal) already draws the sky below the horizon and the shading's own fog
// takes over underwater, as in 26.3, which had no occluder. Over the shaded sky vanilla's fog colour showed as a flat grey
// band between the horizon and the far terrain, so the triangle is always dropped.
struct OccluderOut { float3 viewDirection [[user(locn0)]]; float4 gl_Position [[position]]; };

vertex OccluderOut main0(uint vid [[vertex_id]])
{
	OccluderOut out;
	out.viewDirection = float3(0.0, 0.0, -1.0);
	out.gl_Position = SHADE_DROPPED;
	return out;
}
