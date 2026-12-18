# Run summary: Orchestrator agent mode, unattended run

**The run stopped in Stage 0, for the second time.** The write-outside-root check failed during the cloud smoke pass. macOS's hourly Contacts sync (`AddressBookSourceSync`) wrote two files in `~/Library/HTTPStorages/com.apple.AddressBookSourceSync/` while the `Coding` suite was running. The timing and the denied services point to the scheduled sync, not the eval, but the check counts it as a failure and was not relaxed. See `stage-0.md` for the evidence. The first stop (WebKit helpers writing temp folders) is resolved: those cases are now tagged and skipped under strict isolation. Stage 0.1 to 0.6 and Stages 1 to 4 have not started, no gate was evaluated, and nothing was pushed. All scores are dev-set scores.

## What you must decide or supply before any gate can count, in order

1. **Other processes writing in the watched set.** Decide how the full watch of `~/Library/HTTPStorages` and `~/Library/WebKit` treats writes by other apps and system agents (`stage-0.md`, "Question after the second stop"). Until then the smoke pass can't finish and no long run can start.
2. **Smoke pass.** With 1 settled, finish the cloud smoke (30 pairs not run), build the app once, run the local smoke, and show you the result.
3. **Router reference.** Re-run `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier` under strict isolation, with the excluded cases counted as skipped in the denominators. Then decide whether the provisional router-unchanged tolerance (0.05) stands.
4. **Spec open decisions.** Decide spec open decisions 3 (budgets: high-water, low-water, live tail, idle threshold) and 8 (cloud signals).
5. **Probability signals.** Pin the vmlx-swift probability hook (Parts 1 and 2). Until then, every probability signal stays recorded as missing, and calibration can't be scored.
6. **Held-out set.** Supply a held-out set built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated, only dev-set results.
7. **Hand review.** Review a sample of the dev cases by hand, as the spec requires.
8. **Live proof.** Live Release-app UI proof for every stage's PR is `BLOCKED` until Stage 5 (UI), which this run did not start.
9. **Separate macOS user or VM** before hostile-input stress, as you asked.
