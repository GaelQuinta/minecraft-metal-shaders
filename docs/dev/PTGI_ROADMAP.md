Where the rest of phase 1 stands, 4 December 2026:

- Item 2: bounce reuse is in behind a test switch (`'`). It calms bounce-lit scenes in the fixtures for about a tenth to a quarter more trace time, but it has no mean check with the deep-bounce cache on and has not been played.
- Item 3: the light memory steers only where most light is hidden (above). Neither it nor short rays has shipped, and the memory still remembers three lights.
- Item 4: the steady history limit now applies per texel, in proportion to the share of its light that comes from the sky and sun, so torch-lit rooms no longer fill with specks at dawn and dusk. The filter trial (`;`), which restarts history a moved light has left stale, no longer restarts settled texels in held views by chance. It is still a test switch, and the compute filter has no specular channel yet.
- Item 5: a cheaper trace that shares one absorption march and returns identical frames is in behind `mcopt.shade.ptgi.try.fastTrace` (no key), checked and timed in heavy fixture scenes; it has not shipped. Scaling to many lights is still open.
- Outside the list: banners keep their dyed colours under path-traced lighting, and `mcopt.test.screenshot.after=<seconds>` saves the finished frame to PNG without anyone at the screen, so unattended test runs can be judged by eye.

