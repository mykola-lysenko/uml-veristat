# Retired pahole correction

There are no active pahole patches. The upstream revision in
[`pahole-commit`](../../pahole-commit) already handles wide scalar argument
register slots. The [December update](../../reports/pahole-update/2026-12-24.md)
passes all four `tracing_struct` subtests, including `int128_args`, with
LLVM 23.1.0.

The former `0001` correction was necessary for the v1.31 release and was
validated as part of the kernel-pin advancement. It was never submitted
upstream and is now removed from the build. Its original diagnostic patch
and evidence remain in the [historical investigation](../../reports/pin-update/2026-09-06-regression-investigation.md).
See the [upstream comparison](../../reports/pahole-update/2026-09-07.md).
