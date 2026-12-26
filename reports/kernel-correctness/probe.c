// SPDX-License-Identifier: GPL-2.0-only
/* Local validation for the x86-64 UML kernel. See 2026-12-25.md. */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <linux/bpf.h>
#include "tools/include/linux/filter.h"

static void fail(const char *op)
{
	perror(op);
	exit(1);
}

static int bpf(enum bpf_cmd op, union bpf_attr *attr)
{
	return syscall(__NR_bpf, op, attr, sizeof(*attr));
}

static int check_btf(const char *path)
{
	int fd = open(path, O_RDONLY);
	struct stat st;
	if (fd < 0 || fstat(fd, &st))
		fail(path);
	size_t len = st.st_size;
	char *p = mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0);
	if (p == MAP_FAILED)
		fail("mmap BTF");
	char buf[8192];
	size_t pos = 0;
	while (pos < len) {
		ssize_t n = read(fd, buf, sizeof(buf));
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0)
			fail("read BTF");
		if (!n || (size_t)n > len - pos) {
			fprintf(stderr,
				"Unexpected BTF read length at byte %zu\n",
				pos);
			exit(1);
		}
		if (memcmp(buf, p + pos, n)) {
			printf("BTF mismatch in block starting at byte %zu\n",
			       pos);
			munmap(p, len);
			close(fd);
			return 1;
		}
		pos += n;
	}
	printf("%s mmap matches all %zu bytes\n", path, len);
	munmap(p, len);
	close(fd);
	return 0;
}

#define SAVE(n) BPF_STX_MEM(BPF_DW, BPF_REG_10, n, -8 * (n + 1))
#define RESTORE(n) BPF_LDX_MEM(BPF_DW, n, BPF_REG_10, -8 * (n + 1))
#define INIT(n) BPF_MOV64_IMM(n, n)
#define ADD(n)                                \
	BPF_ALU64_IMM(BPF_LSH, BPF_REG_0, 3), \
		BPF_ALU64_REG(BPF_ADD, BPF_REG_0, n)

static int check_cpu(int cpus, enum bpf_func_id helper)
{
	/* Match the spill/fill pattern in verifier_bpf_fastcall, then
	 * encode all five registers as octal digits for a runtime check.
	 * Discard current-task pointers before forming the signature.
	 */
	int cpu_id = helper == BPF_FUNC_get_smp_processor_id;
	struct bpf_insn result = cpu_id ? BPF_MOV64_REG(0, 0) :
					  BPF_MOV64_IMM(0, 0);
	struct bpf_insn insns[] = {
		INIT(1),
		INIT(2),
		INIT(3),
		INIT(4),
		INIT(5),
		SAVE(1),
		SAVE(2),
		SAVE(3),
		SAVE(4),
		SAVE(5),
		BPF_EMIT_CALL(helper),
		RESTORE(5),
		RESTORE(4),
		RESTORE(3),
		RESTORE(2),
		RESTORE(1),
		result,
		ADD(1),
		ADD(2),
		ADD(3),
		ADD(4),
		ADD(5),
		BPF_EXIT_INSN(),
	};
	char log[8192] = {};
	union bpf_attr load = { .prog_type = BPF_PROG_TYPE_RAW_TRACEPOINT,
				.insns = (uintptr_t)insns,
				.insn_cnt = sizeof(insns) / sizeof(insns[0]),
				.license = (uintptr_t)"GPL",
				.log_buf = (uintptr_t)log,
				.log_size = sizeof(log),
				.log_level = 1 };
	int fd = bpf(BPF_PROG_LOAD, &load);
	if (fd < 0) {
		fputs(log, stderr);
		fail("load CPU ID test");
	}
	struct bpf_insn xlated[128];
	struct bpf_prog_info info = { .xlated_prog_insns = (uintptr_t)xlated,
				      .xlated_prog_len = sizeof(xlated) };
	union bpf_attr get = { .info.bpf_fd = fd,
			       .info.info = (uintptr_t)&info,
			       .info.info_len = sizeof(info) };
	if (bpf(BPF_OBJ_GET_INFO_BY_FD, &get))
		fail("program info");
	if (info.xlated_prog_len > sizeof(xlated)) {
		fprintf(stderr, "Translated program exceeds probe buffer\n");
		exit(1);
	}
	int calls = 0, spills = 0;
	for (size_t i = 0; i < info.xlated_prog_len / sizeof(xlated[0]); i++) {
		calls += xlated[i].code == (BPF_JMP | BPF_CALL);
		spills += xlated[i].code == (BPF_STX | BPF_DW | BPF_MEM);
	}
	printf("helper=%d CPUs=%d calls=%d spills=%d jit=%u\n", helper, cpus,
	       calls, spills, info.jited_prog_len);
	int expect_call = cpus > 1 || !cpu_id;
	int mismatch = !info.jited_prog_len || calls != expect_call ||
		       spills != (expect_call ? 5 : 0);
	for (int cpu = 0; cpu < cpus; cpu++) {
		union bpf_attr run = { .test.prog_fd = fd,
				       .test.flags = BPF_F_TEST_RUN_ON_CPU,
				       .test.cpu = cpu };
		if (bpf(BPF_PROG_TEST_RUN, &run))
			fail("run CPU ID test");
		unsigned int expected = cpu_id ? cpu : 0;
		for (int reg = 1; reg <= 5; reg++)
			expected = expected * 8 + reg;
		printf("CPU %d, register signature %#o (expected %#o)\n", cpu,
		       run.test.retval, expected);
		mismatch |= run.test.retval != expected;
	}
	close(fd);
	return mismatch;
}

static void pressure(int cpus)
{
	enum { MAPS = 16, SLOTS = 256, SIZE = 16384 };
	int fds[MAPS];
	size_t bytes = SIZE * cpus;
	char *val = malloc(bytes), *readback = malloc(bytes);
	if (!val || !readback)
		fail("malloc");
	for (int round = 0; round < 3; round++) {
		for (int i = 0; i < MAPS; i++) {
			union bpf_attr create = {
				.map_type = BPF_MAP_TYPE_PERCPU_ARRAY,
				.key_size = 4,
				.value_size = SIZE,
				.max_entries = SLOTS
			};
			fds[i] = bpf(BPF_MAP_CREATE, &create);
			if (fds[i] < 0)
				fail("allocate per-CPU array");
		}
		for (int i = 0; i < MAPS; i++) {
			for (int key = 0; key < SLOTS; key += 17) {
				for (int cpu = 0; cpu < cpus; cpu++)
					memset(val + cpu * SIZE,
					       i + key + cpu + round, SIZE);
				union bpf_attr elem = {
					.map_fd = fds[i],
					.key = (uintptr_t)&key,
					.value = (uintptr_t)val
				};
				if (bpf(BPF_MAP_UPDATE_ELEM, &elem))
					fail("map update");
				elem.value = (uintptr_t)readback;
				if (bpf(BPF_MAP_LOOKUP_ELEM, &elem))
					fail("map readback");
				if (memcmp(val, readback, bytes)) {
					fprintf(stderr,
						"Map %d key %d mismatch\n", i,
						key);
					exit(1);
				}
			}
		}
		for (int i = 0; i < MAPS; i++)
			close(fds[i]);
		printf("per-CPU array round %d, %d MiB readback samples OK\n",
		       round + 1, MAPS * SLOTS * SIZE / 1048576 * cpus);
		usleep(200000);
	}
	free(val);
	free(readback);
}

int main(int argc, char **argv)
{
	if (argc < 2 || argc > 3 ||
	    (argc == 3 && strcmp(argv[2], "pressure"))) {
		fprintf(stderr, "Usage: %s expected-cpus [pressure]\n",
			argv[0]);
		return 2;
	}
	int cpus = sysconf(_SC_NPROCESSORS_ONLN);
	if (cpus != atoi(argv[1]) || cpus < 1 || cpus > 8 ||
	    cpus != sysconf(_SC_NPROCESSORS_CONF)) {
		fprintf(stderr, "unexpected online CPU count %d\n", cpus);
		return 2;
	}
	int bad = check_btf("/sys/kernel/btf/vmlinux");
	if (!access("/sys/kernel/btf/vmlinux.extra", F_OK))
		bad |= check_btf("/sys/kernel/btf/vmlinux.extra");
	else if (errno != ENOENT)
		fail("check inline BTF");
	bad |= check_cpu(cpus, BPF_FUNC_get_smp_processor_id);
	bad |= check_cpu(cpus, BPF_FUNC_get_current_task);
	bad |= check_cpu(cpus, BPF_FUNC_get_current_task_btf);
	if (argc > 2)
		pressure(cpus);
	return bad;
}
