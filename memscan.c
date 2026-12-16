// memscan: scan a live process's heap for a byte needle without stopping it.
//
// An lldb attach freezes parsecd for the whole scan (~6 s narrow band, ~70 s
// wide), and a Parsec client reads those stalls as a slow network. task_for_pid
// + vm_read read the same memory while parsecd keeps running: the client sees
// nothing, and scans can run back-to-back. Needs root, same grant as lldb
// (parsecd has no get-task-allow).
//
// usage: memscan <pid> <start> <end> <needle> <brute|regions>
//   brute:   walk [start,end) in 1 MB vm_read chunks, skipping unmapped ones.
//            ~0.8 s over the 256 GB malloc-zone band (measured on ml-2).
//   regions: vm_region_64 walk, scanning each region's chunks. Needed for the
//            ~140 TB full-heap range, where brute force would take minutes.
// Prints one hex-dump window (hit-128 .. hit+384, lldb `memory read -f x -s1`
// format) per hit, at most 64. Exit 0 = hits found, 1 = none, 2 = error.

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHUNK (1u << 20)          // vm_read chunk size
#define MAX_HITS 64
#define CARRY_MAX 64              // max needle length (we use 13)

static task_t task;
static int found;
static vm_address_t last_hit;

// Read [addr, addr+len). vm_read is all-or-nothing per call, so split on
// failure and keep whatever reads; returns the byte count.
static vm_size_t rd(vm_address_t addr, unsigned char *buf, vm_size_t len) {
    vm_address_t data = 0;
    mach_msg_type_number_t cnt = 0;
    if (vm_read(task, addr, len, &data, &cnt) == KERN_SUCCESS) {
        memcpy(buf, (void *)data, cnt);
        return cnt;
    }
    if (len <= 4096) return 0;
    vm_size_t half = len / 2;
    return rd(addr, buf, half) + rd(addr + half, buf + half, len - half);
}

static void dump_window(vm_address_t hit) {
    if (found >= MAX_HITS) return;
    found++;
    last_hit = hit;
    vm_address_t start = hit > 128 ? hit - 128 : 0;
    static unsigned char buf[512];
    vm_size_t n = rd(start, buf, sizeof(buf));
    for (vm_size_t i = 0; i < n; i += 8) {
        printf("0x%llx:", (unsigned long long)(start + i));
        for (vm_size_t j = 0; j < 8 && i + j < n; j++) printf(" 0x%02x", buf[i + j]);
        printf("\n");
    }
}

// Find every needle occurrence in [base, base+len). Hits at or below last_hit
// were already reported by the previous chunk's overlap carry.
static void scan_range(vm_address_t base, const unsigned char *buf, vm_size_t len,
                       const unsigned char *needle, vm_size_t nlen) {
    for (vm_size_t pos = 0; pos + nlen <= len; ) {
        unsigned char *m = memmem(buf + pos, len - pos, needle, nlen);
        if (!m) break;
        vm_address_t hit = base + (vm_address_t)(m - buf);
        if (hit > last_hit) dump_window(hit);
        pos = (vm_size_t)(m - buf) + 1;
    }
}

// Scan [lo, hi) in CHUNK pieces. Carry the last nlen-1 bytes between readable
// pieces so a needle straddling a boundary is found exactly once (deduped by
// last_hit); a failed piece resets the carry — no needle data lives in a hole.
static void scan_chunks(vm_address_t lo, vm_address_t hi,
                        const unsigned char *needle, vm_size_t nlen) {
    static unsigned char carry[CARRY_MAX];
    vm_size_t carry_len = 0;
    static unsigned char chunk[CHUNK + CARRY_MAX];
    for (vm_address_t a = lo; a < hi && found < MAX_HITS; a += CHUNK) {
        vm_address_t data = 0;
        mach_msg_type_number_t cnt = 0;
        if (vm_read(task, a, CHUNK, &data, &cnt) != KERN_SUCCESS) { carry_len = 0; continue; }
        vm_size_t n = cnt < CHUNK ? cnt : CHUNK;
        memcpy(chunk + carry_len, (void *)data, n);
        scan_range(a - carry_len, chunk, carry_len + n, needle, nlen);
        vm_size_t keep = (nlen - 1 < n) ? nlen - 1 : n;
        memmove(carry, chunk + carry_len + n - keep, keep);
        carry_len = keep;
    }
}

int main(int argc, char **argv) {
    if (argc < 6) { fprintf(stderr, "usage: memscan pid start end needle brute|regions\n"); return 2; }
    pid_t pid = (pid_t)atoi(argv[1]);
    vm_address_t start = strtoull(argv[2], NULL, 0);
    vm_address_t end = strtoull(argv[3], NULL, 0);
    const unsigned char *needle = (const unsigned char *)argv[4];
    vm_size_t nlen = strlen(argv[4]);
    int by_regions = strcmp(argv[5], "regions") == 0;
    if (nlen == 0 || nlen > CARRY_MAX || end <= start) return 2;

    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "task_for_pid(%d): %s\n", pid, mach_error_string(kr));
        return 2;
    }

    if (!by_regions) {
        scan_chunks(start, end, needle, nlen);
    } else {
        // vm_region_64 returns coarse prot=0 placeholders, so ignore the
        // protection bits and just try to read each region's chunks.
        vm_address_t cur = start;
        while (cur < end && found < MAX_HITS) {
            vm_address_t raddr = cur;
            vm_size_t rsize = 0;
            struct vm_region_basic_info_64 info;
            mach_msg_type_number_t info_count = HOST_VM_INFO64_COUNT;
            mach_port_t object_name = MACH_PORT_NULL;
            kr = vm_region_64(task, &raddr, &rsize, VM_REGION_BASIC_INFO_64,
                              (vm_region_info_t)&info, &info_count, &object_name);
            if (kr != KERN_SUCCESS) break;
            vm_address_t rEnd = raddr + rsize;
            if (rEnd <= cur) { cur += (1u << 21); continue; }   // degenerate entry
            scan_chunks(raddr < start ? start : raddr, rEnd < end ? rEnd : end, needle, nlen);
            cur = rEnd;
        }
    }
    fflush(stdout);
    return found ? 0 : 1;
}