# 0028. Performance budgets

- Status: Proposed
- Date: 2026-12-08

## Context

The owner asked that the app guarantee its performance: speed should be measured and must not get worse without anyone noticing. This phase measured the sync core and the message list ([performance.md](../performance.md)) and fixed four costs that grew with the mailbox or with what was open. Before #93 every write fetched the store's observations before returning (a new header committed in 133 ms with 50 pages open). Before #95 the body download grew with about the square of the number of bodies (2,423 s for 50,000 messages, 152 s after it). Before #97 it switched mailboxes for most bodies (35.6 s after it, same conditions). Before #98 every loaded page fetched again at every write (225 ms of processor time per new header with 50 pages, 7.9 ms after it). Each was found only because someone measured, and nothing stops such a cost from coming back. The measurements are opt-in commands that print JSON lines: the store and message list tests, the HTML sanitiser tests (none of their numbers are in performance.md yet) and the first-sync script. Only some of their numbers repeat. Two runs on the same machine differed by more than 30% in read medians (the first run 14 to 42% slower), read p95s (up to 3.5 times), write p95s (up to 3.8 times), sub-millisecond commit medians, the writes with nothing or only the sidebars open, and the processor time with one page. The 5,000-, 20,000- and one-INBOX sync figures are single runs.

## Decision

Speed would be promised by budgets, chosen by these rules:

- Only numbers that held between two runs get a budget. The unstable and single-run figures above get none.
- Where possible a budget is a ratio of two numbers from the same run. A ratio does not depend on the machine, so a shared CI runner can check it.
- Absolute budgets are only for the numbers a user feels, and they hold only on the reference machine of performance.md (Apple M4 Pro, 14 cores, 48 GB, release builds, local Dovecot, each run started below a 1-minute load of 3). Each is the slower of the two runs times 1.5, rounded so the budget is looser. Between the two runs the budgeted numbers differed by 0.2% (first sync) to 11% (opening the store), so 1.5 is more than four times their largest spread. It also covers the largest spread of any stable number, 29% (processor time with 10 pages). It is also less than half of the smallest regression fixed in this phase: #93's batch rate went from 2,400 to 7,600 /s, 3.2 times. The others ranged from 4 to about 500 times. A page of the list gets 2 times instead, because its median differed 1.33 times between the runs. Its budget only catches gross regressions.

| Budget | Kind | Measured (performance.md) |
|---|---|---|
| Processor time and settled time of a new header or flag change with the sidebars and 50 pages open, against 1 page: at most 2.5 times | ratio | 1.09 to 1.82 times |
| Commit of a new header with the sidebars and 50 pages open, against nothing open: at most 2 times | ratio | 0.116 against 0.32 to 0.39 ms |
| Batch rate (settled) of 1,000 new headers, 50 pages against 1 page: at least 0.7 times | ratio | 33,000 to 34,700 against 32,600 to 36,600 /s |
| Median of a page 50,000 messages deep, against the first page: at most 2 times | ratio | 2.03 to 2.90 against 2.06 to 2.73 ms |
| First sync, five mailboxes, messages per second at 50,000 against 5,000: at least 0.8 times | ratio | 9,881 and 9,901 against 9,259 |
| Body download, five mailboxes, bodies per second at 50,000 against 5,000: at least 0.8 times | ratio | 95.5 to 96.0% |
| First sync of 50,000 messages in five mailboxes, headers only: at most 7.6 s; peak memory at most 80 MB | absolute | 5.05 and 5.06 s; 52.6 and 52.7 MB |
| Body download of those messages: at least 980 bodies/s; peak memory at most 62 MB | absolute | 1,484 and 1,491 bodies/s; 41.1 MB |
| New header with the sidebars and 50 pages open, settled (median): at most 5.7 ms; batch of 1,000: at most 46 ms | absolute | 3.60 to 3.76 ms; 28.7 to 30.3 ms |
| Opening the store of 100,000 messages (median): at most 1.8 ms | absolute | 1.05 to 1.17 ms |
| First page of the large inbox, 200 messages (median): at most 5.5 ms | absolute | 2.06 to 2.73 ms |
| Peak memory of the store measurement, 10,000 messages loaded: at most 225 MB | absolute | 139.1 to 149.5 MB |

The two ratios against 5,000 messages rest on one run at 5,000, so their bound is wide. The page ratio holds within a run, even though the read medians vary between runs.

The following have no budget because they are not measured yet: app launch, scrolling and main-thread hangs, the reading view and the HTML sanitiser in the app, search, a debug build, slower Macs, iOS, and real providers over the network. Each gets a budget, in a new record, once its measurement is in performance.md.

The budgets accept these known costs for now:

- After a batch of 1,000 above an open list, the first page reads its 1,200 rows again (12.2 to 13.9 ms), so the list settles 2.6 to 2.9 times after the commit.
- The sidebar counts read the account's indexes in full at every write (2.09 to 2.80 ms for 85,600 messages).
- With 50 pages open, a flag change settles 1.57 to 1.82 times later than with one page.
- With one INBOX, a second sync now takes 0.12 s and 30.9 MB and the first sync peaks at 51.3 MB. The 2026-12-02 baseline was 0.05 s, 18 MB and 41 MB. These are single runs, and the cause was not investigated.

How the budgets would be checked:

- The measurement commands stay opt-in and outside `scripts/check.sh`, which must stay fast.
- A scheduled CI job, built after this record, would run the commands and compare the ratio budgets using their JSON lines.
- The absolute budgets would be measured on the reference machine, one measurement at a time, at the end of each roadmap stage and before each release. performance.md would be updated then. A number outside its budget is measured once more, and the budget counts as broken only if the second run is outside it too.
- A broken budget is a regression to fix. A change that knowingly breaks a budget would need a new record that supersedes the number.

## Alternatives considered

- No budgets, measuring on demand: this is how this phase's costs went unnoticed until someone looked.
- Absolute budgets in CI on every pull request: hosted runners are noisy and scarce. The macOS runner (`xcode-27`) is GitHub-hosted, and jobs sometimes wait for one. Such a budget would fail on noise, or be loose enough to miss a 3-times regression.
- Budgets as unit tests with wall-clock asserts: CLAUDE.md forbids unit tests that wait for or depend on wall-clock time.

## Consequences

- If one of this phase's costs came back, it would break a ratio budget in the scheduled job or an absolute budget at the end of the stage.
- Ratios miss a slowdown that hits both sides equally. Only the absolute budgets catch that, on one machine, once per stage, so such a regression could last a stage.
- The absolute budgets promise nothing about slower Macs, real providers or real mail; they cover generated data on a local server.
- Measuring takes time on the reference machine at each stage end, and runner time for the scheduled job.

## Questions for the owner

1. The margin: 1.5 times the slower run (2 times for a page of the list). Recommendation: accept it, and tighten it once more runs show the spread.
2. Should a broken ratio budget in the scheduled job block merging, or only file an issue? Recommendation: file an issue and block the end of the stage until the budget is fixed or superseded. The job runs after merges, and one bad run on a hosted runner should not stop work.
3. Are the budgets part of each roadmap stage's definition of done? Recommendation: yes. A stage ends with the absolute budgets measured and performance.md updated.
4. Is the reference machine the one in performance.md? Recommendation: yes. If it changes, a new record derives the absolute budgets again from runs on the new machine.

## Revisit when

The reference machine changes, the scheduled job has run long enough to show how much the ratios vary, something that is not measured now gets a measurement, or the store or the sync engine is redesigned.
