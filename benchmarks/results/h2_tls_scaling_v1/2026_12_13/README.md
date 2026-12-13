# H2 cluster characterization

runnervmdxvd2 / AMD EPYC 7763 64-Core Processor / 4 / /home/runner/work/_temp/h2/raw / Linux / 7.0.0-1020-azure / io_uring / 0ed10b8b3639b694dfb95f9965c2b647e61d6ec8 / 0.17.1 / h2load nghttp2/1.70.0 uwz-timed-accounting-v1 / Physical cores 2 / CPU quota unlimited

Three 10 s samples after 2 s warmup per sample. Extract the external archive here to follow raw links. Clean-clone replay is unavailable.

## [plaintext-cluster](raw/plaintext_cluster_metadata.txt)

First / peak / last over 345 observations in [plaintext_cluster_cpu_rss.tsv](raw/plaintext_cluster_cpu_rss.tsv) for process_cpu_seconds were 0.11 / 797.23 / 797.23, with RSS 267760 / 414360 / 414360 KiB.

| Cohort | Median req/s | Range | Median p99 us | Range | Raw samples |
|---|---:|---:|---:|---:|---|
| plaintext_cluster_c64_m1 | 71620.10 | 68313.40-71781.20 | 3920.000 | 3780.000-4420.000 | [1](raw/plaintext_cluster_c64_m1_1.txt) [2](raw/plaintext_cluster_c64_m1_2.txt) [3](raw/plaintext_cluster_c64_m1_3.txt) |
| plaintext_cluster_c64_m8 | 108265.80 | 107951.30-109327.80 | 10580.000 | 10480.000-11760.000 | [1](raw/plaintext_cluster_c64_m8_1.txt) [2](raw/plaintext_cluster_c64_m8_2.txt) [3](raw/plaintext_cluster_c64_m8_3.txt) |
| plaintext_cluster_c256_m1 | 76956.70 | 76410.60-76983.60 | 8750.000 | 8700.000-8930.000 | [1](raw/plaintext_cluster_c256_m1_1.txt) [2](raw/plaintext_cluster_c256_m1_2.txt) [3](raw/plaintext_cluster_c256_m1_3.txt) |
| plaintext_cluster_c256_m8 | 108993.30 | 108173.60-109310.10 | 33580.000 | 32530.000-34090.000 | [1](raw/plaintext_cluster_c256_m8_1.txt) [2](raw/plaintext_cluster_c256_m8_2.txt) [3](raw/plaintext_cluster_c256_m8_3.txt) |
| plaintext_cluster_c512_m1 | 75996.40 | 75711.00-77096.70 | 15860.000 | 15490.000-16040.000 | [1](raw/plaintext_cluster_c512_m1_1.txt) [2](raw/plaintext_cluster_c512_m1_2.txt) [3](raw/plaintext_cluster_c512_m1_3.txt) |
| plaintext_cluster_c512_m8 | 111174.60 | 111167.50-111360.30 | 64160.000 | 58750.000-66190.000 | [1](raw/plaintext_cluster_c512_m8_1.txt) [2](raw/plaintext_cluster_c512_m8_2.txt) [3](raw/plaintext_cluster_c512_m8_3.txt) |
| plaintext_cluster_c1024_m1 | 71482.90 | 71253.40-72367.20 | 28860.000 | 28720.000-29310.000 | [1](raw/plaintext_cluster_c1024_m1_1.txt) [2](raw/plaintext_cluster_c1024_m1_2.txt) [3](raw/plaintext_cluster_c1024_m1_3.txt) |
| plaintext_cluster_c1024_m8 | 110065.20 | 109706.60-110624.20 | 115980.000 | 109000.000-118750.000 | [1](raw/plaintext_cluster_c1024_m8_1.txt) [2](raw/plaintext_cluster_c1024_m8_2.txt) [3](raw/plaintext_cluster_c1024_m8_3.txt) |
| plaintext_cluster_c2048_m1 | 69365.10 | 67660.50-69715.50 | 63730.000 | 58880.000-64470.000 | [1](raw/plaintext_cluster_c2048_m1_1.txt) [2](raw/plaintext_cluster_c2048_m1_2.txt) [3](raw/plaintext_cluster_c2048_m1_3.txt) |
| plaintext_cluster_c2048_m8 | 114128.60 | 113961.40-115910.80 | 182870.000 | 170970.000-199320.000 | [1](raw/plaintext_cluster_c2048_m8_1.txt) [2](raw/plaintext_cluster_c2048_m8_2.txt) [3](raw/plaintext_cluster_c2048_m8_3.txt) |

## [tls-cluster](raw/tls_cluster_metadata.txt)

First / peak / last over 341 observations in [tls_cluster_cpu_rss.tsv](raw/tls_cluster_cpu_rss.tsv) for process_cpu_seconds were 0.12 / 491.16 / 491.16, with RSS 268108 / 555888 / 553104 KiB.

| Cohort | Median req/s | Range | Median p99 us | Range | Raw samples |
|---|---:|---:|---:|---:|---|
| tls_cluster_c64_m1 | 58410.20 | 58211.10-58816.20 | 3320.000 | 3040.000-3540.000 | [1](raw/tls_cluster_c64_m1_1.txt) [2](raw/tls_cluster_c64_m1_2.txt) [3](raw/tls_cluster_c64_m1_3.txt) |
| tls_cluster_c64_m8 | 127996.80 | 127456.80-128201.60 | 7990.000 | 7780.000-8060.000 | [1](raw/tls_cluster_c64_m8_1.txt) [2](raw/tls_cluster_c64_m8_2.txt) [3](raw/tls_cluster_c64_m8_3.txt) |
| tls_cluster_c256_m1 | 59635.10 | 59374.00-60193.00 | 10700.000 | 10680.000-11270.000 | [1](raw/tls_cluster_c256_m1_1.txt) [2](raw/tls_cluster_c256_m1_2.txt) [3](raw/tls_cluster_c256_m1_3.txt) |
| tls_cluster_c256_m8 | 126829.60 | 126424.00-127247.20 | 23160.000 | 23150.000-23610.000 | [1](raw/tls_cluster_c256_m8_1.txt) [2](raw/tls_cluster_c256_m8_2.txt) [3](raw/tls_cluster_c256_m8_3.txt) |
| tls_cluster_c512_m1 | 58539.60 | 58439.70-58633.70 | 19850.000 | 19680.000-20170.000 | [1](raw/tls_cluster_c512_m1_1.txt) [2](raw/tls_cluster_c512_m1_2.txt) [3](raw/tls_cluster_c512_m1_3.txt) |
| tls_cluster_c512_m8 | 123410.40 | 122607.20-123477.60 | 37930.000 | 37820.000-38050.000 | [1](raw/tls_cluster_c512_m8_1.txt) [2](raw/tls_cluster_c512_m8_2.txt) [3](raw/tls_cluster_c512_m8_3.txt) |
| tls_cluster_c1024_m1 | 55182.60 | 54341.80-55367.50 | 33300.000 | 32700.000-34270.000 | [1](raw/tls_cluster_c1024_m1_1.txt) [2](raw/tls_cluster_c1024_m1_2.txt) [3](raw/tls_cluster_c1024_m1_3.txt) |
| tls_cluster_c1024_m8 | 117751.20 | 116909.60-119290.40 | 74390.000 | 71540.000-76590.000 | [1](raw/tls_cluster_c1024_m8_1.txt) [2](raw/tls_cluster_c1024_m8_2.txt) [3](raw/tls_cluster_c1024_m8_3.txt) |
| tls_cluster_c2048_m1 | 50537.70 | 50360.80-51656.50 | 71450.000 | 67610.000-72570.000 | [1](raw/tls_cluster_c2048_m1_1.txt) [2](raw/tls_cluster_c2048_m1_2.txt) [3](raw/tls_cluster_c2048_m1_3.txt) |
| tls_cluster_c2048_m8 | 116136.00 | 114484.00-116471.20 | 146110.000 | 145490.000-146180.000 | [1](raw/tls_cluster_c2048_m8_1.txt) [2](raw/tls_cluster_c2048_m8_2.txt) [3](raw/tls_cluster_c2048_m8_3.txt) |

External raw.tar.gz SHA-256 `eb770da892389d35398465b37d4b02c272bf812f22b33d1cc7d10e5d6cea11d1`
