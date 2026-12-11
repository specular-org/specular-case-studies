# lease-client: TLA+ models and TLC counterexamples by upstream issue

TLA+ models of [marcbrooker/lease-client](https://github.com/marcbrooker/lease-client), with the TLC counterexample that goes with each of fifteen issues in its tracker. Each `issue-<n>` folder can be checked on its own: it holds the model, one TLC configuration, and the TLC output with the counterexample.

All fifteen issues are closed. A model describes the code before the fix.

The files are copied unchanged from [Specular](https://github.com/specular-org/Specular) runs. Their comments refer to a modeling brief, numbered scenarios, defect-ledger rows (`D-n`) and guidance questions; those documents belong to the run records and are not included here.

## Checking a folder

You need Java 11 or later and `tla2tools.jar` from the [TLA+ releases](https://github.com/tlaplus/tlaplus/releases). The models use only the standard modules.

```sh
cd issue-03
java -cp /path/to/tla2tools.jar tlc2.TLC -config MC_hunt_s2_stall.cfg MC.tla
```

TLC reports `Error: Invariant HeartbeatSentInTime is violated.` and prints the trace. Every configuration finishes within seconds. In `issue-19` the module to check is `MChunt.tla` instead of `MC.tla`.

## Issues

| Issue | Folder | Configuration | Invariant violated | States in trace |
|---|---|---|---|---|
| [#3](https://github.com/marcbrooker/lease-client/issues/3) | [`issue-03`](issue-03/) | `MC_hunt_s2_stall.cfg` | `HeartbeatSentInTime` | 15 |
| [#5](https://github.com/marcbrooker/lease-client/issues/5) | [`issue-05`](issue-05/) | `MC_hunt_s1_release.cfg` | `ReleaseNotStuck` | 12 |
| [#8](https://github.com/marcbrooker/lease-client/issues/8) | [`issue-08`](issue-08/) | `MC_hunt_s1_silent.cfg` | `HeartbeatSentInTime` | 15 |
| [#9](https://github.com/marcbrooker/lease-client/issues/9) | [`issue-09`](issue-09/) | `MC_hunt_s1_ddb_renewal.cfg` | `HealthyHolderKeepsLease` | 44 |
| [#14](https://github.com/marcbrooker/lease-client/issues/14) | [`issue-14`](issue-14/) | `MC_hunt_s4_backoff_above_period.cfg` | `RetryDelayAtMostPeriod` | 4 |
| [#15](https://github.com/marcbrooker/lease-client/issues/15) | [`issue-15`](issue-15/) | `MC_hunt_s1_guard.cfg` | `GuardGoneAfterHeld` | 13 |
| [#19](https://github.com/marcbrooker/lease-client/issues/19) | [`issue-19`](issue-19/) | `MC_hunt_s1_park_handoff.cfg` | `HeartbeatSentInTimeHandOff` | 23 |
| [#21](https://github.com/marcbrooker/lease-client/issues/21) | [`issue-21`](issue-21/) | `MC_hunt_s4_beat.cfg` | `BeatSpacing` | 21 |
| [#23](https://github.com/marcbrooker/lease-client/issues/23) | [`issue-23`](issue-23/) | `MC_hunt_s4_retry_budget.cfg` | `TokensSpentOnlyByRetries` | 4 |
| [#24](https://github.com/marcbrooker/lease-client/issues/24) | [`issue-24`](issue-24/) | `MC_hunt_s1_wait_lost.cfg` | `WaitLostNeverHeld` | 12 |
| [#27](https://github.com/marcbrooker/lease-client/issues/27) | [`issue-27`](issue-27/) | `MC_hunt_s2_stale_fail.cfg` | `HoldOffDatedFromFailure` | 10 |
| [#32](https://github.com/marcbrooker/lease-client/issues/32) | [`issue-32`](issue-32/) | `MC_hunt_s1_addr_fallback.cfg` | `LeaseSurvivesWhileStoreAnswers` | 42 |
| [#33](https://github.com/marcbrooker/lease-client/issues/33) | [`issue-33`](issue-33/) | `MC_hunt_s1_connect_bound.cfg` | `ConnectAttemptBounded` | 21 |
| [#34](https://github.com/marcbrooker/lease-client/issues/34) | [`issue-34`](issue-34/) | `MC_hunt_s2_fork.cfg` | `FencedDefiniteHonest` | 17 |
| [#36](https://github.com/marcbrooker/lease-client/issues/36) | [`issue-36`](issue-36/) | `MC_hunt_s2_fenced.cfg` | `LogicalFencedAtMostOnce` | 18 |

The trace lengths are what the command above gives, with one TLC worker. The outputs included for `issue-09`, `issue-14` and `issue-23` come from runs with four workers and show a trace one state longer.
