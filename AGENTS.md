# Agent guide

`AGENTS.md` and `CLAUDE.md` are the same file. Change both together.

- Work belongs to Linear team `MEAT` (`.linear.toml`). A branch name includes its issue ID, and a PR body includes `Linear: MEAT-<n>`.
- Open PRs ready for review. Unfret reviews each head at push and publishes its verdict once the checks listed in `.github/unfret.json` pass; comment `@unfret review` when no `Unfret` check appears. Mergify merges once those checks and `Unfret` pass.
- `babysit-pr` watches a PR and reports what blocks it.
- Code is written and reviewed against `CODING_STANDARDS.md`. `REVIEW.md` records what a reviewer cannot see in a diff.
- Follow `.agents/run-these.md` for setup, checks and live proof.
- Follow `.agents/babysit-pr.md` for PR checks, findings and service operations.
- For Mac UI, sync, or local-service lifecycle changes, run the `verify-meatbox` two-minute Bombadil macOS smoke pass against the PR head on a dedicated disposable macOS test host before opening or closing the PR. Record the result with the PR evidence.
