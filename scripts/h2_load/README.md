# H2 matrix load generator

The matrix builds h2load from the nghttp2 1.70.0 release archive at
revision `85e300c79fb6dbcfa9c1013215c8710c1c2cd3d2`. The Nix expression
pins the archive digest and uses the repository's locked Nixpkgs toolchain.
The local correction applies to this benchmark tool only.

Timed runs measure streams whose terminal callback runs during the main
window. A response can start in warm-up and finish in the measured window.
The request summary counts starts for that completion cohort, and a
separate `window submissions` line records the actual number of submissions
made during the main window. A response that is still open when the window
ends does not enter the status histogram. Stream resets and timeouts during
measurement still count as failures.

The correction preserves the measured window, traffic schedule, rate
numerator, and latency sampling. The matrix stores h2load output verbatim.
Its provenance records the generator revision, correction digest, and
executable digest.

Build the generator and run its deterministic callback fixture from the
repository root.

```sh
nix build --impure --no-link --print-out-paths --expr '(import ./scripts/h2_load/default.nix).out'
```
