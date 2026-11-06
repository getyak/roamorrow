# Local branch and PR audit — 2026-11-06

Remote: the configured getyak/solo-compass URL redirects to getyak/roamorrow. Fetched all remotes with pruning; main fast-forwarded from 6dd904ed to 340ae538. Initial remote open PR count was zero.

Inspected all local heads with patch equivalence (`git cherry origin/main <branch>`) and each worktree's tracked/untracked status. A different old file is not automatically missing work: the three dirty historical Pi worktrees were compared semantically to subsequent main changes.

| Local work | Current coverage | Action |
| --- | --- | --- |
| ef4db932, unused UI styles and design provenance | BilingualCityRow deletion already in 304d1837; unused token/helper removals and four design documents still absent | Restore only the remaining six-file change in GET-414 / PR704, a6c5733f. Exclude old AGENTS and generated project edits; mark old release/Figma evidence historical. |
| Pi 20260920-184615-e0a66922, DeepSeek migration | 20fd1015 / PR641; later centralized legacy model names, stronger source-ID checks, shared test loader in 304d1837 | Preserve old worktree; no duplicate PR or rollback. |
| Pi 20260920-195500-9675cc1f, Swift concurrency and permission seams | 74f76c46 and subsequent VoiceService permission/lifecycle changes | Preserve old worktree; no effective feature omission found. |
| Pi 20261024-014623-ad35883d, Harness | 492184de / PR674; later auth limiting, quoted Gmail queries, calendar consent and PostgreSQL18 deployment fixes | Preserve old worktree; restoring the stale draft would regress later fixes. |

No user changes, accounts, services or old worktrees were removed. Initial branch audit and cleanup were independently reviewed. PR704 and the new GET-415 chat PR705 remain subject to current hosted CI gates; GitHub reports the Actions account budget prevents jobs from starting. Their Linear issues remain In Progress / need human.
