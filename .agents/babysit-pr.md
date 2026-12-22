# Meatbox PR checks

## Checks

```json
{
  "workflows": [
    {
      "name": "ci",
      "checks": ["format", "lint", "rust", "apple"],
      "rerunOn": ["cancelled", "timed_out", "action_required"]
    }
  ],
  "missingCheckAfter": {}
}
```

Use the commands in `.agents/run-these.md` to reproduce failures. For `format`, run
`scripts/swift-tool.sh swiftformat --lint .` (pinned in `scripts/swift-tools.env`) and inspect
the diff. For `lint`, run `scripts/swift-tool.sh swiftlint lint --strict` and fix violations.
For `rust`, check rustfmt, Clippy and workspace tests. For `apple`, check the Xcode version,
Swift tests and each app build.

## Adjudication

Check each blocking finding against the current head. Run `babysit-pr dispose` before any
fix brief. Group verdict-changing fixes in one push per verdict. Use evidence for a rebuttal
or a waiver for a non-material finding. Follow the babysit-pr step-backs and stop rule.

## Service operations

Use `$PANEL_API_URL` for Unfret operations. If no Unfret check appears, comment
`@unfret review` on the PR. Mergify handles merging.
