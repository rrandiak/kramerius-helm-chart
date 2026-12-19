# Mutation checks

Run the default sample with `make mutation-check`. Pass options through
`MUTATION_ARGS`, for example `make mutation-check MUTATION_ARGS="--group lua --max 0"`
to run every Lua mutant, or add `--list` to inspect candidates without running tests.
`--file` filters paths, `--seed` makes sampling repeatable, and `--jobs` is fixed at 1
because test runs share container resources.

Each candidate is applied to a temporary copy under `.run/mutation/`; the working tree is
never changed by the runner. A failing test kills a mutant, a passing test means it
survived, and a test exceeding its configured timeout is recorded separately. Results
are written to `.run/mutation/report.md`, with kill counts by group and file.

Survivors include the source line before and after the mutation. A survivor can mean a
missing test or dead code; both are worth a look. The report is evidence for follow-up
work, not a reason to weaken the existing checks.

The SQL group is currently commented out in `targets.yaml` because this base does not
contain `ci/detection-cases.sh`. Enable it when that test script is available.

## Sharing the machine

A full run takes long. Run it without an outer lock and set `MUTATION_WRAP` to a lock wrapper, so
each mutant's test takes the machine-wide test lock on its own and other test runs interleave:

```sh
MUTATION_WRAP=/path/to/serial.sh make mutation-check MUTATION_ARGS="--group lua --max 0"
```
