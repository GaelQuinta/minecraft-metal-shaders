// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// Recreate ptgi_sampling.metal's phase tile with Apple libc++:
// clang++ -std=c++17 -O2 sampletile.cpp -o /tmp/sampletile && /tmp/sampletile
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <random>
#include <vector>

struct Sample { int x, y; };
struct Neighbor { int x, y; double weight; };

int main() {
    constexpr int side = 32, mask = side - 1, count = side * side, bins = 256;
    constexpr int iterations = 320000;
    std::mt19937 random(0x7ff1ad5b);
    std::uniform_real_distribution<double> uniform;
    std::vector<Neighbor> neighbors;
    for (int y = -4; y <= 4; ++y)
        for (int x = -4; x <= 4; ++x)
            if (x || y)
                neighbors.push_back({x, y, std::exp(-(x*x + y*y) / 5.5)});

    static double cost[bins][bins];
    for (int y = 0; y < bins; ++y) {
        for (int x = 0; x < bins; ++x) {
            double dx = std::min(x, bins-x) / 256., dy = std::min(y, bins-y) / 256.;
            // Repel samples close in both dimensions and in each 1-D projection.
            cost[y][x] = std::exp(-(dx*dx + dy*dy)/.029) + .35*(std::exp(-dx*dx/.008) + std::exp(-dy*dy/.008));
        }
    }
    std::array<Sample, count> tile;
    for (int i = 0; i < count; ++i)
        tile[i] = {(i % side)*8 + int(random() % 8), (i / side)*8 + int(random() % 8)};
    std::shuffle(tile.begin(), tile.end(), random);

    auto energy = [&](int index, Sample sample, int exclude) {
        double total = 0;
        for (auto neighbor : neighbors) {
            int adjacent = ((index % side + neighbor.x) & mask) + side*((index / side + neighbor.y) & mask);
            if (adjacent != exclude)
                total += neighbor.weight * cost[(sample.y-tile[adjacent].y) & 255][(sample.x-tile[adjacent].x) & 255];
        }
        return total;
    };
    for (int iteration = 0; iteration < iterations; ++iteration) {
        int a = random() % count, b = random() % count;
        if (a == b) continue;
        double change = energy(a, tile[b], b) + energy(b, tile[a], a) - energy(a, tile[a], b) - energy(b, tile[b], a);
        double temperature = .27 * std::exp(-6.0*iteration/iterations);
        if (change <= 0 || uniform(random) < std::exp(-change/temperature)) std::swap(tile[a], tile[b]);
    }
    for (int i = 0; i < count; ++i)
        std::printf("0x%04xu%s", tile[i].x | (tile[i].y << 8), i == count-1 ? "\n" : i%12 == 11 ? ",\n" : ",");
}
