## Open Learnings

## Open Decisions

## Session Notes
- spec loop completed (outcome: success) — chained to plan (job `gh-3`).
- plan loop completed (outcome: success) — chained to dev (job `gh-3`).
- Phase 1 done: `infra.Profile`/`awsArgsFor`/`awsTry`/`awsFor` + `*For` provisioners + `waitSsmOnline`; `session.SshTarget`/`sshArgs`/`splitSshArgs`; `datum.datumSsh` is now a wrapper; `keys.prepareIrohSession`/`recordIdentity`; flake `tools` gained `crane` and the description mentions EC2. Gates: `zig build test`, `zig fmt --check`, ReleaseSafe, `nix build` all pass; `yolo version` = `5a57506-dirty`.
- Commit covers Phase 1 of 5 (shared foundations): the two repo-wide learnings were promoted into `techContext.md` and `systemPatterns.md`.
- Phase 2 done: `src/ec2.zig` pure section (registry/digest/ECR naming, docker config render + parse, shellQuote, userData, envFile, startScript) with 9 unit tests. `main.zig`'s test block imports `ec2.zig` so its tests run before Phase 4 wires the backend; Phase 4 should replace that with the real `const ec2` import.
- dev loop paused for validator review (job `gh-3`, task `a1a32420`): Required checks failed: tests_pass. Review and address, then call loop_continue to re-run validators.
- dev loop iterating (round 1) — repeat_until 'all_phases_complete' not yet met (job `gh-3`).
- Commit covers Phase 2 of 5 (the `ec2.zig` pure section and its tests); the ArrayList/allocator learning was promoted into `techContext.md`.
- dev loop iterating (round 2) — repeat_until 'all_phases_complete' not yet met (job `gh-3`).
- Phase 3 done: `ec2.zig` IO boundary — `ec2New` steps 1–10, `writeMeta`, `waitForSsh`, `ssmRun` (base64 params file, 2 s poll, best-effort `delete-command`), `ec2Attach`, `ec2Logs`, `ec2Ls`, `ec2Rm`. ECR flags are `--repository-names` for `describe-repositories` but `--repository-name` for `describe-images`. `ec2Ls` rows are arena-duped (a `&local_array` in a loop is a dangling slice) and look up state/type by instance id, `gone`/`-` when absent. A test takes the IO entry points' addresses so the test build analyzes them before Phase 4 wires them.
- Gates after Phase 3: `zig build test`, `zig fmt --check src build.zig`, `zig build -Doptimize=ReleaseSafe`, `nix build` all pass. No live AWS run yet — that is Phase 5 and needs `aws sso login --profile datum-sandbox-admin`.
- Commit covers Phase 3 of 5 (the `ec2.zig` IO boundary); the dangling-loop-slice and ECR-flag learnings were promoted into `techContext.md`.
