#pragma once

#include <cstddef>

namespace ledge::native {

// Destroy generations record the last OBJECT_DESTROY seen for an HWND value.
// They only have to outlive the short span between capturing a window and
// acting on it (a menu, a drag, a queued message), but every destroyed
// window in the session used to stay in the map forever. Once the map grows
// past `cap`, entries more than cap/2 generations behind `newest` are dropped.
// A stale capture then reads 0 instead of its old generation, which is a
// mismatch: callers reject it, they never accept it. `keep` stays regardless.
constexpr std::size_t kDestroyGenerationCap = 4096;

template <class Map, class Key>
void PruneDestroyGenerations(Map& generations, unsigned long long newest, Key keep,
                             std::size_t cap = kDestroyGenerationCap) {
    if (generations.size() <= cap) return;
    const unsigned long long window = cap / 2;
    const unsigned long long keepAfter = newest > window ? newest - window : 0;
    for (auto it = generations.begin(); it != generations.end();) {
        if (it->first != keep && it->second <= keepAfter) {
            it = generations.erase(it);
        } else {
            ++it;
        }
    }
}

} // namespace ledge::native
