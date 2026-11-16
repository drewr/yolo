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
