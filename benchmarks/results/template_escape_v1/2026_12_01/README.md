# AVX2 HTML text escaping on 2026-12-01

The AVX2 escaper ran 4.43 times as fast as the scalar scan on plain text and
2.25 times as fast on mixed text. The dense input, with an entity at every byte,
took 8.0% longer on the AVX2 path. Both paths produced identical bytes for all
three inputs.

| Input | Input/output bytes | Scalar median (ns) | AVX2 median (ns) | Scalar range (ns) | AVX2 range (ns) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Plain text | 105 / 105 | 123.90 | 27.99 | 120.71–217.18 | 27.42–68.06 |
| Mixed text | 114 / 132 | 200.67 | 89.28 | 199.71–206.49 | 88.94–90.63 |
| Dense entities | 80 / 384 | 505.75 | 546.44 | 470.95–518.63 | 505.53–571.31 |

Each observation is elapsed nanoseconds divided by the 65,536 calls in that
sample. With 11 samples, the range maximum is the nearest-rank p99 of the
normalized batch times. Per-call latency was unmeasured. Each implementation
had 16,384 warmup calls per input. The harness alternated the order within
successive sample pairs. It used the same fixed `std.Io.Writer` for both
implementations. Exact input and output bytes and all wall and thread CPU times
are in the raw output below.

The run completed 720,896 measured writes per input and implementation with zero
errors and exited zero. The process used 1.11 seconds of user CPU, 0.00 seconds
of reported system CPU, and 1,964 KiB peak RSS. This standalone benchmark used
one thread. HTTP, sockets, TLS, compression, and libxev were outside the
workload.

## Source and environment

- µWebZockets commit `741f7c29ad0f47018582d0363fc249b0c44c2797`.
- `flake.lock` SHA-256
  `94223deed9f5d74b7bd5e630a4491e9dc2ccb9ffcdfaceedff0afbf822149431`.
  `build.zig.zon` contains the dependency pins for this commit. The standalone
  executable used only Zig's standard library and the committed escaper.
- Zig 0.16.0 `ReleaseFast`, `-mcpu=native`, 32 SIMD lanes. The x86-64 Linux
  Zig archive was retrieved at `2026-12-01T12:23:02Z`. Its SHA-256 is
  `70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00`.
  [Zig download](https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz)
- Intel Xeon E5-2680 v4 at 2.40 GHz on Linux `7.0.0-44-generic`, with 14
  physical cores and 28 logical CPUs, SMT enabled, and `schedutil` governor.
  CPU affinity was pinned to logical CPU 3, whose sibling CPU 17 remained
  available to the shared host. The cgroup quota was `max 100000` and the
  locked-memory limit was 8,192 KiB.
- Host tools inspected at `2026-12-01T12:31:34Z` were Ubuntu packages
  `util-linux 2.41.3-3ubuntu2.2` for affinity, `time 1.9-0.4` for resource use,
  and `binutils 2.46-3ubuntu2.1` for disassembly. [Ubuntu archive](https://archive.ubuntu.com/ubuntu/)

The AVX2 object used YMM-register `vpcmpeqb` and `vpmovmskb` instructions in
`escape.write_escaped`. The four correctness tests also passed in native AVX2,
forced-scalar x86-64, and AArch64 Linux musl builds. The AArch64 object emitted
16-lane `cmeq` in the escaper. The AArch64 Linux musl `ReleaseSafe` tests ran
with QEMU user-mode `10.2.1` and `-cpu cortex-a53`. The Ubuntu package
`1:10.2.1+ds-1ubuntu3.3` was retrieved at `2026-12-01T12:31Z` and has SHA-256
`a00c7fdf34c913b799f8d1cc556d3fdd9f9fd695167a17baf86123a9cfaefb22`.
[QEMU Ubuntu package source](https://archive.ubuntu.com/ubuntu/pool/universe/q/qemu/)

## Replay

From the repository root at the recorded commit, use Zig 0.16.0 and select an
available logical CPU on an AVX2 or AArch64 NEON host. These commands use the
measured x86-64 host's affinity.

```sh
zig build-exe -OReleaseFast -mcpu=native --dep html_escape \
    -Mroot=benchmarks/template_escape.zig -Mhtml_escape=src/template/escape.zig \
    -femit-bin=/tmp/template_escape
/usr/bin/time -v -o /tmp/template_escape_resources.txt \
    taskset -c 3 /tmp/template_escape > /tmp/template_escape.tsv
```

The original executable SHA-256 is
`911540985ec50ba6f3ac337976130361a1cdf4b504ea482ed4f18da0136b6de2`.
The local archive containing the source snapshots, commands, raw samples,
host state, resource use, and machine-code excerpts has SHA-256
`ff58bb9af64872e057d5a4c638c1b4caa05d329aa7f5b2b53e587927e34c2285`.

## Raw benchmark output


```text
simd_lanes	32
samples	11
iterations	65536
warmup_iterations	16384
sample_columns	workload	implementation	sample	elapsed_ns	cpu_ns
input_hex	plain	54686520626573742074696d6520746f20706c616e742061207472656520776173207477656e74792079656172732061676f2e20546865207365636f6e6420626573742074696d65206973206e6f772e20e698a5e381aee99baae3818ce8a7a3e38191e3828be38082
output_hex	plain	54686520626573742074696d6520746f20706c616e742061207472656520776173207477656e74792079656172732061676f2e20546865207365636f6e6420626573742074696d65206973206e6f772e20e698a5e381aee99baae3818ce8a7a3e38191e3828be38082
sample	plain	scalar	1	14232866	14239056
sample	plain	vector	1	4460588	4462069
sample	plain	vector	2	4365942	4367346
sample	plain	scalar	2	13182820	13184850
sample	plain	scalar	3	7990404	7991604
sample	plain	vector	3	1834472	1835587
sample	plain	vector	4	1796842	1797877
sample	plain	scalar	4	8193673	8194941
sample	plain	scalar	5	8226936	8228688
sample	plain	vector	5	1814911	1815891
sample	plain	vector	6	1831840	1832842
sample	plain	scalar	6	8221689	8222847
sample	plain	scalar	7	8036373	8037798
sample	plain	vector	7	1815743	1816893
sample	plain	vector	8	1890094	1891187
sample	plain	scalar	8	8120052	8121169
sample	plain	scalar	9	7957765	7959077
sample	plain	vector	9	1798306	1799260
sample	plain	vector	10	1844363	1845404
sample	plain	scalar	10	7910717	7912706
sample	plain	scalar	11	7921321	7922913
sample	plain	vector	11	1864351	1865493
input_hex	mixed	4d6561737572652026207665726966792074686520726573756c74206265666f726520736179696e672022646f6e65222e205468657265277320616c776179732061206c6573736f6e20696e207468652064657461696c732e20e698a5e381aee99baae3818ce8a7a3e38191e3828be38082
output_hex	mixed	4d6561737572652026616d703b207665726966792074686520726573756c74206265666f726520736179696e67202671756f743b646f6e652671756f743b2e205468657265262333393b7320616c776179732061206c6573736f6e20696e207468652064657461696c732e20e698a5e381aee99baae3818ce8a7a3e38191e3828be38082
sample	mixed	scalar	1	13260886	13262830
sample	mixed	vector	1	5840054	5841592
sample	mixed	vector	2	5939830	5941464
sample	mixed	scalar	2	13241445	13243153
sample	mixed	scalar	3	13149429	13151113
sample	mixed	vector	3	5838156	5839296
sample	mixed	vector	4	5830081	5831183
sample	mixed	scalar	4	13151431	13153290
sample	mixed	scalar	5	13127390	13123699
sample	mixed	vector	5	5869545	5870760
sample	mixed	vector	6	5836621	5837570
sample	mixed	scalar	6	13432259	13433505
sample	mixed	scalar	7	13532761	13534207
sample	mixed	vector	7	5851296	5852717
sample	mixed	vector	8	5869049	5870884
sample	mixed	scalar	8	13258657	13260464
sample	mixed	scalar	9	13133019	13134728
sample	mixed	vector	9	5858817	5859865
sample	mixed	vector	10	5828710	5829898
sample	mixed	scalar	10	13122621	13123988
sample	mixed	scalar	11	13088140	13089639
sample	mixed	vector	11	5891624	5892717
input_hex	dense	3c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e22273c263e2227
output_hex	dense	266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b266c743b26616d703b2667743b2671756f743b262333393b
sample	dense	scalar	1	33195064	33197291
sample	dense	vector	1	37441115	37443726
sample	dense	vector	2	36730582	36733038
sample	dense	scalar	2	33988769	33990815
sample	dense	scalar	3	33661863	33659489
sample	dense	vector	3	36700203	36702698
sample	dense	vector	4	36289082	36234934
sample	dense	scalar	4	33144992	33146819
sample	dense	scalar	5	31286737	31256784
sample	dense	vector	5	34433555	34435676
sample	dense	vector	6	33825971	33807052
sample	dense	scalar	6	31680804	31682281
sample	dense	scalar	7	30864418	30865776
sample	dense	vector	7	34201778	34203480
sample	dense	vector	8	33130134	33101972
sample	dense	scalar	8	31562093	31563578
sample	dense	scalar	9	33394668	33396746
sample	dense	vector	9	36736045	36738156
sample	dense	vector	10	35811516	35813542
sample	dense	scalar	10	33439667	33441443
sample	dense	scalar	11	31907962	31866580
sample	dense	vector	11	34114269	34115841
```
