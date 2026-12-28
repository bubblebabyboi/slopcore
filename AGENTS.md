# AGENTS.md

Working rules for AI agents (and humans) on this repository. Project
background, ISA status and evidence live in `README.md`, `docs/CORE.md`
and `docs/evidence/`.

## Environment

- First-time setup in the main checkout: `./scripts/install_deps.sh --gcc15`
  (packages, a pinned GCC 15+ in `deps/`, SoftFloat and riscv-tests),
  plus `./scripts/setup.sh --fetch-act` for ACT/Sail.
- In every shell: `source deps/env.sh` (bash or zsh; puts the GCC 15+
  RISC-V toolchain first on `PATH`, sets `RISCV_TESTS_DIR`). With
  `--gcc15` that toolchain also builds the core tests, unlike CI
  (Ubuntu's GCC 13); all gates pass with both.
- The `regression.yml` and `core-regression.yml` CI workflows
  `apt-get install verilator` on `ubuntu-24.04`, which gives 5.020
  (this changes if the runner image is bumped). It rejects some
  constructs that newer ones accept, such as Homebrew's (e.g.
  `%Error-IMPURE` on a variable-index write to a local inside a
  package function). Before opening a PR that touches RTL or
  testbenches, also lint and build with the CI version, e.g.
  `docker run --rm -v "$PWD":/w -w /w ubuntu:24.04 sh -c 'apt-get update -qq && apt-get install -y -qq verilator make && make lint'`;
  never install it system-wide.
- Baseline gates: `make test`, `make lint`, `make core-test`,
  `make riscv-tests`; ACT on the core via `scripts/build_act4_core.sh`
  then `sim/run_act_core_par.sh`.
- Units with a formal proof (`tb/formal`): `make -C sim formal` after a
  change to one of them ([docs/VERIFICATION.md](docs/VERIFICATION.md#formal-proofs)).
- Linux boot and full ACT on the core, on the reference core of the tests and
  on the FPGA version of each, and the full directed suites (caches on and off)
  on the reference core: every night on `main`; before a merge label the PR
  `full-regression`, or `gh workflow run full-regression.yml --ref <branch>`.
- Pull requests run only the short tests, so a bug can reach `main`. Look at the
  runs of the night before the first merge of the day
  ([docs/VERIFICATION.md](docs/VERIFICATION.md#what-runs-when)).

## No Python

Building, testing and measuring work without Python (#247). Do not add
`.py` files, calls of Python, or tools that need it, such as SymbiYosys.
Write new tools in C++, like `regs/gen_regs.cpp` and `tools/core-model`, or
in a few lines of shell. CI fails if there is a `.py` file, and its jobs
replace `python3` by a script that fails (`.github/actions/no-python`): a
new job does that, too, right after it has installed its packages.

## Long-running commands

Run anything that takes more than a minute or two (Verilator builds,
`make core-test`, riscv-tests, ACT, TestFloat, synthesis, OpenROAD) in
the background, logging to a file under `build/`, and keep working
while it runs. Report wall-clock time with results.

## Subagents work in git worktrees

- Every subagent that changes files works in its own git worktree on
  its own branch, never in the main checkout or another agent's
  worktree, so parallel work cannot collide.
- Branch from the current `main`; name the branch after the feature
  (e.g. `fpu-multicycle`).
- Do not copy or re-fetch dependencies into a worktree. Run
  `scripts/worktree_setup.sh` from inside the worktree: it symlinks
  `deps/` and the `third_party/` sources to the main checkout.
  `riscv-arch-test` is the one exception (the ACT flow writes into it),
  so it gets its own detached `git worktree` of the main checkout's
  clone, which shares git objects instead of copying them.
- Never write into symlinked `deps/` or `third_party/` from a worktree.
  `build/` is per-worktree. Flows that write into `third_party/` other
  than ACT (`scripts/install_deps.sh`) must run in the main checkout, one
  at a time.
