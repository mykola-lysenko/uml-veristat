// SPDX-License-Identifier: GPL-2.0-only
/* Exercise the existing selftest programs in a UML guest. */
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <bpf/bpf.h>
#include "arena_mem_usage.skel.h"
#include "arena_htab_asm.skel.h"

static int run(struct bpf_program *prog)
{
	LIBBPF_OPTS(bpf_test_run_opts, opts);
	int err = bpf_prog_test_run_opts(bpf_program__fd(prog), &opts);

	return err ? err : (int)opts.retval;
}

static int check_refill(void)
{
	struct arena_mem_usage *s = arena_mem_usage__open_and_load();
	long page = sysconf(_SC_PAGESIZE);
	int failed = 1;

	if (!s || page < 1)
		goto out;
	s->bss->alloc_cnt = bpf_map__max_entries(s->maps.arena);
	if (run(s->progs.alloc) || !s->bss->ptr)
		goto out;
	char *base = s->bss->ptr;

	s->bss->alloc_cnt = 1;
	for (int i = 1; i <= 32; i++) {
		if (run(s->progs.alloc) || s->bss->ptr)
			goto out;

		/* Free exactly one slot and verify the next allocation uses it. */
		s->bss->ptr = base;
		s->bss->free_byte_off = i * page;
		s->bss->free_cnt = 1;
		if (run(s->progs.free_pages) || run(s->progs.alloc) ||
		    s->bss->ptr != base + i * page)
			goto out;
	}
	failed = 0;
out:
	arena_mem_usage__destroy(s);
	printf("Full arena, free and refill: %s\n", failed ? "FAIL" : "OK");
	return failed;
}

/* Guest-wide counts, including any activity unrelated to the test. */
static long allocations(void)
{
	FILE *fp = fopen("/proc/vmstat", "r");
	long value, total = 0;
	char name[128];
	int found = 0;

	if (!fp)
		return -1;
	while (fscanf(fp, "%127s%ld", name, &value) == 2) {
		if (!strncmp(name, "pgalloc_", 8)) {
			total += value;
			found = 1;
		}
	}
	fclose(fp);
	return found ? total : -1;
}

static double now_ms(void)
{
	struct timespec ts;

	if (clock_gettime(CLOCK_MONOTONIC, &ts))
		exit(1);
	return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

int main(void)
{
	int failed = 0;

	for (int i = 0; i < 8; i++) {
		struct arena_htab_asm *s = arena_htab_asm__open_and_load();

		if (!s)
			return 1;
		long before = allocations();
		double start = now_ms();
		int ret = run(s->progs.arena_htab_asm);
		double elapsed = now_ms() - start;
		long after = allocations();

		printf("run %d: %.1f ms, pgalloc delta %ld, return %d\n",
		       i, elapsed, after - before, ret);
		failed |= ret != 0 || before < 0 || after < before;
		arena_htab_asm__destroy(s);
	}
	return check_refill() || failed;
}
