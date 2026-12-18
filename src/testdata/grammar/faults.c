// SPDX-License-Identifier: MIT
//
// Grammar functions that go wrong (#362), for the probe's tests: one
// that faults, one that never returns, one of a tree-sitter too old.

#include <stdint.h>

const void *tree_sitter_fault(void) {
    volatile int *nowhere = (volatile int *)(uintptr_t)0;
    *nowhere = 1;
    return 0;
}

const void *tree_sitter_hang(void) {
    for (volatile int i = 0;; i++) {
    }
    return 0;
}

// A TSLanguage begins with its ABI version (abi_version, uint32_t).
static const uint32_t old_language[64] = {1};

const void *tree_sitter_old(void) {
    return old_language;
}
