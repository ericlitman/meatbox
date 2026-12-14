# Review

Unfret reads this file and `CODING_STANDARDS.md` at the pull request's base commit. Record here the repository contracts and operator policy a reviewer cannot see in a diff. A finding blocks merge until a change fixes it, a code fact disproves it, or the repository owner waives it on the exact head. A preference or a hardening that changes no outcome is not a defect.

- This repository is public. Use synthetic fixtures. Keep private hosts, accounts, team IDs,
  local paths and real workspace data out of tracked files.
- `Apps/Config/Base.xcconfig` must build for Mac and Simulator without a provisioning profile.
  Local team and bundle overrides belong in the ignored `Apps/Config/LocalSigning.xcconfig`.
- Keep the package and app sources compatible with Swift 6.0 and Xcode 16 on `macos-15`.
