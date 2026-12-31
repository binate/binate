# Unit Test Runner

Runs unit tests for all Binate packages across multiple execution backends.

## Running

```sh
./scripts/unittest/run.sh [-v|-q] <mode> [filter...]
```

Flags: `-v` (verbose — show all package results), `-q` (quiet — failures and summary only), default (dots for passes, detail for failures).

Run `./scripts/unittest/run.sh` with no arguments for full help.

### Quick examples

```sh
./scripts/unittest/run.sh builder-comp                Run all packages via the builder
./scripts/unittest/run.sh builder-comp vm             pkg/binate/vm via the builder
./scripts/unittest/run.sh basic                    builder-comp + builder-comp-int
./scripts/unittest/run.sh builder-comp ir codegen     pkg/binate/ir and pkg/binate/codegen
```

### Modes

Each mode is a chain of: `builder` (resolved BUILDER_VERSION binary), `comp` (compiler from current tree), `int` (bytecode VM).

| Mode | Description |
|------|-------------|
| `builder-comp` | Builder interprets cmd/bnc → compiles and runs tests |
| `builder-comp-int` | Compiled cmd/bni runs `--test` natively via bytecode VM |
| `builder-comp-comp` | Gen1 compiler compiles and runs tests |
| `builder-comp-comp-int` | Gen1-compiled cmd/bni runs `--test` natively via bytecode VM |
| `builder-comp-comp-comp` | Gen2 compiler compiles and runs tests |

Mode sets are defined in `scripts/modesets/` (one file per set, one mode per line). Adding a new mode set is just adding a file. Current sets: `basic`, `all`.

### Filters

Optional arguments filter packages by substring match (e.g. `ir` matches `pkg/binate/ir`). Multiple filters are OR'd.

`--run <substr>` runs only the `Test*` functions whose names contain `substr`, in every mode
(`./scripts/unittest/run.sh --run TestFoo builder-comp vm`).  A substring no test matches fails
the run, and `--run` does not go with `--check-xpass`.

### Budgets

`UNIT_MAX_SECONDS` and `UNIT_MAX_RSS_MB`, when set, fail a package whose run (its compile and
its tests) takes longer than that many seconds, or has a process holding more than that many MB
resident, killing the run (`scripts/lib/proc-guard.sh`; a batch of the double-VM lane counts as
one run).  Unset, a package runs unwatched.

## Test Convention

- Test files: `*_test.bn` in the package directory
- Test functions: `func TestXxx() testing.TestResult`
- Return `""` for pass, non-empty string for failure message
- Must `import "pkg/builtins/testing"` for the `TestResult` type
- Test files are excluded from normal builds

## Expected Failures (xfail)

`scripts/unittest/<pkg-path>.xfail.<mode>` marks a package as expected failure for that mode. Slashes in the package path are replaced with dashes.

Example: `scripts/unittest/pkg-vm.xfail.builder-comp-comp-int` with contents describing the reason.

`scripts/unittest/<pkg-path>.xfail.all` marks a package as expected to fail in **every** mode — one marker instead of one `.xfail.<mode>` per mode. A mode-specific `.xfail.<mode>` takes precedence. ("all" here means every mode, not the `scripts/modesets/all` set, which omits `native_x64_darwin`.)

## Per-Test Allow-Lists (only)

`scripts/unittest/<pkg-path>.only.<mode>` lists, one name a line (a line starting with `#` is a comment), the `Test*` functions a package runs in that mode and the test files (`<name>_test.bn`) it loads for them.  The bni-based modes (`*-int`) pass the names to `bni --test --only`, which runs only the functions listed and loads only the test files listed, by exact name, and fails the package on a name it has no test or file of; a `.only` file in any other mode fails the package.  The double-VM lane runs `pkg/binate/check` from one, so a new check test runs there only once it is added to `pkg-binate-check.only.builder-comp-int-int`, and a test file only with every test file whose helpers it uses.  Hygiene's `unittest-only-lists` check holds each list to its package: every name is a test file of it, or a `Test*` function of the file it is listed under, and no listed file uses a declaration of a test file left out.

## Package Discovery

The runner automatically discovers all packages with `*_test.bn` files under `pkg/` and `cmd/`. No manual registration needed.
