# 0028. Performance budgets

- Status: Proposed
- Date: 2026-12-08

## Context

The owner asked that the app guarantee its performance: speed should be measured and must not get worse without anyone noticing. This phase measured the sync core and the message list and fixed four costs that grew with the mailbox or with what was open (#93, #95, #97, #98; before and after figures in [performance.md](../performance.md)). Each was found only because someone measured, and nothing stops such a cost from coming back. The measurements are opt-in commands that print JSON lines. Only some of their numbers repeat. Between two runs on the same machine, four read medians differed by 1.3 to 1.4 times (first page, deep page, sidebar, unified inbox), while the 1,200-row read and opening the store held. Read p95s differed by up to 3.5 times and write p95s by up to 3.8 times. The write cells that differed by more than 30% are listed under performance.md's write table. The 5,000-, 20,000- and one-INBOX sync figures are single runs.

## Decision

- Only numbers that held between two runs get a budget. One exception: a single-run figure may be one side of a ratio when no other budget guards against growth with the mailbox's size. Such a ratio gets a wide bound, 0.5.
- Where possible, a budget is a ratio of two numbers measured in the same session on the same machine. A ratio does not depend on the machine, so a shared CI runner can check it. Its bound is at least 1.5 times away from the worst ratio measured, rounded looser.
- Absolute budgets are only for numbers a user feels, and hold only on the reference machine of performance.md (Apple M4 Pro, 14 cores, 48 GB, release builds, local Dovecot, runs started below a 1-minute load of 3). Each is the worse run times 1.5 for times and memory, or divided by 1.5 for rates, rounded looser. Between the runs, the budgeted numbers differed by at most 11% and any stable number by at most 29%. At the budgeted sizes, this phase's fixed costs were 3.2 to about 500 times, so 1.5 should neither fail on noise nor miss such a regression.

| Budget | Kind | Measured (performance.md); headroom |
|---|---|---|
| With the sidebars and 50 pages open, against 1 page: settled time of a new header or flag change at most 2.8 times; batch rate (settled) of 1,000 new headers at least 0.6 times | ratio | 1.25 to 1.82 times, headroom 1.54; 33,000 to 34,700 against 32,600 to 36,600 /s, headroom at least 1.5 |
| Commit of a new header with the sidebars and 50 pages open, against nothing open: at most 2 times | ratio | 0.116 against 0.32 to 0.39 ms, headroom over 5 |
| Median of a page 50,000 messages deep, against the first page: at most 2 times | ratio | 2.03 to 2.90 against 2.06 to 2.73 ms, headroom 1.9 |
| Five mailboxes, at 50,000 messages against 5,000 (single run): first sync's messages per second and bodies per second each at least 0.5 times | ratio | 9,881 and 9,901 against 9,259, headroom 2.1; 95.5 to 96.0%, headroom 1.9 |
| First sync of 50,000 messages in five mailboxes, headers only: at most 7.6 s; peak memory at most 80 MB | absolute | 5.05 and 5.06 s; 52.6 and 52.7 MB |
| Body download of those messages: at least 980 bodies/s; peak memory at most 62 MB | absolute | 1,484 and 1,491 bodies/s; 41.1 MB |
| New header with the sidebars and 50 pages open, settled (median): at most 5.7 ms; batch of 1,000: at most 46 ms | absolute | 3.60 to 3.76 ms; 28.7 to 30.3 ms |
| Store of 100,000 messages: opening it (median) at most 1.8 ms; peak memory with 10,000 messages loaded at most 225 MB | absolute | 1.05 to 1.17 ms; 139.1 to 149.5 MB |

Before #95, the bodies ratio was about 0.1 (24 s for 5,000 messages, 21 bodies/s at 50,000). The page ratio holds within a run, although read medians vary between runs. Not measured yet, so without a budget: app launch, scrolling and main-thread hangs, the reading view and the HTML sanitiser in the app, search, a debug build, slower Macs, iOS, real providers over the network, TLS, syncing new messages, flag changes and expunges, large and on-demand bodies, more than 100,000 messages, and stores grown over time. Each would get a budget in a new record once its measurement is in performance.md. For now, the budgets accept the known costs listed in performance.md: after a batch of 1,000, the first page re-reads its 1,200 rows (12.2 to 13.9 ms); the sidebar counts read the account's indexes in full (2.09 to 2.80 ms); with 50 pages, a flag change settles 1.57 to 1.82 times later than with one page; and one INBOX's second sync (0.12 s, 30.9 MB) and first-sync peak (51.3 MB) are above the 2026-12-02 baseline, for a cause not yet investigated.

The measurement commands stay opt-in and outside `scripts/check.sh`, which must stay fast. A scheduled CI job, built after this record, would run them and compare the ratio budgets using their JSON lines. The absolute budgets would be measured on the reference machine, one measurement at a time, at the end of each roadmap stage and before each release, and performance.md would be updated then. A number outside its budget would be measured once more, and would count as broken only if it is outside again. A broken budget would be a regression to fix. A change that knowingly breaks a budget would need a new record that supersedes the number.

## Alternatives considered

No budgets, measuring on demand: this is how this phase's costs went unnoticed. Absolute budgets in CI on every pull request: hosted runners are noisy and shared, so these budgets would fail on noise or miss a 3-times regression. Wall-clock asserts in unit tests: they would make `scripts/check.sh` fail on a loaded machine or a hosted runner, and unit tests never wait for wall-clock time (CLAUDE.md).

## Consequences

If one of this phase's costs came back, it would break a budget: a ratio budget in the scheduled job, or an absolute one at the end of the stage. Ratios miss a slowdown that hits both sides equally. Only the absolute budgets catch it, on one machine, once per stage. The absolute budgets promise nothing about slower Macs, real providers or real mail. Measuring costs time on the reference machine at each stage end, and runner time for the scheduled job.

## Questions for the owner

1. Margin: 1.5 times for absolute and ratio budgets, and 0.5 for a ratio with a single-run side. Recommendation: accept, and tighten once more runs show the spread.
2. Should a broken ratio budget in the scheduled job block merging, or only file an issue? Recommendation: file an issue and block the end of the stage until it is fixed or superseded; the job runs after merges, and one bad hosted run should not stop work.
3. Are the budgets part of each roadmap stage's definition of done? Recommendation: yes. A stage ends with the absolute budgets measured and performance.md updated.
4. Is the reference machine the one in performance.md? Recommendation: yes. If it changes, a new record derives the absolute budgets again on the new machine.

## Revisit when

The reference machine changes, the scheduled job has run long enough to show how much the ratios vary, something that is not measured now gets a measurement, or the store or the sync engine is redesigned.
