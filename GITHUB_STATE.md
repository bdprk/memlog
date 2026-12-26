# GitHub State Snapshot (rollback anchor)

Captured: 2026-12-27 (Asia/Shanghai), before comprehensive optimization pass.

## Post-optimization state (2026-12-27 strict review pass)

- **PUSHED**: `origin/main` == local `main` == `5a8f010` (fast-forward `edee24e..5a8f010`, 25 commits). Verify with `git fetch && git rev-parse origin/main`.
- Pass range: 25 commits from `2f1a1b8` (first) up to `5a8f010` on top of anchor `edee24e`.
- All commits are additive on top of the `rollback-pre-optimize-20261227` anchor; nothing has been force-pushed or rebased.
- Verification at HEAD: `eval` 53/53 cases green (recall@5=1.0, mrr=1.0, ndcg@10=0.9919, stale_acc=1.0, forbidden=0); E2E 24 scenario groups / 568 assertions PASSED; clean build from committed sources.
- Local rollback still available: `git reset --hard rollback-pre-optimize-20261227` (rewinds local `main` to the anchor; the pushed history on origin is unaffected).

## Remote

- origin: https://github.com/bdprk/memlog.git (fetch/push)
- Default branch: main

## State at capture time

- Local branch `main` == `origin/main` == `edee24e01380bbd0c892bbfc9dac595025b31608`
- HEAD commit: `edee24e fix(ci): enable Darwin file locking and signal declarations` (2026-12-26 20:26:26 +0800)
- Working tree: clean (verified with `git status`)
- Stashes: none
- Local rollback tag: `rollback-pre-optimize-20261227` -> `edee24e01380bbd0c892bbfc9dac595025b31608`

## How to roll back

- Discard local work only: `git reset --hard rollback-pre-optimize-20261227` (on branch main).
- Restore remote main to this exact state (DESTRUCTIVE, needs explicit user consent):
  `git push --force-with-lease origin rollback-pre-optimize-20261227:main`
- Verify anchor still exists: `git rev-parse rollback-pre-optimize-20261227`

## Recent history at capture time (newest first)

```
edee24e fix(ci): enable Darwin file locking and signal declarations
3510897 fix(ci): use POSIX socket readiness and DNS on macOS
d88c906 fix(ci): support Darwin threads and isolate the E2E process exit code
b7f0194 fix(okf): use portable paths for decision and session pages
e824391 fix(ci): check out pinned AE 1.0.2 at the compiler and stdlib path
4b8380c fix(store): finalize generated event IDs inside the L2 append lock
9afa001 fix(search): use the requested scoring clock for JSON age_days
555094b perf(index): retain query postings and filtered candidates with global BM25 statistics
012ffdb fix(ci): preserve eval layout and test extracted release archives
5b5796a test(hybrid): compute real bigram vectors and verify query-specific ranking
```