# Run summary: Orchestrator agent mode, unattended run

**The run stopped in Stage 0.** The write-outside-root check failed on the first cloud router-reference run. WebKit's system helper processes, started by the Orchestrator suite's browser case, created four folders in the per-user temp directory outside the throwaway root. See `stage-0.md` for the evidence. Stages 1 to 4 were not started, no gate was evaluated, and nothing was pushed. All scores are dev-set scores.

## What you must decide or supply before any gate can count, in order

1. **Isolation for system services.** Decide how agent-mode evals treat writes that macOS services make for the eval outside its sandbox, such as WebKit's helpers. The options are in `stage-0.md`, question 1. Nothing else can run until this is settled and `scripts/agent-mode/test-isolation.sh` passes again, extended with a browser-case canary and `~/Library/WebKit` and `~/Library/HTTPStorages` in the watched set.
2. **Leaked folders.** Approve deleting the four WebKit temp folders the failed run left behind (`stage-0.md`, question 2).
3. **Local lane.** Decide whether downloaded model weights may be read read-only through `OSU_MODELS_DIR`, and build the MLX kernels once (`make app`) or point `OSAURUS_MLX_METALLIB` at them. Without both, the local lane is blocked.
4. **Cloud lane.** Confirm the cloud model (`nearai/Qwen/Qwen3.8-27B`) and the spend cap ($10, provisional).
5. **Router reference.** With 1 to 4 settled, the router reference for `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier` has to be re-run under strict isolation. Then decide whether the provisional router-unchanged tolerance (0.05) stands. Under strict isolation the suites run with no teammates or seeded config, so some router cases may fail for that reason alone. The `team-*` failures on the invalid run hint at this, unverified.
6. **Spec open decisions.** Decide spec open decisions 2 (the 27B line), 3 (budgets: high-water, low-water, live tail, idle threshold), and 8 (cloud signals).
7. **Probability signals.** Pin the vmlx-swift probability hook (Parts 1 and 2). Until then, every probability signal stays recorded as missing, and calibration can't be scored.
8. **Held-out set.** Supply a held-out set built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated, only dev-set results.
9. **Hand review.** Review a sample of the dev cases by hand, as the spec requires.
10. **Live proof.** Live Release-app UI proof for every stage's PR is `BLOCKED` until Stage 5 (UI), which this run did not start.
