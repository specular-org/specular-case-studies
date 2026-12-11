# lease-client: TLA+ models and TLC counterexamples by upstream issue

TLA+ models of [marcbrooker/lease-client](https://github.com/marcbrooker/lease-client), with the TLC counterexample that goes with each of fifteen issues in its tracker. Each `issue-<n>` folder can be checked on its own: it holds the model, one TLC configuration, and the TLC output with the counterexample.

All fifteen issues are closed. A model describes the code at the commit listed for it, before the fix.

The files are copied unchanged from [Specular](https://github.com/specular-org/Specular) runs. Their comments refer to a modeling brief, numbered scenarios, defect-ledger rows (`D-n`) and guidance questions; those documents belong to the run records and are not included here.

## Checking a folder

You need Java 11 or later and `tla2tools.jar` from the [TLA+ releases](https://github.com/tlaplus/tlaplus/releases). The models use only the standard modules.

```sh
cd issue-03
java -cp /path/to/tla2tools.jar tlc2.TLC -config MC_hunt_s2_stall.cfg MC.tla
```

TLC reports `Error: Invariant HeartbeatSentInTime is violated.` and prints the trace. Every configuration finishes within seconds. In `issue-19` the module to check is `MChunt.tla` instead of `MC.tla`.

## Models

Six models cover the fifteen issues. Folders that share a model contain identical copies of its modules. `issue-19` adds `MChunt.tla`, which narrows one invariant of model C so that TLC reports one particular counterexample.

| Model | Covers | Commit | Folders |
|---|---|---|---|
| A | Core, driver and the store backends | [`08ebed8`](https://github.com/marcbrooker/lease-client/commit/08ebed8) | `issue-09` |
| B | Async driver | [`08ebed8`](https://github.com/marcbrooker/lease-client/commit/08ebed8) | `issue-14`, `issue-23` |
| C | DSQL backend and the driver that calls it | [`08ebed8`](https://github.com/marcbrooker/lease-client/commit/08ebed8) | `issue-03`, `issue-08`, `issue-19`, `issue-27` |
| D | Driver, `Lease` API, store adapters and DSQL connection slot | [`8cdb94a`](https://github.com/marcbrooker/lease-client/commit/8cdb94a) | `issue-05`, `issue-15`, `issue-21`, `issue-24` |
| E | DSQL backend | [`e45b920`](https://github.com/marcbrooker/lease-client/commit/e45b920) | `issue-32`, `issue-33` |
| F | Driver and DynamoDB adapter | [`e45b920`](https://github.com/marcbrooker/lease-client/commit/e45b920) | `issue-34`, `issue-36` |

## Issues

| Issue | Folder | Model | Configuration | Invariant violated | States in trace |
|---|---|---|---|---|---|
| [#3](https://github.com/marcbrooker/lease-client/issues/3) | [`issue-03`](issue-03/) | C | `MC_hunt_s2_stall.cfg` | `HeartbeatSentInTime` | 15 |
| [#5](https://github.com/marcbrooker/lease-client/issues/5) | [`issue-05`](issue-05/) | D | `MC_hunt_s1_release.cfg` | `ReleaseNotStuck` | 12 |
| [#8](https://github.com/marcbrooker/lease-client/issues/8) | [`issue-08`](issue-08/) | C | `MC_hunt_s1_silent.cfg` | `HeartbeatSentInTime` | 15 |
| [#9](https://github.com/marcbrooker/lease-client/issues/9) | [`issue-09`](issue-09/) | A | `MC_hunt_s1_ddb_renewal.cfg` | `HealthyHolderKeepsLease` | 44 |
| [#14](https://github.com/marcbrooker/lease-client/issues/14) | [`issue-14`](issue-14/) | B | `MC_hunt_s4_backoff_above_period.cfg` | `RetryDelayAtMostPeriod` | 4 |
| [#15](https://github.com/marcbrooker/lease-client/issues/15) | [`issue-15`](issue-15/) | D | `MC_hunt_s1_guard.cfg` | `GuardGoneAfterHeld` | 13 |
| [#19](https://github.com/marcbrooker/lease-client/issues/19) | [`issue-19`](issue-19/) | C | `MC_hunt_s1_park_handoff.cfg` | `HeartbeatSentInTimeHandOff` | 23 |
| [#21](https://github.com/marcbrooker/lease-client/issues/21) | [`issue-21`](issue-21/) | D | `MC_hunt_s4_beat.cfg` | `BeatSpacing` | 21 |
| [#23](https://github.com/marcbrooker/lease-client/issues/23) | [`issue-23`](issue-23/) | B | `MC_hunt_s4_retry_budget.cfg` | `TokensSpentOnlyByRetries` | 4 |
| [#24](https://github.com/marcbrooker/lease-client/issues/24) | [`issue-24`](issue-24/) | D | `MC_hunt_s1_wait_lost.cfg` | `WaitLostNeverHeld` | 12 |
| [#27](https://github.com/marcbrooker/lease-client/issues/27) | [`issue-27`](issue-27/) | C | `MC_hunt_s2_stale_fail.cfg` | `HoldOffDatedFromFailure` | 10 |
| [#32](https://github.com/marcbrooker/lease-client/issues/32) | [`issue-32`](issue-32/) | E | `MC_hunt_s1_addr_fallback.cfg` | `LeaseSurvivesWhileStoreAnswers` | 42 |
| [#33](https://github.com/marcbrooker/lease-client/issues/33) | [`issue-33`](issue-33/) | E | `MC_hunt_s1_connect_bound.cfg` | `ConnectAttemptBounded` | 21 |
| [#34](https://github.com/marcbrooker/lease-client/issues/34) | [`issue-34`](issue-34/) | F | `MC_hunt_s2_fork.cfg` | `FencedDefiniteHonest` | 17 |
| [#36](https://github.com/marcbrooker/lease-client/issues/36) | [`issue-36`](issue-36/) | F | `MC_hunt_s2_fenced.cfg` | `LogicalFencedAtMostOnce` | 18 |

The trace lengths are what the command above gives, with one TLC worker. The outputs included for `issue-09`, `issue-14` and `issue-23` come from runs with four workers and show a trace one state longer.
