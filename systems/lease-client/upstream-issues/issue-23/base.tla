-------------------------------- MODULE base --------------------------------
(***************************************************************************)
(* lease-client at 08ebed8: the async driver as its caller sees it.        *)
(*                                                                         *)
(* Category B (concurrent / runtime: async cancellation and task           *)
(* lifecycle), as recorded in modeling-brief.md section 1.                 *)
(*                                                                         *)
(* What is modelled                                                        *)
(*  - The sans-IO core `lock_core::step` (crates/lock-core/src/lib.rs),    *)
(*    transcribed as the pure operator CoreStep.  It is proved in Lean and *)
(*    is used here as the driver calls it, not re-verified.                *)
(*  - The driver (crates/lock-client/src/client.rs):                       *)
(*      * the `acquire` future, run inline on the caller's task, one       *)
(*        action per stretch of code between two await points;            *)
(*        the caller may leave it unpolled or drop it at any await;        *)
(*      * the `Lease` handle (claim, Shared.state, status watch, release   *)
(*        mpsc + oneshot reply) and the release / wait_lost futures;       *)
(*      * one renewal task (`holder_task`) per Lease.  Every poll of the   *)
(*        task starts with TaskWake and ends with TaskYield, so the window *)
(*        in which `JoinHandle::abort` has been called but the task is     *)
(*        still running its poll (client.rs:1026-1030) is explicit;        *)
(*      * the retry budget shared by every session of the client;          *)
(*      * `LockClient::read`.                                              *)
(*  - The store (store.rs, docs/spec.md 1.3) as environment: a request is  *)
(*    sent, linearized and answered in separate steps; a write whose       *)
(*    answer was Unknown or timed out may land later.                      *)
(*  - One rival client per key following the proved waiter rule.           *)
(*  - Time in whole milliseconds, one clock (rho = 0, delta = 0): the raw   *)
(*    lease clock and tokio's timer clock coincide; a timer fires at or    *)
(*    after its deadline, whenever its future is next polled.              *)
(*                                                                         *)
(* Source references: client.rs = crates/lock-client/src/client.rs,       *)
(* store.rs = crates/lock-client/src/store.rs, core = crates/lock-core/    *)
(* src/lib.rs, README = README.md, spec = docs/spec.md.                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Sessions,           \* session slots: one `acquire` call each; an Acquired one becomes a Lease
    Keys,               \* lock keys
    NoKey,              \* model value: no key
    Monitor,            \* model value: owner of the request of the caller's LockClient::read
    Me,                 \* this client's owner id (client.rs:681-699)
    RivalId,            \* the rival client's owner id (different from Me: A9)
    LeaseMs,            \* core cfg.lease (client.rs:195-200; core 39-48)
    HoldMs,             \* core cfg.hold = hold_window(lease, pause, ppm) (core 826-844)
    PollMs,             \* core cfg.poll = heartbeat_period in ms (core 854-863)
    RpcMs,              \* Config::rpc_timeout in ms (client.rs:58-60)
    BackoffMs,          \* Config::retry_backoff in ms (client.rs:61-67, 536)
    BucketCap,          \* RetryBudget::CAPACITY in tenths of a token (client.rs:452: 10.0 = 100)
    StreakCap,          \* largest failure streak the model keeps (abstraction, see BudgetNote)
    AcquireWaits,       \* the `wait` values (ms) the caller may pass to acquire (client.rs:782)
    MultiThreadRuntime, \* TRUE: renewal tasks and the caller run on different worker threads
    MaxTime,            \* time bound of the model (ms)
    MaxVersion,         \* state bound on record versions (StateBound)
    U64Max              \* stands for u64::MAX; larger than every reachable version

Max(a, b) == IF a >= b THEN a ELSE b
Min(a, b) == IF a <= b THEN a ELSE b

RECURSIVE Pow2(_)
Pow2(n) == IF n = 0 THEN 1 ELSE 2 * Pow2(n - 1)

(* Configuration rules the driver enforces (client.rs:132-204):            *)
(*  - the hold window is below the lease (holdSafe_lt_lease); for rho = 0  *)
(*    and delta = 0 it is hold_window(L, 0, 0) = L - 2 (core 826-844), the *)
(*    value the MC cfgs use; traces may use a real config's hold window;   *)
(*  - heartbeat_period, rpc_timeout, retry_backoff >= 1 ms (139-159);      *)
(*  - heartbeat_fits: max(period, rpc) + rpc < hold (178-190, core 879-893;*)
(*    with rho > 0 the real rule is stricter, so this one holds too).      *)
ASSUME LeaseMs >= 2 /\ HoldMs \in Nat /\ HoldMs < LeaseMs
ASSUME PollMs >= 1 /\ RpcMs >= 1 /\ BackoffMs >= 1
ASSUME Max(PollMs, RpcMs) + RpcMs < HoldMs
ASSUME Me # RivalId /\ Me # 0 /\ RivalId # 0
ASSUME BucketCap >= 0 /\ StreakCap >= 1
\* The streak bound loses nothing: delays saturate at the cap below it.
ASSUME BackoffMs * Pow2(StreakCap - 1) >= Max(BackoffMs, PollMs)
ASSUME AcquireWaits \subseteq Nat /\ MaxTime \in Nat /\ U64Max \in Nat
ASSUME MaxVersion \in Nat /\ MaxVersion + 2 < U64Max

-----------------------------------------------------------------------------
(***************************************************************************)
(* Values of the core (core 31-199).                                        *)
(* Option<u64> versions use 0 for None: real versions start at 1          *)
(* (next_version(None) = Some(1), core 274-285).                            *)
(***************************************************************************)

\* Record (core 51-59), with `present` standing for Option<Record>.
NoRec == [present |-> FALSE, owner |-> 0, fence |-> 0, version |-> 0,
          released |-> FALSE, writer |-> 0]
MkRec(o, f, v, rel, w) == [present |-> TRUE, owner |-> o, fence |-> f,
                           version |-> v, released |-> rel, writer |-> w]
VerOf(r) == IF r.present THEN r.version ELSE 0

\* Sent (core 62-68) and Option<Sent>.
NoSent == [some |-> FALSE, nonce |-> 0, at |-> 0]
MkSent(n, t) == [some |-> TRUE, nonce |-> n, at |-> t]

\* Observation (core 71-79) and Option<Observation>.
NoObs == [some |-> FALSE, version |-> 0, released |-> FALSE, at |-> 0]

\* State (core 81-146): one record shape, unused fields at their defaults.
StIdle == [kind |-> "Idle", deadline |-> 0, prev |-> NoObs, obs |-> NoObs,
           pending |-> NoSent, cur |-> NoSent, fence |-> 0, version |-> 0,
           leaseStart |-> 0, release |-> FALSE]
StReading(d, prev, p) ==
    [StIdle EXCEPT !.kind = "Reading", !.deadline = d, !.prev = prev, !.pending = p]
StWaiting(d, obs, p) ==
    [StIdle EXCEPT !.kind = "Waiting", !.deadline = d, !.obs = obs, !.pending = p]
StWriting(d, f, cur, p) ==
    [StIdle EXCEPT !.kind = "Writing", !.deadline = d, !.fence = f, !.cur = cur, !.pending = p]
StResolving(d, f, cur, p) ==
    [StIdle EXCEPT !.kind = "Resolving", !.deadline = d, !.fence = f, !.cur = cur, !.pending = p]
StHolding(f, v, ls, p) ==
    [StIdle EXCEPT !.kind = "Holding", !.fence = f, !.version = v, !.leaseStart = ls, !.pending = p]
StRenewing(f, v, ls, cur, p, rel) ==
    [StIdle EXCEPT !.kind = "Renewing", !.fence = f, !.version = v, !.leaseStart = ls,
                   !.cur = cur, !.pending = p, !.release = rel]
StRenewResolving(f, v, ls, cur, p, rel) ==
    [StIdle EXCEPT !.kind = "RenewResolving", !.fence = f, !.version = v, !.leaseStart = ls,
                   !.cur = cur, !.pending = p, !.release = rel]
StReleasing == [StIdle EXCEPT !.kind = "Releasing"]

StateKinds == {"Idle", "Reading", "Waiting", "Writing", "Resolving", "Holding",
               "Renewing", "RenewResolving", "Releasing"}

\* Event (core 148-171).
NoEv == [kind |-> "Acquire", deadline |-> 0, record |-> NoRec]
EvAcquire(d) == [NoEv EXCEPT !.deadline = d]
EvReadDone(r) == [NoEv EXCEPT !.kind = "ReadDone", !.record = r]
EvReadFailed == [NoEv EXCEPT !.kind = "ReadFailed"]
EvCasOk == [NoEv EXCEPT !.kind = "CasOk"]
EvCasConflict(r) == [NoEv EXCEPT !.kind = "CasConflict", !.record = r]
EvCasUnknown == [NoEv EXCEPT !.kind = "CasUnknown"]
EvWake == [NoEv EXCEPT !.kind = "Wake"]
EvRenew == [NoEv EXCEPT !.kind = "Renew"]
EvRelease == [NoEv EXCEPT !.kind = "Release"]

\* Command (core 173-199).
NoCmd == [kind |-> "Nothing", expect |-> 0, new |-> NoRec, t |-> 0, fence |-> 0]
CmdNothing == NoCmd
CmdRead == [NoCmd EXCEPT !.kind = "Read"]
CmdCas(e, n) == [NoCmd EXCEPT !.kind = "Cas", !.expect = e, !.new = n]
CmdSleepUntil(t) == [NoCmd EXCEPT !.kind = "SleepUntil", !.t = t]
CmdAcquired(f) == [NoCmd EXCEPT !.kind = "Acquired", !.fence = f]
CmdNotAcquired == [NoCmd EXCEPT !.kind = "NotAcquired"]
CmdLost == [NoCmd EXCEPT !.kind = "Lost"]
CmdReleased == [NoCmd EXCEPT !.kind = "Released"]
CmdNotReleased == [NoCmd EXCEPT !.kind = "NotReleased"]
CmdExpired == [NoCmd EXCEPT !.kind = "Expired"]

\* The pair (State, Command) a step returns.
Res(st, c) == [st |-> st, cmd |-> c]

-----------------------------------------------------------------------------
(***************************************************************************)
(* The core, transcribed from crates/lock-core/src/lib.rs.  `me` is Me,    *)
(* `cfg` is (LeaseMs, HoldMs, PollMs).                                      *)
(***************************************************************************)

\* core 202-204 written_by: the record names this client and was written by s.
WrittenBy(r, snt) == r.owner = Me /\ ~r.released /\ r.writer = snt.nonce

\* core 208-222 own_write: cur first (209-211), then pending (212-221).
OwnWrite(r, cur, pending) ==
    IF WrittenBy(r, cur) THEN [some |-> TRUE, at |-> cur.at]
    ELSE IF pending.some /\ WrittenBy(r, pending) THEN [some |-> TRUE, at |-> pending.at]
    ELSE [some |-> FALSE, at |-> 0]

\* core 227-238 landed: only the pending write.
Landed(r, pending) ==
    IF pending.some /\ WrittenBy(r, pending) THEN [some |-> TRUE, at |-> pending.at]
    ELSE [some |-> FALSE, at |-> 0]

\* core 250-271 observe; same_version (242-248) is equality with 0 = None.
Observe(r, prev, now0) ==
    LET version  == IF r.present THEN r.version ELSE 0          \* 251-254
        released == IF r.present THEN r.released ELSE TRUE      \* 253: absent counts as released
        at       == IF prev.some /\ prev.version = version     \* 256-265: keep the timer only
                    THEN prev.at ELSE now0                       \*   if the version is unchanged
    IN [some |-> TRUE, version |-> version, released |-> released, at |-> at]

\* core 289-291 may_write.
MayWrite(obs, now0) ==
    obs.released \/ (now0 >= obs.at /\ now0 - obs.at >= LeaseMs)

\* core 299-312 wake_at.
WakeAt(obs, deadline, now0) ==
    LET leaseEnd == IF obs.at <= deadline /\ deadline - obs.at >= LeaseMs   \* 302-306
                    THEN obs.at + LeaseMs ELSE deadline
    IN IF now0 <= leaseEnd /\ leaseEnd - now0 > PollMs                    \* 307-311
       THEN now0 + PollMs ELSE leaseEnd

\* core 315-364 decide.
Decide(deadline, obs, pending, now0, nonce) ==
    IF now0 > deadline THEN Res(StIdle, CmdNotAcquired)                  \* 324-326
    ELSE IF MayWrite(obs, now0)                                          \* 327
         THEN IF obs.version < U64Max                                    \* next_version Some(v), 328-329
              THEN LET v   == obs.version + 1
                       new == MkRec(Me, v, v, FALSE, nonce)              \* 330-336
                       cur == MkSent(nonce, now0)                         \* 337
                   IN Res(StWriting(deadline, v, cur, pending),          \* 338-349
                          CmdCas(obs.version, new))
              ELSE Res(StIdle, CmdNotAcquired)                           \* 351
         ELSE Res(StWaiting(deadline, obs, pending),                     \* 353-363
                  CmdSleepUntil(WakeAt(obs, deadline, now0)))

\* core 366-376 hold.
Hold(r, at) == Res(StHolding(r.fence, r.version, at, NoSent), CmdAcquired(r.fence))

\* core 380-386 bump.
Bump(v) == IF v < U64Max THEN v + 1 ELSE v

\* core 390-398 session_write.
SessionWrite(fence, version, released, nonce) == MkRec(Me, fence, version, released, nonce)

\* core 402-429 release_held.
ReleaseHeld(fence, version, ls, pending, nonce) ==
    IF version < U64Max
    THEN Res(StReleasing, CmdCas(version, SessionWrite(fence, version + 1, TRUE, nonce)))  \* 410-417
    ELSE Res(StHolding(fence, version, ls, pending), CmdNothing)                           \* 418-428

\* core 433-455 held.
Held(fence, version, ls, pending, release, nonce) ==
    IF release THEN ReleaseHeld(fence, version, ls, pending, nonce)                         \* 442-443
    ELSE Res(StHolding(fence, version, ls, pending), CmdNothing)                           \* 444-454

\* core 459-465 abandon.
Abandon(release) ==
    IF release THEN Res(StIdle, CmdNotReleased) ELSE Res(StIdle, CmdExpired)

\* core 918-925 lease_start; 931-938 fence; 910-915 is_valid.
HolderKinds == {"Holding", "Renewing", "RenewResolving"}
LeaseStartOf(st) ==
    IF st.kind \in HolderKinds THEN [some |-> TRUE, at |-> st.leaseStart]
    ELSE [some |-> FALSE, at |-> 0]
FenceOf(st) ==
    IF st.kind \in HolderKinds THEN [some |-> TRUE, fence |-> st.fence]
    ELSE [some |-> FALSE, fence |-> 0]
IsValid(st, now0) ==
    LET ls == LeaseStartOf(st) IN
    ls.some /\ now0 >= ls.at /\ now0 - ls.at <= HoldMs

\* core 657-675 read.
CoreRead(deadline, prev, pending, now0) ==
    IF now0 > deadline THEN Res(StIdle, CmdNotAcquired)
    ELSE Res(StReading(deadline, prev, pending), CmdRead)

\* core 468-654 step_holder.
StepHolder(s, ev, now0, nonce) ==
    CASE s.kind = "Holding" ->                                            \* 477-506
            CASE ev.kind = "Renew" ->                                     \* 483-503
                    IF s.version < U64Max
                    THEN Res(StRenewing(s.fence, s.version, s.leaseStart,
                                        MkSent(nonce, now0), s.pending, FALSE),
                             CmdCas(s.version, SessionWrite(s.fence, s.version + 1, FALSE, nonce)))
                    ELSE Res(s, CmdNothing)
              [] ev.kind = "Release" ->                                   \* 504
                    ReleaseHeld(s.fence, s.version, s.leaseStart, s.pending, nonce)
              [] OTHER -> Res(s, CmdNothing)                              \* 505
      [] s.kind = "Renewing" ->                                           \* 507-583
            CASE ev.kind = "CasOk" ->                                     \* 515
                    Held(s.fence, Bump(s.version), s.cur.at, s.pending, s.release, nonce)
              [] ev.kind = "CasConflict" ->                               \* 516-550
                    IF ev.record.present
                    THEN IF ev.record.fence = s.fence                        \* 518
                         THEN LET ow == OwnWrite(ev.record, s.cur, s.pending) IN
                              IF ow.some                                  \* 520-521: own heartbeat landed
                              THEN Held(s.fence, ev.record.version, ow.at, NoSent, s.release, nonce)
                              ELSE IF ev.record.owner = Me /\ ~ev.record.released   \* 523-539: untracked own write
                                   THEN Held(s.fence, ev.record.version, s.leaseStart, s.pending,
                                             s.release, nonce)
                                   ELSE Res(StIdle, CmdLost)              \* 540-542
                         ELSE Res(StIdle, CmdLost)                        \* 545-547
                    ELSE Res(StIdle, CmdLost)                             \* 549
              [] ev.kind = "CasUnknown" ->                                \* 551-569
                    IF ~IsValid(s, now0) THEN Abandon(s.release)          \* 552-555
                    ELSE Res(StRenewResolving(s.fence, s.version, s.leaseStart, s.cur,
                                              s.pending, s.release), CmdRead)
              [] ev.kind = "Release" ->                                   \* 571-581: remember it
                    Res(StRenewing(s.fence, s.version, s.leaseStart, s.cur, s.pending, TRUE),
                        CmdNothing)
              [] OTHER -> Res(s, CmdNothing)                              \* 582
      [] s.kind = "RenewResolving" ->                                     \* 584-645
            CASE ev.kind = "ReadDone" ->                                  \* 592-623
                    IF ev.record.present
                    THEN IF ev.record.owner = Me /\ ev.record.fence = s.fence /\ ~ev.record.released  \* 594
                         THEN IF ev.record.version = s.version               \* 595-597: not landed yet
                              THEN Held(s.fence, s.version, s.leaseStart, s.cur, s.release, nonce)
                              ELSE LET ow == OwnWrite(ev.record, s.cur, s.pending) IN
                                   IF ow.some                             \* 599-602
                                   THEN Held(s.fence, ev.record.version, ow.at, NoSent, s.release, nonce)
                                   ELSE Held(s.fence, ev.record.version, s.leaseStart, s.pending,  \* 607-615
                                             s.release, nonce)
                         ELSE Res(StIdle, CmdLost)                        \* 618-620
                    ELSE Res(StIdle, CmdLost)                             \* 622
              [] ev.kind = "ReadFailed" ->                                \* 624-632
                    IF ~IsValid(s, now0) THEN Abandon(s.release) ELSE Res(s, CmdRead)
              [] ev.kind = "Release" ->                                   \* 633-643
                    Res(StRenewResolving(s.fence, s.version, s.leaseStart, s.cur, s.pending, TRUE),
                        CmdNothing)
              [] OTHER -> Res(s, CmdNothing)                              \* 644
      [] s.kind = "Releasing" ->                                          \* 646-651: any outcome
            IF ev.kind \in {"CasOk", "CasConflict", "CasUnknown"}
            THEN Res(StIdle, CmdReleased) ELSE Res(s, CmdNothing)
      [] OTHER -> Res(s, CmdNothing)                                      \* 652

\* core 679-810 step(cfg, me, s, ev, now, nonce).
CoreStep(s, ev, now0, nonce) ==
    CASE s.kind = "Idle" ->                                               \* 688-691
            IF ev.kind = "Acquire" THEN CoreRead(ev.deadline, NoObs, NoSent, now0)
            ELSE Res(s, CmdNothing)
      [] s.kind = "Reading" ->                                            \* 692-714
            CASE ev.kind = "ReadDone" ->
                    IF ev.record.present
                    THEN LET ld == Landed(ev.record, s.pending) IN           \* 698-706
                         IF ld.some THEN Hold(ev.record, ld.at)
                         ELSE Decide(s.deadline, Observe(ev.record, s.prev, now0), s.pending, now0, nonce)
                    ELSE Decide(s.deadline, Observe(ev.record, s.prev, now0), s.pending, now0, nonce) \* 707-710
              [] ev.kind = "ReadFailed" -> CoreRead(s.deadline, s.prev, s.pending, now0)         \* 712
              [] OTHER -> Res(s, CmdNothing)
      [] s.kind = "Waiting" ->                                            \* 715-729
            IF ev.kind = "Wake"
            THEN IF MayWrite(s.obs, now0) \/ now0 > s.deadline            \* 721-722
                 THEN Decide(s.deadline, s.obs, s.pending, now0, nonce)
                 ELSE CoreRead(s.deadline, s.obs, s.pending, now0)        \* 724-725: poll
            ELSE Res(s, CmdNothing)
      [] s.kind = "Writing" ->                                            \* 730-774
            CASE ev.kind = "CasOk" ->                                     \* 736-744
                    Res(StHolding(s.fence, s.fence, s.cur.at, NoSent), CmdAcquired(s.fence))
              [] ev.kind = "CasConflict" ->                               \* 745-757
                    IF ev.record.present
                    THEN LET ow == OwnWrite(ev.record, s.cur, s.pending) IN
                         IF ow.some THEN Hold(ev.record, ow.at)
                         ELSE Decide(s.deadline, Observe(ev.record, NoObs, now0), s.pending, now0, nonce)
                    ELSE Decide(s.deadline, Observe(NoRec, NoObs, now0), s.pending, now0, nonce)
              [] ev.kind = "CasUnknown" ->                                \* 758-772
                    IF now0 > s.deadline THEN Res(StIdle, CmdNotAcquired)
                    ELSE Res(StResolving(s.deadline, s.fence, s.cur, s.pending), CmdRead)
              [] OTHER -> Res(s, CmdNothing)
      [] s.kind = "Resolving" ->                                          \* 775-804
            CASE ev.kind = "ReadDone" ->                                  \* 781-795
                    IF ev.record.present
                    THEN LET ow == OwnWrite(ev.record, s.cur, s.pending) IN
                         IF ow.some THEN Hold(ev.record, ow.at)
                         \* 785-788: not (yet) ours; cur becomes the pending write
                         ELSE Decide(s.deadline, Observe(ev.record, NoObs, now0), s.cur, now0, nonce)
                    ELSE Decide(s.deadline, Observe(NoRec, NoObs, now0), s.cur, now0, nonce)
              [] ev.kind = "ReadFailed" ->                                \* 796-802
                    IF now0 > s.deadline THEN Res(StIdle, CmdNotAcquired) ELSE Res(s, CmdRead)
              [] OTHER -> Res(s, CmdNothing)
      [] s.kind \in {"Holding", "Renewing", "RenewResolving", "Releasing"} ->  \* 805-808
            StepHolder(s, ev, now0, nonce)

-----------------------------------------------------------------------------
(***************************************************************************)
(* Driver helpers (client.rs).                                              *)
(***************************************************************************)

\* client.rs:636-647 give_up_at: the last local time the core still issues a request.
GiveUpAt(st) ==
    IF st.kind \in {"Reading", "Waiting", "Writing", "Resolving"}
    THEN [some |-> TRUE, at |-> st.deadline]
    ELSE IF st.kind \in {"Renewing", "RenewResolving"}
         THEN [some |-> TRUE, at |-> st.leaseStart + HoldMs]
         ELSE [some |-> FALSE, at |-> 0]

\* client.rs:1036-1038 heartbeat_out.
HeartbeatOut(st) == st.kind \in {"Renewing", "RenewResolving"}

\* client.rs:455-462 RetryBudget::note.  Tokens are counted in tenths
\* (REFILL = 0.1, client.rs:453).  The f64 sum of ten 0.1s is just below
\* 1.0, so the real bucket needs an eleventh refill from empty; the model
\* counts ten.  That differs only after ten refills from below one token.
\* The streak saturates at StreakCap: by the ASSUME above the delay has
\* reached its cap by then, and the jitter salt is nondeterministic here.
BudgetNote(bud, ok) ==
    IF ok THEN [tokens |-> Min(bud.tokens + 1, BucketCap), streak |-> 0]   \* 456-458
    ELSE [bud EXCEPT !.streak = Min(@ + 1, StreakCap)]                     \* 459-461

\* client.rs:467-474 RetryBudget::delay(base, cap): takes a token if it can.
BudgetDelay(bud, base, cap) ==
    IF bud.tokens < 10                                                     \* 468-470
    THEN [delay |-> cap, bud |-> bud, took |-> FALSE]
    ELSE [delay |-> Min(base * Pow2(Min(Max(bud.streak - 1, 0), 32)), cap),  \* 471-473
          bud |-> [bud EXCEPT !.tokens = @ - 10], took |-> TRUE]

\* client.rs:537 cap = max(base, poll).
BackoffCap == Max(BackoffMs, PollMs)

\* client.rs:545 equal jitter: delay/2 + spread(delay - delay/2), at least 1.
\* spread (514-524) is a hash; the model lets it take any value in range.
JitterChoices(delay) == {Max(j, 1) : j \in (delay \div 2) .. delay}

-----------------------------------------------------------------------------
(***************************************************************************)
(* State.                                                                   *)
(***************************************************************************)
VARIABLES
    now,       \* local time in ms (Clock::now, client.rs:325-328)
    rec,       \* [Keys -> record]: the store (store.rs:77-128)
    rival,     \* [Keys -> rival client state]
    reqs,      \* [Slots -> request]: the request each driver future is awaiting
    orphans,   \* writes abandoned by the driver that may still land (spec 1.3 Unknown)
    active,    \* keys claimed in this LockClient (client.rs:649-663)
    budget,    \* the client's RetryBudget (client.rs:393-394, 434-475), tokens in tenths
    acq,       \* [Sessions -> acquire future] (client.rs:782-810)
    lease,     \* [Sessions -> Lease value: handle, Shared, status, release channel]
    task,      \* [Sessions -> renewal task] (client.rs:1043-1169)
    relf,      \* [Sessions -> release() future] (client.rs:988-1012)
    rdf,       \* the caller's LockClient::read future (client.rs:812-823)
    hist       \* values handed back to the caller, and ghost flags, for the invariants

vars == <<now, rec, rival, reqs, orphans, active, budget,
          acq, lease, task, relf, rdf, hist>>

\* Request slots: each future awaits at most one request at a time.
AcqSlot(s)  == <<s, "acq">>
TaskSlot(s) == <<s, "task">>
RdSlot      == <<Monitor, "rd">>
Slots == (Sessions \X {"acq", "task"}) \cup {RdSlot}

\* A request (spec 1.3).  lin: "no" not yet linearized, "done" linearized,
\* "dead" never will be.  linOk: a CAS that applied.  linRec: the record a
\* read saw, or the record a CAS conflicted with.  ans: the answer that has
\* reached the client and waits to be taken ("none": no answer yet).
\* coreAt: the send time the core recorded for this write (Sent.at).
NoReq == [kind |-> "none", key |-> NoKey, expect |-> 0, new |-> NoRec,
          coreAt |-> 0, sentAt |-> 0, lin |-> "no", linOk |-> FALSE,
          linRec |-> NoRec, ans |-> "none", ansAt |-> 0]
NewReq(kind, k, expect, new, coreAt) ==
    [NoReq EXCEPT !.kind = kind, !.key = k, !.expect = expect, !.new = new,
                  !.coreAt = coreAt, !.sentAt = now]

\* client.rs:354-358 Clock::sleep_until(t): sleeps max(t - now, 1) ms.
SleepWake(t) == IF t > now THEN t ELSE now + 1

\* Nonces (client.rs:483-486, 239-243): a fresh random value per step,
\* used only if the step sends a write.  A9 makes it unique, and only its
\* difference from the nonces still referenced matters (the core compares a
\* record's writer only with the writes it tracks, core 202-238), so the
\* model takes the smallest value referenced nowhere.  Trace.tla overrides
\* it with the nonce the trace records.
SentNonces(st) == {x.nonce : x \in {y \in {st.cur, st.pending} : y.some}}
UsedNonces ==
    {rec[k].writer : k \in Keys}
    \cup {reqs[sl].new.writer : sl \in Slots} \cup {reqs[sl].linRec.writer : sl \in Slots}
    \cup {o.new.writer : o \in orphans}
    \cup UNION {SentNonces(acq[s].core) \cup SentNonces(lease[s].shared) : s \in Sessions}
FreshNonce == CHOOSE n \in 1..(Cardinality(UsedNonces) + 1) : n \notin UsedNonces

\* A write the driver stopped waiting for that the store has not linearized
\* may still land (spec 1.1, 1.3; client.rs:594, 773-778) while the record
\* is still at the version it expects.  Versions only grow and records are
\* never deleted (A7), so once the record has moved on the write can never
\* land: the model forgets it then (LiveOrphans), and a write that never
\* lands is one that stays until then.
LiveOrphans(r, orph) == {o \in orph : VerOf(r[o.key]) = o.expect}
Abandon_(q, orph) ==
    IF q.kind = "cas" /\ q.lin = "no" /\ VerOf(rec[q.key]) = q.expect
    THEN orph \cup {[key |-> q.key, expect |-> q.expect, new |-> q.new]}
    ELSE orph

\* tokio::time::timeout(rpc_timeout, fut) (client.rs:566, 585, 815) polls the
\* inner future first: a buffered answer is taken however late; the timer
\* counts only when no answer is there.
Answered(q) == q.ans # "none"
TimedOut(q) == q.ans = "none" /\ now >= q.sentAt + RpcMs

AcqPcs     == {"Idle", "ReadOut", "Backoff", "CasOut", "Sleeping", "Done", "Dropped"}
AcqWaiting == {"ReadOut", "Backoff", "CasOut", "Sleeping"}
TaskSts    == {"None", "Spawned", "Outer", "ReqOut", "Backoff", "Done", "Dead"}
AliveSt    == {"Spawned", "Outer", "ReqOut", "Backoff"}
Statuses   == {"Held", "Lost", "Failed", "Expired", "Released"}
RelKinds   == {"none", "ok", "err-notreleased", "err-store", "err-internal"}

\* What acquire handed back, with the verdicts the invariants need, taken
\* at the moment it returned (only verdicts are kept, not times).
NoAcqRet == [kind |-> "none", named |-> FALSE, valid |-> FALSE, inTime |-> TRUE,
             afterDl |-> FALSE]

\* A finished acquire future keeps nothing (its locals are gone).
AcqFinished(pc) == [pc |-> pc, key |-> NoKey, core |-> StIdle, until |-> 0,
                    deadline |-> 0, gap |-> FALSE]

Init ==
    /\ now = 0
    /\ rec = [k \in Keys |-> NoRec]
    /\ rival = [k \in Keys |-> [obs |-> NoObs, holds |-> FALSE, ls |-> 0, ver |-> 0]]
    /\ reqs = [sl \in Slots |-> NoReq]
    /\ orphans = {}
    /\ active = {}
    /\ budget = [tokens |-> BucketCap, streak |-> 0]                     \* client.rs:442-449
    /\ acq = [s \in Sessions |-> [pc |-> "Idle", key |-> NoKey, core |-> StIdle,
                                  until |-> 0, deadline |-> 0, gap |-> FALSE]]
    /\ lease = [s \in Sessions |-> [exists |-> FALSE, owned |-> FALSE, key |-> NoKey,
                                    fence |-> 0, shared |-> StIdle, status |-> "Held",
                                    terminal |-> "none", relQueued |-> FALSE,
                                    reply |-> "none"]]
    /\ task = [s \in Sessions |-> [st |-> "None", midPoll |-> FALSE, abortReq |-> FALSE,
                                   nextBeat |-> 0, until |-> 0, reply |-> FALSE,
                                   closed |-> FALSE, sentAfterDrop |-> FALSE,
                                   relWriteSent |-> FALSE, relAccepted |-> FALSE,
                                   renewAfterRel |-> FALSE]]
    /\ relf = [s \in Sessions |-> "none"]
    /\ rdf = [pc |-> "idle", key |-> NoKey]
    /\ hist = [acqRet |-> [s \in Sessions |-> NoAcqRet],
               relRet |-> [s \in Sessions |-> [kind |-> "none", writeSent |-> FALSE]],
               wlRet  |-> [s \in Sessions |-> "none"],
               fwRet  |-> [s \in Sessions |-> [done |-> FALSE, applied |-> FALSE, named |-> FALSE]],
               rdRet  |-> [kind |-> "none", cause |-> "none"],
               obsBeforeAnswer |-> FALSE,
               tokenNoRetry |-> FALSE,
               delayOverPeriod |-> FALSE]

-----------------------------------------------------------------------------
(***************************************************************************)
(* Derived predicates.                                                      *)
(***************************************************************************)

\* The record names session s (owner, fence) and is not released: what a
\* fenced write checks (store.rs:97-105, spec 3.5).
NamesSession(k, f) ==
    rec[k].present /\ rec[k].owner = Me /\ rec[k].fence = f /\ ~rec[k].released
Named(s) == NamesSession(lease[s].key, lease[s].fence)

\* The rival judges its lease valid (it starts at its write's send time).
RivalValid(k) == rival[k].holds /\ now >= rival[k].ls /\ now - rival[k].ls <= HoldMs

\* Lease::is_valid (client.rs:942-945): Shared.state and the local clock.
IsValidNow(s) == IsValid(lease[s].shared, now)
\* Lease::guard (client.rs:950-957).
GuardNow(s) == FenceOf(lease[s].shared)

\* The status watch's sender lives in the task future (client.rs:906, 1048).
SenderAlive(s) == task[s].st \in AliveSt
\* The release receiver lives in the task future too (client.rs:905, 1047).
RxAlive(s) == task[s].st \in AliveSt

\* Single-threaded runtime: one poll at a time on the one worker.
NoTaskMidPoll == \A t \in Sessions : ~task[t].midPoll
CallerMayRun == MultiThreadRuntime \/ NoTaskMidPoll
TaskMayRun(s) == MultiThreadRuntime \/ \A t \in Sessions \ {s} : ~task[t].midPoll

\* The awaited thing of the acquire future is ready (its waker has fired).
AcqReady(s) ==
    \/ acq[s].pc \in {"ReadOut", "CasOut"} /\ (Answered(reqs[AcqSlot(s)]) \/ TimedOut(reqs[AcqSlot(s)]))
    \/ acq[s].pc \in {"Backoff", "Sleeping"} /\ now >= acq[s].until

\* What a poll of the renewal task can act on.
PerformReady(s) ==
    \/ task[s].st = "ReqOut" /\ (Answered(reqs[TaskSlot(s)]) \/ TimedOut(reqs[TaskSlot(s)]))
    \/ task[s].st = "Backoff" /\ now >= task[s].until
\* client.rs:1108: the inner select's release branch is enabled.
InnerRecvEnabled(s) ==
    ~task[s].reply /\ ~task[s].closed /\ HeartbeatOut(lease[s].shared)
\* recv() is ready: a request is queued, or the Lease (the only sender) is gone.
RecvReady(s) == lease[s].relQueued \/ ~lease[s].exists
TaskReadyInPoll(s) ==
    \/ task[s].st = "Spawned"
    \/ task[s].st = "Outer" /\ (now >= task[s].nextBeat \/ RecvReady(s))
    \/ task[s].st \in {"ReqOut", "Backoff"} /\ (PerformReady(s) \/ (InnerRecvEnabled(s) /\ RecvReady(s)))

\* A task that can still put a request on the wire: alive, and either not
\* asked to stop or still inside the poll it was in when asked.
TaskCanSend(s) == task[s].st \in AliveSt /\ (~task[s].abortReq \/ task[s].midPoll)
\* A task that will keep renewing.
TaskRenewing(s) == task[s].st \in AliveSt /\ ~task[s].abortReq

-----------------------------------------------------------------------------
(***************************************************************************)
(* The acquire future (client.rs:782-810), polled by the caller's task.    *)
(* One action per stretch between await points; none is fair: the caller  *)
(* may leave the future unpolled for any time (guidance Q3).                *)
(***************************************************************************)

\* client.rs:612-628 drive, 795-809: step the core on ev, then perform the
\* command up to the next await, or return.  a0/bud0/orph0/h0 are acq[s],
\* budget, orphans and hist after the stretch's earlier statements.
AcqContinue(s, ev, a0, bud0, orph0, h0) ==
    LET r   == CoreStep(a0.core, ev, now, FreshNonce)                   \* Driver::step 482-493
        s2  == r.st
        c   == r.cmd
        sl  == AcqSlot(s)
        k   == a0.key
        a1  == [a0 EXCEPT !.core = s2]
        inTime == a0.gap \/ now <= a0.deadline + RpcMs                    \* P8 (spec 217-237)
    IN
    CASE c.kind = "Read" ->                                               \* perform 565-566: send
           /\ reqs' = [reqs EXCEPT ![sl] = NewReq("read", k, 0, NoRec, 0)]
           /\ acq' = [acq EXCEPT ![s] = [a1 EXCEPT !.pc = "ReadOut", !.until = 0]]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
           /\ UNCHANGED <<active, lease, task>>
      [] c.kind = "Cas" ->                                                \* perform 579-585: send
           /\ reqs' = [reqs EXCEPT ![sl] = NewReq("cas", k, c.expect, c.new, s2.cur.at)]
           /\ acq' = [acq EXCEPT ![s] = [a1 EXCEPT !.pc = "CasOut", !.until = 0]]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
           /\ UNCHANGED <<active, lease, task>>
      [] c.kind = "SleepUntil" ->                                         \* perform 602-605
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ acq' = [acq EXCEPT ![s] = [a1 EXCEPT !.pc = "Sleeping", !.until = SleepWake(c.t)]]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
           /\ UNCHANGED <<active, lease, task>>
      [] c.kind = "Acquired" ->
           \* 799-806 Ok(Some(Lease::start(..))): Lease::start (894-924) in the
           \* same stretch: Shared.state = s (895-904), channels (905-906), the
           \* renewal task spawned (907-913), the claim moved into the Lease (922).
           \* Nothing re-checks validity or the store (Scenario 1).
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
           /\ lease' = [lease EXCEPT ![s] = [exists |-> TRUE, owned |-> TRUE, key |-> k,
                                             fence |-> c.fence, shared |-> s2,
                                             status |-> "Held", terminal |-> "none",
                                             relQueued |-> FALSE, reply |-> "none"]]
           /\ task' = [task EXCEPT ![s] = [task[s] EXCEPT !.st = "Spawned", !.midPoll = FALSE,
                                           !.abortReq = FALSE, !.reply = FALSE, !.closed = FALSE]]
           /\ hist' = [h0 EXCEPT !.acqRet[s] =
                          [kind |-> "lease",
                           named |-> NamesSession(k, c.fence),             \* README:106
                           valid |-> IsValid(s2, now),
                           inTime |-> inTime, afterDl |-> now > a0.deadline]]
           /\ budget' = bud0 /\ orphans' = orph0
           /\ UNCHANGED <<active>>
      [] c.kind = "NotAcquired" ->                                        \* 807 Ok(None); claim dropped
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
           /\ active' = active \ {k}
           /\ hist' = [h0 EXCEPT !.acqRet[s] =
                          [NoAcqRet EXCEPT !.kind = "notacquired", !.inTime = inTime,
                                           !.afterDl = now > a0.deadline]]
           /\ budget' = bud0 /\ orphans' = orph0
           /\ UNCHANGED <<lease, task>>
      [] OTHER ->                                                         \* 808 Err(Internal)
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
           /\ active' = active \ {k}
           /\ hist' = [h0 EXCEPT !.acqRet[s] =
                          [NoAcqRet EXCEPT !.kind = "err-internal", !.inTime = inTime,
                                           !.afterDl = now > a0.deadline]]
           /\ budget' = bud0 /\ orphans' = orph0
           /\ UNCHANGED <<lease, task>>

\* The ghost check for the driver obligation "now is read after the response
\* arrives" (README:902-905): a step that consumes an answer runs at or
\* after the answer's arrival.
AfterAnswer(h, q) == [h EXCEPT !.obsBeforeAnswer = @ \/ now < q.ansAt]

\* client.rs:782-798, first poll: claim the key (783-792), compute the
\* deadline (793-794), step Idle on Acquire (797) and send the first read.
CallAcquire(s, k, w) ==
    /\ CallerMayRun
    /\ acq[s].pc = "Idle"
    /\ IF k \in active
       THEN \* 785-787: Err(KeyInUse), in the first poll.
            /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
            /\ hist' = [hist EXCEPT !.acqRet[s] = [NoAcqRet EXCEPT !.kind = "err-keyinuse"]]
            /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget,
                           lease, task, relf, rdf>>
       ELSE /\ active' = active \cup {k}                                  \* 785, 788-791
            /\ LET d  == now + w                                          \* 793-794
                   a0 == [acq[s] EXCEPT !.key = k, !.deadline = d, !.core = StIdle, !.gap = FALSE]
                   r  == CoreStep(StIdle, EvAcquire(d), now, FreshNonce)  \* core 688-691: Read
               IN /\ r.cmd.kind = "Read"
                  /\ acq' = [acq EXCEPT ![s] = [a0 EXCEPT !.pc = "ReadOut", !.core = r.st]]
                  /\ reqs' = [reqs EXCEPT ![AcqSlot(s)] = NewReq("read", k, 0, NoRec, 0)]
            /\ UNCHANGED <<now, rec, rival, orphans, budget, lease, task, relf, rdf, hist>>

\* perform Read, Ok(Ok(r)) (client.rs:567-570): note(true), ReadDone(r).
AcquireReadDone(s) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "ReadOut" /\ q.ans = "rec"
    /\ AcqContinue(s, EvReadDone(q.linRec), acq[s], BudgetNote(budget, TRUE), orphans,
                   AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* perform Read, Fatal (client.rs:571): Err(Store); `?` in acquire (798)
\* returns it; the claim is dropped.
AcquireReadFatal(s) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "ReadOut" /\ q.ans = "fatal"
    /\ reqs' = [reqs EXCEPT ![AcqSlot(s)] = NoReq]
    /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
    /\ active' = active \ {acq[s].key}
    /\ hist' = [hist EXCEPT !.acqRet[s] =
                   [NoAcqRet EXCEPT !.kind = "err-store",
                                    !.inTime = acq[s].gap \/ now <= acq[s].deadline + RpcMs,
                                    !.afterDl = now > acq[s].deadline]]
    /\ UNCHANGED <<now, rec, rival, orphans, budget, lease, task, relf, rdf>>

\* perform Read, Transient or timeout (client.rs:572-576): note(false), then
\* backoff (535-556): the token is taken first (538-541), then the deadline
\* test (546-552).  Past the deadline the backoff returns at once and the
\* core steps on ReadFailed in the same stretch; otherwise it sleeps.
\* via: "answer" (Transient) or "timeout".
AcquireReadFailed(s, via) ==
    LET q   == reqs[AcqSlot(s)]
        b1  == BudgetNote(budget, FALSE)
        dl  == BudgetDelay(b1, BackoffMs, BackoffCap)
        d   == GiveUpAt(acq[s].core)
        h1  == [hist EXCEPT !.delayOverPeriod = @ \/ dl.delay > PollMs]
    IN
    /\ CallerMayRun
    /\ acq[s].pc = "ReadOut"
    /\ IF via = "answer" THEN q.ans = "transient" ELSE TimedOut(q)
    /\ IF d.some /\ now > d.at
       THEN \* 549: return at once; the token is spent without a retry (D-8).
            AcqContinue(s, EvReadFailed, acq[s], dl.bud, orphans,
                        [h1 EXCEPT !.tokenNoRetry = @ \/ dl.took])
       ELSE \E b \in JitterChoices(dl.delay) :
              LET until == IF d.some THEN Min(now + b, d.at + 1) ELSE now + b   \* 548, 551
              IN /\ until > now                                           \* 553-555: sleep
                 /\ acq' = [acq EXCEPT ![s].pc = "Backoff", ![s].until = until]
                 /\ reqs' = [reqs EXCEPT ![AcqSlot(s)] = NoReq]
                 /\ budget' = dl.bud
                 \* waking at d + 1 (551) cannot lead to a retry either
                 /\ hist' = [h1 EXCEPT !.tokenNoRetry = @ \/ (dl.took /\ d.some /\ until > d.at)]
                 /\ UNCHANGED <<orphans, active, lease, task>>
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* The backoff sleep ended (client.rs:554 -> 575): ReadFailed.
AcquireBackoffDone(s) ==
    /\ CallerMayRun
    /\ acq[s].pc = "Backoff" /\ now >= acq[s].until
    /\ AcqContinue(s, EvReadFailed, acq[s], budget, orphans, hist)
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* perform Cas, Ok (client.rs:586-589): note(true), CasOk.
AcquireCasOk(s) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "CasOut" /\ q.ans = "ok"
    /\ AcqContinue(s, EvCasOk, acq[s], BudgetNote(budget, TRUE), orphans, AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* perform Cas, Conflict(r) (client.rs:590-593): note(true), CasConflict(r).
AcquireCasConflict(s) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "CasOut" /\ q.ans = "conflict"
    /\ AcqContinue(s, EvCasConflict(q.linRec), acq[s], BudgetNote(budget, TRUE), orphans,
                   AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* perform Cas, Unknown or timeout (client.rs:594-598): note(false),
\* CasUnknown.  The write may still land (orphan).
AcquireCasUnknown(s, via) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "CasOut"
    /\ IF via = "answer" THEN q.ans = "unknown" ELSE TimedOut(q)
    /\ AcqContinue(s, EvCasUnknown, acq[s], BudgetNote(budget, FALSE), Abandon_(q, orphans),
                   IF via = "answer" THEN AfterAnswer(hist, q) ELSE hist)
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* perform Cas, Fatal (client.rs:599): Err(Store), the write was not applied.
AcquireCasFatal(s) ==
    LET q == reqs[AcqSlot(s)] IN
    /\ CallerMayRun
    /\ acq[s].pc = "CasOut" /\ q.ans = "fatal"
    /\ reqs' = [reqs EXCEPT ![AcqSlot(s)] = NoReq]
    /\ acq' = [acq EXCEPT ![s] = AcqFinished("Done")]
    /\ active' = active \ {acq[s].key}
    /\ hist' = [hist EXCEPT !.acqRet[s] =
                   [NoAcqRet EXCEPT !.kind = "err-store",
                                    !.inTime = acq[s].gap \/ now <= acq[s].deadline + RpcMs,
                                    !.afterDl = now > acq[s].deadline]]
    /\ UNCHANGED <<now, rec, rival, orphans, budget, lease, task, relf, rdf>>

\* perform SleepUntil (client.rs:602-605): the sleep ended, Wake.
AcquireWake(s) ==
    /\ CallerMayRun
    /\ acq[s].pc = "Sleeping" /\ now >= acq[s].until
    /\ AcqContinue(s, EvWake, acq[s], budget, orphans, hist)
    /\ UNCHANGED <<now, rec, rival, relf, rdf>>

\* The caller drops the acquire future at an await (client.rs:773-778,
\* README:111-114): the Claim (a local of the future) is dropped, the key is
\* free at once; a write in flight may still land.
DropAcquire(s) ==
    /\ CallerMayRun
    /\ acq[s].pc \in AcqWaiting
    /\ acq' = [acq EXCEPT ![s] = AcqFinished("Dropped")]
    /\ active' = active \ {acq[s].key}
    /\ orphans' = Abandon_(reqs[AcqSlot(s)], orphans)
    /\ reqs' = [reqs EXCEPT ![AcqSlot(s)] = NoReq]
    /\ UNCHANGED <<now, rec, rival, budget, lease, task, relf, rdf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The Lease handle (client.rs:878-1030), used by the caller.               *)
(* is_valid(), guard() and status() are pure reads of Shared.state, the    *)
(* clock and the watch; the invariants evaluate them in every state.        *)
(***************************************************************************)

\* client.rs:996-1011: release() when the task had already stopped.
ReleaseFallback(s) ==
    CASE lease[s].status \in {"Lost", "Released"} -> "ok"                 \* 997
      [] lease[s].status = "Expired" -> "err-notreleased"                 \* 998-1000
      [] lease[s].status = "Failed" ->                                    \* 1001-1007: terminal.take()
            CASE lease[s].terminal = "notreleased" -> "err-notreleased"
              [] lease[s].terminal = "internal" -> "err-internal"
              [] OTHER -> "err-store"
      [] OTHER -> "err-internal"                                          \* 1008-1010: Held

\* The Lease value is dropped (client.rs:1026-1030): abort() the task, then
\* the fields drop: release_tx (closing the channel) and the Claim (freeing
\* the key at once, 659-663, 890).  abort only flags the task; it stops at
\* its next yield (TaskYield / TaskCancel).
DropLeaseValue(s) ==
    /\ lease' = [lease EXCEPT ![s].exists = FALSE, ![s].owned = FALSE]
    /\ active' = active \ {lease[s].key}
    /\ task' = [task EXCEPT ![s].abortReq = (task[s].st \in AliveSt) \/ task[s].abortReq]

\* drop(lease) by the caller, at any time (README:140-141).
DropLease(s) ==
    /\ CallerMayRun
    /\ lease[s].owned
    /\ DropLeaseValue(s)
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, budget, acq, relf, rdf, hist>>

\* release(self), first poll (client.rs:988-990): the Lease moves into the
\* future; send a oneshot sender over the mpsc channel (capacity 1, 905).
\* If the task's receiver is gone, report from the status (995-1011).
CallRelease(s) ==
    /\ CallerMayRun
    /\ lease[s].owned
    /\ IF RxAlive(s)
       THEN /\ lease' = [lease EXCEPT ![s].owned = FALSE, ![s].relQueued = TRUE]
            /\ relf' = [relf EXCEPT ![s] = "waiting"]
            /\ UNCHANGED <<active, task, hist>>
       ELSE /\ hist' = [hist EXCEPT !.relRet[s] = [kind |-> ReleaseFallback(s),
                                                   writeSent |-> task[s].relWriteSent]]
            /\ relf' = [relf EXCEPT ![s] = "done"]
            /\ DropLeaseValue(s)                                          \* self dropped on return
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, budget, acq, rdf>>

\* release() completes (client.rs:991-1011): the reply arrived, or its sender
\* was dropped (the task stopped holding it, or the channel holding it was
\* dropped with the task): fall back to the status.  self is dropped then.
ReleaseReturn(s) ==
    /\ CallerMayRun
    /\ relf[s] = "waiting"
    /\ lease[s].reply # "none" \/ task[s].st \in {"Done", "Dead"}
    /\ LET result == IF lease[s].reply # "none" THEN lease[s].reply ELSE ReleaseFallback(s)
       IN hist' = [hist EXCEPT !.relRet[s] = [kind |-> result, writeSent |-> task[s].relWriteSent]]
    /\ relf' = [relf EXCEPT ![s] = "done"]
    /\ DropLeaseValue(s)
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, budget, acq, rdf>>

\* The caller drops the release() future while it waits: the Lease inside
\* is dropped (README:204 "stop acting on the lock before calling release").
DropReleaseFuture(s) ==
    /\ CallerMayRun
    /\ relf[s] = "waiting"
    /\ relf' = [relf EXCEPT ![s] = "dropped"]
    /\ DropLeaseValue(s)
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, budget, acq, rdf, hist>>

\* wait_lost() returns (client.rs:964-971): when the status is not Held, or
\* changed() errs because the sender is gone; it returns the status then.
WaitLostReturn(s) ==
    /\ CallerMayRun
    /\ lease[s].owned
    /\ lease[s].status # "Held" \/ ~SenderAlive(s)
    /\ hist' = [hist EXCEPT !.wlRet[s] = lease[s].status]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget,
                   acq, lease, task, relf, rdf>>

\* A fenced write with lease.guard() (client.rs:950-957; MemStore::fenced,
\* store.rs:97-105): applied iff the record names (owner, fence) unreleased.
FencedWrite(s) ==
    /\ CallerMayRun
    /\ lease[s].owned
    /\ GuardNow(s).some
    /\ LET g == GuardNow(s) IN
       hist' = [hist EXCEPT !.fwRet[s] = [done |-> TRUE,
                                          applied |-> NamesSession(lease[s].key, g.fence),
                                          named |-> Named(s)]]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget,
                   acq, lease, task, relf, rdf>>

\* Pure reads of the handle, as trace events.  They change nothing; the
\* invariants already evaluate them in every state.  Used by Trace.tla.
LeaseIsValid(s, v) == CallerMayRun /\ lease[s].owned /\ IsValidNow(s) = v /\ UNCHANGED vars
LeaseGuard(s, some, f) ==
    /\ CallerMayRun /\ lease[s].owned
    /\ GuardNow(s).some = some /\ (some => GuardNow(s).fence = f)
    /\ UNCHANGED vars
LeaseStatusRead(s, st) == CallerMayRun /\ lease[s].owned /\ lease[s].status = st /\ UNCHANGED vars

-----------------------------------------------------------------------------
(***************************************************************************)
(* LockClient::read (client.rs:812-823).                                    *)
(***************************************************************************)

CallRead(k) ==
    /\ CallerMayRun
    /\ rdf.pc = "idle"
    /\ rdf' = [pc |-> "out", key |-> k]
    /\ reqs' = [reqs EXCEPT ![RdSlot] = NewReq("read", k, 0, NoRec, 0)]
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, lease, task, relf, hist>>

\* client.rs:815-822: Ok(Ok(r)) -> Ok(r); Fatal or Transient -> Err(Store)
\* (817); timeout -> Err(Store) (818-821).  No note(): read() does not touch
\* the retry budget.
ReadReturn(via) ==
    LET q == reqs[RdSlot] IN
    /\ CallerMayRun
    /\ rdf.pc = "out"
    /\ CASE via = "rec"       -> q.ans = "rec"
         [] via = "fatal"     -> q.ans = "fatal"
         [] via = "transient" -> q.ans = "transient"
         [] via = "timeout"   -> TimedOut(q)
    /\ hist' = [hist EXCEPT !.rdRet = [kind |-> IF via = "rec" THEN "ok" ELSE "err-store",
                                       cause |-> via]]
    /\ rdf' = [rdf EXCEPT !.pc = "idle"]
    /\ reqs' = [reqs EXCEPT ![RdSlot] = NoReq]
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, lease, task, relf>>

DropRead ==
    /\ CallerMayRun
    /\ rdf.pc = "out"
    /\ rdf' = [rdf EXCEPT !.pc = "idle"]
    /\ reqs' = [reqs EXCEPT ![RdSlot] = NoReq]
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, lease, task, relf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The renewal task (client.rs:1043-1169).                                  *)
(* A poll starts with TaskWake and ends with TaskYield (Pending) or with   *)
(* the task's return.  Between them the task runs every ready branch, in   *)
(* the order of its `biased` selects.  JoinHandle::abort (DropLease,       *)
(* client.rs:1028) and a runtime shutdown only flag the task; it is        *)
(* cancelled at its next yield (TaskCancel), never in the middle of a poll.*)
(***************************************************************************)

\* A task that has finished or was dropped keeps only its history flags and
\* whether it took a release request (its locals are gone).
TaskFinished(t0, st) == [t0 EXCEPT !.st = st, !.midPoll = FALSE, !.abortReq = FALSE,
                                   !.nextBeat = 0, !.until = 0, !.closed = FALSE]

\* client.rs:1133-1168: the session is over; publish and answer the release.
\* result: "Lost" | "Released" | "Expired" | "NotReleased" | "Internal" | "Store".
TaskEnd(s, result, t0, l1) ==
    LET replyVal == CASE result \in {"Lost", "Released"} -> "ok"          \* 1145-1147, 1151-1153
                      [] result = "NotReleased" -> "err-notreleased"      \* 1159-1162 fail(..)
                      [] result = "Internal"    -> "err-internal"         \* 1163-1166 fail(..)
                      [] result = "Store"       -> "err-store"            \* 1167 fail(e)
                      [] OTHER                  -> "none"                 \* 1155-1158: no reply
        status2  == CASE result = "Lost"     -> "Lost"                    \* 1144
                      [] result = "Released" -> "Released"                \* 1150
                      [] result = "Expired"  -> "Expired"                 \* 1157
                      [] OTHER               -> "Failed"                  \* 1136 in fail
        shared2  == IF result = "Lost" \/ result = "Released"
                    THEN l1.shared                                        \* the core already returned Idle
                    ELSE StIdle                                           \* 1135, 1156: shared.set(Idle)
        term2    == CASE result = "NotReleased" -> "notreleased"          \* 1137
                      [] result = "Internal"    -> "internal"
                      [] result = "Store"       -> "store"
                      [] OTHER                  -> l1.terminal
    IN /\ lease' = [lease EXCEPT ![s] = [l1 EXCEPT !.shared = shared2, !.status = status2,
                                         !.terminal = term2,
                                         !.reply = IF t0.reply /\ replyVal # "none"
                                                   THEN replyVal ELSE l1.reply]]
       \* the task returns: its future, with the status sender and the
       \* release receiver, is dropped.
       /\ task' = [task EXCEPT ![s] = TaskFinished(t0, "Done")]

\* client.rs:1097-1131: one turn of the inner loop on event ev: step the
\* core (1098), publish Shared.state (1100), start performing the command
\* (1101); a command that needs no I/O ends the turn in the same poll
\* (1122-1130).  t0/l0/bud0/orph0/h0: task[s], lease[s], budget, orphans,
\* hist after the earlier statements of the stretch.
TaskContinue(s, ev, t0, l0, bud0, orph0, h0) ==
    LET r   == CoreStep(l0.shared, ev, now, FreshNonce)                 \* Driver::step 482-493
        s2  == r.st
        c   == r.cmd
        sl  == TaskSlot(s)
        l1  == [l0 EXCEPT !.shared = s2]                                  \* shared.set(s) 1100
        drp == ~l0.exists                                                 \* the Lease was dropped
    IN
    CASE c.kind = "Read" ->                                               \* perform 565-566: send
           /\ reqs' = [reqs EXCEPT ![sl] = NewReq("read", l0.key, 0, NoRec, 0)]
           /\ task' = [task EXCEPT ![s] = [t0 EXCEPT !.st = "ReqOut", !.until = 0,
                                                      !.sentAfterDrop = @ \/ drp]]
           /\ lease' = [lease EXCEPT ![s] = l1]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
      [] c.kind = "Cas" ->                                                \* perform 579-585: send
           /\ reqs' = [reqs EXCEPT ![sl] = NewReq("cas", l0.key, c.expect, c.new,
                                                  IF s2.cur.some THEN s2.cur.at ELSE now)]
           /\ task' = [task EXCEPT ![s] =
                          [t0 EXCEPT !.st = "ReqOut", !.until = 0,
                                     !.sentAfterDrop = @ \/ drp,
                                     !.relWriteSent = @ \/ c.new.released,
                                     !.renewAfterRel = @ \/ (t0.relAccepted /\ ~c.new.released)]]
           /\ lease' = [lease EXCEPT ![s] = l1]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
      [] c.kind = "Nothing" /\ ~t0.reply ->
           \* 1127: back in Holding; the poll goes on to the outer select (1072).
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ task' = [task EXCEPT ![s] = [t0 EXCEPT !.st = "Outer", !.until = 0]]
           /\ lease' = [lease EXCEPT ![s] = l1]
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0
      [] OTHER ->                                                         \* 1128: break 'session Ok(cmd)
           /\ reqs' = [reqs EXCEPT ![sl] = NoReq]
           /\ TaskEnd(s, CASE c.kind = "Lost"        -> "Lost"
                           [] c.kind = "Released"    -> "Released"
                           [] c.kind = "Expired"     -> "Expired"
                           [] c.kind = "NotReleased" -> "NotReleased"
                           [] OTHER                  -> "Internal",       \* 1163-1166
                      t0, l1)
           /\ budget' = bud0 /\ orphans' = orph0 /\ hist' = h0

\* The runtime starts a poll of the task.  It never polls a task whose
\* abort was requested: that task is cancelled instead (TaskCancel).
TaskWake(s) ==
    /\ task[s].st \in AliveSt /\ ~task[s].midPoll /\ ~task[s].abortReq
    /\ TaskMayRun(s)
    /\ task' = [task EXCEPT ![s].midPoll = TRUE]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

\* The poll returns Pending: nothing it waits on is ready.
TaskYield(s) ==
    /\ task[s].st \in AliveSt /\ task[s].midPoll
    /\ ~TaskReadyInPoll(s)
    /\ task' = [task EXCEPT ![s].midPoll = FALSE]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

\* The runtime drops an aborted (or shut-down) task between polls: no more
\* sends, no status published; its status sender and release receiver go.
TaskCancel(s) ==
    /\ task[s].st \in AliveSt /\ task[s].abortReq /\ ~task[s].midPoll
    /\ task' = [task EXCEPT ![s] = TaskFinished(task[s], "Dead")]
    /\ orphans' = Abandon_(reqs[TaskSlot(s)], orphans)
    /\ reqs' = [reqs EXCEPT ![TaskSlot(s)] = NoReq]
    /\ UNCHANGED <<now, rec, rival, active, budget, acq, lease, relf, rdf, hist>>

\* client.rs:1050-1063, first poll: the heartbeat schedule starts at the
\* lease start (the acquire write's send time), so an old lease beats at once.
TaskStart(s) ==
    /\ task[s].midPoll /\ task[s].st = "Spawned"
    /\ LET ls   == LeaseStartOf(lease[s].shared)                          \* 1050, 1056
           since == IF ls.some THEN Max(now - ls.at, 0) ELSE 0             \* 1056-1058
           nb   == now + Max(PollMs - since, 0)                            \* 1059-1063
       IN task' = [task EXCEPT ![s].st = "Outer", ![s].nextBeat = nb]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

\* Outer select, timer branch (client.rs:1072-1085, biased: first): the
\* heartbeat goes out; missed beats are not made up (1078-1083).
TaskHeartbeatTimer(s) ==
    /\ task[s].midPoll /\ task[s].st = "Outer"
    /\ now >= task[s].nextBeat
    /\ LET nb1 == task[s].nextBeat + PollMs                               \* 1079
           nb  == IF nb1 <= now THEN now + PollMs ELSE nb1                \* 1080-1083
       IN TaskContinue(s, EvRenew, [task[s] EXCEPT !.nextBeat = nb], lease[s],
                       budget, orphans, hist)
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Outer select, release branch (client.rs:1086-1090): Event::Release.
TaskReleaseRequestOuter(s) ==
    /\ task[s].midPoll /\ task[s].st = "Outer"
    /\ now < task[s].nextBeat
    /\ lease[s].relQueued
    /\ TaskContinue(s, EvRelease, [task[s] EXCEPT !.reply = TRUE, !.relAccepted = TRUE],
                    [lease[s] EXCEPT !.relQueued = FALSE], budget, orphans, hist)
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Outer select, recv() = None (client.rs:1091): the Lease is gone; return
\* without publishing anything.
TaskLeaseGone(s) ==
    /\ task[s].midPoll /\ task[s].st = "Outer"
    /\ now < task[s].nextBeat
    /\ ~lease[s].relQueued /\ ~lease[s].exists
    /\ task' = [task EXCEPT ![s] = TaskFinished(task[s], "Done")]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

\* Inner select, perform branch (biased: first, client.rs:1105-1107), for a
\* heartbeat or release write: Ok -> CasOk (586-589).
TaskCasOk(s) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "cas" /\ q.ans = "ok"
    /\ TaskContinue(s, EvCasOk, task[s], lease[s], BudgetNote(budget, TRUE), orphans,
                    AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Conflict(r) -> CasConflict(r) (client.rs:590-593).
TaskCasConflict(s) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "cas" /\ q.ans = "conflict"
    /\ TaskContinue(s, EvCasConflict(q.linRec), task[s], lease[s], BudgetNote(budget, TRUE),
                    orphans, AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Unknown or timeout -> CasUnknown (client.rs:594-598); the write may land.
TaskCasUnknown(s, via) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "cas"
    /\ IF via = "answer" THEN q.ans = "unknown" ELSE TimedOut(q)
    /\ TaskContinue(s, EvCasUnknown, task[s], lease[s], BudgetNote(budget, FALSE),
                    Abandon_(q, orphans), IF via = "answer" THEN AfterAnswer(hist, q) ELSE hist)
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Fatal -> Err(Store) (client.rs:599) -> break 'session Err(e) (1123) -> fail.
TaskCasFatal(s) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "cas" /\ q.ans = "fatal"
    /\ reqs' = [reqs EXCEPT ![TaskSlot(s)] = NoReq]
    /\ TaskEnd(s, "Store", task[s], lease[s])
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, relf, rdf, hist>>

\* A resolving read: Ok(Ok(r)) -> ReadDone(r) (client.rs:567-570).
TaskReadDone(s) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "read" /\ q.ans = "rec"
    /\ TaskContinue(s, EvReadDone(q.linRec), task[s], lease[s], BudgetNote(budget, TRUE),
                    orphans, AfterAnswer(hist, q))
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Fatal -> Err(Store) (client.rs:571) -> fail.
TaskReadFatal(s) ==
    LET q == reqs[TaskSlot(s)] IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "read" /\ q.ans = "fatal"
    /\ reqs' = [reqs EXCEPT ![TaskSlot(s)] = NoReq]
    /\ TaskEnd(s, "Store", task[s], lease[s])
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, relf, rdf, hist>>

\* Transient or timeout (client.rs:572-576): note(false), backoff with
\* deadline lease_start + hold (give_up_at, 642-644): past it, ReadFailed at
\* once in the same poll; otherwise sleep inside perform, where the inner
\* select still hands over a release (1108).
TaskReadFailed(s, via) ==
    LET q   == reqs[TaskSlot(s)]
        b1  == BudgetNote(budget, FALSE)
        dl  == BudgetDelay(b1, BackoffMs, BackoffCap)
        d   == GiveUpAt(lease[s].shared)
        h1  == [hist EXCEPT !.delayOverPeriod = @ \/ dl.delay > PollMs]
    IN
    /\ task[s].midPoll /\ task[s].st = "ReqOut" /\ q.kind = "read"
    /\ IF via = "answer" THEN q.ans = "transient" ELSE TimedOut(q)
    /\ IF d.some /\ now > d.at
       THEN TaskContinue(s, EvReadFailed, task[s], lease[s], dl.bud, orphans,
                         [h1 EXCEPT !.tokenNoRetry = @ \/ dl.took])        \* 549
       ELSE \E b \in JitterChoices(dl.delay) :
              LET until == IF d.some THEN Min(now + b, d.at + 1) ELSE now + b
              IN /\ until > now
                 /\ task' = [task EXCEPT ![s].st = "Backoff", ![s].until = until]
                 /\ reqs' = [reqs EXCEPT ![TaskSlot(s)] = NoReq]
                 /\ budget' = dl.bud
                 /\ hist' = [h1 EXCEPT !.tokenNoRetry = @ \/ (dl.took /\ d.some /\ until > d.at)]
                 /\ UNCHANGED <<orphans, lease>>
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* The backoff sleep ended (client.rs:554 -> 575): ReadFailed.
TaskBackoffDone(s) ==
    /\ task[s].midPoll /\ task[s].st = "Backoff" /\ now >= task[s].until
    /\ TaskContinue(s, EvReadFailed, task[s], lease[s], budget, orphans, hist)
    /\ UNCHANGED <<now, rec, rival, active, acq, relf, rdf>>

\* Inner select, release branch (client.rs:1108-1116), only while the
\* perform branch is not ready (biased): hand Event::Release to the core
\* between steps; it returns Nothing (1113) and remembers the release.
TaskReleaseRequestInner(s) ==
    /\ task[s].midPoll /\ task[s].st \in {"ReqOut", "Backoff"}
    /\ ~PerformReady(s)
    /\ InnerRecvEnabled(s)
    /\ lease[s].relQueued
    /\ LET r == CoreStep(lease[s].shared, EvRelease, now, FreshNonce)   \* 1112
       IN /\ lease' = [lease EXCEPT ![s].relQueued = FALSE, ![s].shared = r.st]  \* 1114-1115
          /\ task' = [task EXCEPT ![s].reply = TRUE, ![s].relAccepted = TRUE]    \* 1111
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, relf, rdf, hist>>

\* Inner select, recv() = None (client.rs:1117): the Lease is gone.
TaskReleaseChannelClosed(s) ==
    /\ task[s].midPoll /\ task[s].st \in {"ReqOut", "Backoff"}
    /\ ~PerformReady(s)
    /\ InnerRecvEnabled(s)
    /\ ~lease[s].relQueued /\ ~lease[s].exists
    /\ task' = [task EXCEPT ![s].closed = TRUE]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The runtime.                                                             *)
(***************************************************************************)

\* The runtime that runs s's renewal task is shut down or dropped (or the
\* task panics, or acquire returned on a runtime shutting down so the task
\* never runs: a Spawned task here).  A task in the middle of a poll
\* finishes it; then the runtime drops the task future without running its
\* end-of-session code (client.rs:907-913, 1133-1168).  The Lease lives on.
RuntimeShutdown(s) ==
    /\ task[s].st \in AliveSt /\ ~task[s].abortReq
    /\ task' = [task EXCEPT ![s].abortReq = TRUE]
    /\ UNCHANGED <<now, rec, rival, reqs, orphans, active, budget, acq, lease, relf, rdf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The store (store.rs:57-75, spec 1.3): linearizable read and cas; the    *)
(* answer travels separately and may be lost (the client then times out). *)
(***************************************************************************)

\* The store executes a request: a read takes a snapshot; a cas applies iff
\* the version equals `expect` (0: absent), else conflicts (store.rs:108-117).
StoreLinearize(sl) ==
    LET q == reqs[sl] IN
    /\ q.kind \in {"read", "cas"} /\ q.lin = "no"
    /\ IF q.kind = "read"
       THEN /\ reqs' = [reqs EXCEPT ![sl].lin = "done", ![sl].linRec = rec[q.key]]
            /\ UNCHANGED <<rec, orphans>>
       ELSE IF VerOf(rec[q.key]) = q.expect
            THEN LET r2 == [rec EXCEPT ![q.key] = q.new] IN
                 /\ rec' = r2
                 /\ reqs' = [reqs EXCEPT ![sl].lin = "done", ![sl].linOk = TRUE]
                 /\ orphans' = LiveOrphans(r2, orphans)
            ELSE /\ reqs' = [reqs EXCEPT ![sl].lin = "done", ![sl].linOk = FALSE,
                                         ![sl].linRec = rec[q.key]]
                 /\ UNCHANGED <<rec, orphans>>
    /\ UNCHANGED <<now, rival, active, budget, acq, lease, task, relf, rdf, hist>>

\* An answer reaches the client and waits until its future is polled
\* (store.rs:17-40).  read: the record it saw; Transient / Fatal (no effect).
\* cas: Ok iff applied, Conflict iff the condition failed, Unknown always
\* allowed (the write may still land), Fatal only if not applied.
StoreAnswerOk(q, a) ==
    \/ q.kind = "read" /\ a = "rec" /\ q.lin = "done"
    \/ q.kind = "read" /\ a \in {"transient", "fatal"}
    \/ q.kind = "cas" /\ a = "ok" /\ q.lin = "done" /\ q.linOk
    \/ q.kind = "cas" /\ a = "conflict" /\ q.lin = "done" /\ ~q.linOk
    \/ q.kind = "cas" /\ a = "unknown"
    \/ q.kind = "cas" /\ a = "fatal" /\ (q.lin = "no" \/ ~q.linOk)
Answers == {"rec", "transient", "fatal", "ok", "conflict", "unknown"}

StoreAnswer(sl, a) ==
    LET q == reqs[sl] IN
    /\ q.kind \in {"read", "cas"} /\ q.ans = "none"
    /\ StoreAnswerOk(q, a)
    /\ reqs' = [reqs EXCEPT ![sl].ans = a, ![sl].ansAt = now,
                            ![sl].lin = IF q.lin = "no" /\ a \in {"transient", "fatal"}
                                        THEN "dead" ELSE q.lin]
    /\ UNCHANGED <<now, rec, rival, orphans, active, budget, acq, lease, task, relf, rdf, hist>>

\* A write the driver abandoned lands late (spec 1.3 "Unknown ... now or at
\* any later time"); only live orphans exist, so its condition holds.
StoreApplyOrphan(o) ==
    /\ o \in orphans
    /\ VerOf(rec[o.key]) = o.expect
    /\ LET r2 == [rec EXCEPT ![o.key] = o.new] IN
       /\ rec' = r2
       /\ orphans' = LiveOrphans(r2, orphans \ {o})
    /\ UNCHANGED <<now, rival, reqs, active, budget, acq, lease, task, relf, rdf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The rival client: atomic reads and writes, following the proved waiter  *)
(* rule (spec 3.1; core 289-291): it writes only when the record is absent *)
(* or released, or its version has been unchanged for a full lease since  *)
(* the rival observed it.  Its lease is valid for HoldMs from its write.   *)
(***************************************************************************)

RivalRead(k) ==
    /\ ~rival[k].holds
    /\ rival' = [rival EXCEPT ![k].obs = Observe(rec[k], rival[k].obs, now)]
    /\ UNCHANGED <<now, rec, reqs, orphans, active, budget, acq, lease, task, relf, rdf, hist>>

RivalTakeover(k) ==
    LET v == VerOf(rec[k]) IN
    /\ ~rival[k].holds
    /\ rival[k].obs.some /\ rival[k].obs.version = v
    /\ MayWrite(rival[k].obs, now)
    /\ v + 1 < U64Max
    /\ LET r2 == [rec EXCEPT ![k] = MkRec(RivalId, v + 1, v + 1, FALSE, 0)] IN
       /\ rec' = r2
       /\ orphans' = LiveOrphans(r2, orphans)
    /\ rival' = [rival EXCEPT ![k] = [obs |-> NoObs, holds |-> TRUE, ls |-> now, ver |-> v + 1]]
    /\ UNCHANGED <<now, reqs, active, budget, acq, lease, task, relf, rdf, hist>>

RivalNamed(k) == rec[k].present /\ rec[k].owner = RivalId /\ rec[k].version = rival[k].ver
                 /\ ~rec[k].released

RivalRenew(k) ==
    /\ rival[k].holds /\ RivalNamed(k)
    /\ LET r2 == [rec EXCEPT ![k].version = @ + 1] IN
       /\ rec' = r2
       /\ orphans' = LiveOrphans(r2, orphans)
    /\ rival' = [rival EXCEPT ![k].ls = now, ![k].ver = @ + 1]
    /\ UNCHANGED <<now, reqs, active, budget, acq, lease, task, relf, rdf, hist>>

RivalRelease(k) ==
    /\ rival[k].holds /\ RivalNamed(k)
    /\ LET r2 == [rec EXCEPT ![k].version = @ + 1, ![k].released = TRUE] IN
       /\ rec' = r2
       /\ orphans' = LiveOrphans(r2, orphans)
    /\ rival' = [rival EXCEPT ![k] = [obs |-> NoObs, holds |-> FALSE, ls |-> 0, ver |-> 0]]
    /\ UNCHANGED <<now, reqs, active, budget, acq, lease, task, relf, rdf, hist>>

\* The rival learns it lost the record (only after its lease ran out, P1).
RivalLost(k) ==
    /\ rival[k].holds /\ ~RivalNamed(k)
    /\ rival' = [rival EXCEPT ![k] = [obs |-> NoObs, holds |-> FALSE, ls |-> 0, ver |-> 0]]
    /\ UNCHANGED <<now, rec, reqs, orphans, active, budget, acq, lease, task, relf, rdf, hist>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* Time.  A ready future the caller does not poll before time moves on    *)
(* marks a poll gap (used by the P8 check).                                  *)
(***************************************************************************)
Tick ==
    /\ now < MaxTime
    /\ now' = now + 1
    /\ acq' = [s \in Sessions |-> IF AcqReady(s) THEN [acq[s] EXCEPT !.gap = TRUE] ELSE acq[s]]
    /\ UNCHANGED <<rec, rival, reqs, orphans, active, budget, lease, task, relf, rdf, hist>>

-----------------------------------------------------------------------------
ViaChoices == {"answer", "timeout"}

CallerNext ==
    \/ \E s \in Sessions, k \in Keys, w \in AcquireWaits : CallAcquire(s, k, w)
    \/ \E s \in Sessions :
          \/ AcquireReadDone(s) \/ AcquireReadFatal(s) \/ AcquireBackoffDone(s)
          \/ AcquireCasOk(s) \/ AcquireCasConflict(s) \/ AcquireCasFatal(s) \/ AcquireWake(s)
          \/ \E via \in ViaChoices : AcquireReadFailed(s, via) \/ AcquireCasUnknown(s, via)
          \/ DropAcquire(s)
          \/ DropLease(s) \/ CallRelease(s) \/ ReleaseReturn(s) \/ DropReleaseFuture(s)
          \/ WaitLostReturn(s) \/ FencedWrite(s)
    \/ \E k \in Keys : CallRead(k)
    \/ \E via \in {"rec", "fatal", "transient", "timeout"} : ReadReturn(via)
    \/ DropRead

TaskNext(s) ==
    \/ TaskWake(s) \/ TaskYield(s) \/ TaskCancel(s)
    \/ TaskStart(s) \/ TaskHeartbeatTimer(s) \/ TaskReleaseRequestOuter(s) \/ TaskLeaseGone(s)
    \/ TaskCasOk(s) \/ TaskCasConflict(s) \/ TaskCasFatal(s)
    \/ TaskReadDone(s) \/ TaskReadFatal(s) \/ TaskBackoffDone(s)
    \/ \E via \in ViaChoices : TaskCasUnknown(s, via) \/ TaskReadFailed(s, via)
    \/ TaskReleaseRequestInner(s) \/ TaskReleaseChannelClosed(s)

StoreNext ==
    \/ \E sl \in Slots : StoreLinearize(sl)
    \/ \E sl \in Slots, a \in Answers : StoreAnswer(sl, a)
    \/ \E o \in orphans : StoreApplyOrphan(o)

RivalNext ==
    \E k \in Keys : RivalRead(k) \/ RivalTakeover(k) \/ RivalRenew(k) \/ RivalRelease(k) \/ RivalLost(k)

Next ==
    \/ CallerNext
    \/ \E s \in Sessions : TaskNext(s) \/ RuntimeShutdown(s)
    \/ StoreNext
    \/ RivalNext
    \/ Tick

Spec == Init /\ [][Next]_vars

\* State bound for finite runs: versions grow with every write, and rival
\* take/release cycles need no time to pass.  States beyond it are not
\* explored (a CONSTRAINT, not a change of behaviour below the bound).
StateBound == \A k \in Keys : VerOf(rec[k]) <= MaxVersion

\* For base.cfg only (unbounded faults): while the lock is free, an Unknown
\* write is resolved by a read and rewritten at once (core 785-794,
\* README:309-312), so unbounded Unknown answers pile up late writes
\* without time passing.  The MC cfgs bound Unknown answers instead.
BaseStateBound == StateBound /\ Cardinality(orphans) <= 2

-----------------------------------------------------------------------------
(***************************************************************************)
(* Invariants.                                                              *)
(***************************************************************************)

\* ---- Values handed back by acquire (README:104-116; guidance Q1) --------

\* README:106 "Ok(Some(lease)): you hold the lock": when acquire returns a
\* Lease, the store names that session.  Expected VIOLATED (D-1, D-2).
AcquireOkImpliesStoreNamesSession ==
    \A s \in Sessions : hist.acqRet[s].kind = "lease" => hist.acqRet[s].named

\* ... and the Lease is valid when handed back.  Expected VIOLATED (D-1, D-2).
AcquireOkImpliesValid ==
    \A s \in Sessions : hist.acqRet[s].kind = "lease" => hist.acqRet[s].valid

\* P8 (spec 217-237, README:111): polled whenever ready, acquire returns by
\* deadline + rpc_timeout.  Expected to hold (control for Scenario 1).
AcquireReturnsByDeadline ==
    \A s \in Sessions :
        /\ (acq[s].pc \in AcqWaiting /\ ~acq[s].gap) => now <= acq[s].deadline + RpcMs
        /\ hist.acqRet[s].inTime

\* README:107 Ok(None): "not acquired before wait ran out".  Expected to hold.
AcquireNoneOnlyAfterDeadline ==
    \A s \in Sessions : hist.acqRet[s].kind = "notacquired" => hist.acqRet[s].afterDl

\* ---- P1 through the driver; P3 sanity (MC-5) -----------------------------

\* README:129-130, 147-149: whenever the handle's is_valid() is true, the
\* store names the session and no other client judges its lease valid.
\* Expected to hold under every caller fault.
ValidImpliesStoreNamesSession ==
    \A s \in Sessions :
        (lease[s].owned /\ IsValidNow(s)) => (Named(s) /\ ~RivalValid(lease[s].key))

\* README:156-161: a fenced write made with guard() succeeds only while the
\* record names (owner, fence) unreleased, and guard() names this Lease.
GuardedWriteOnlyForCurrentSession ==
    \A s \in Sessions : hist.fwRet[s].applied => hist.fwRet[s].named

\* Driver obligations (README:902-905): the core dates a write no later than
\* it is sent; a step that consumes an answer runs after it arrived.
LeaseStartNotAfterSend ==
    \A sl \in Slots : reqs[sl].kind = "cas" => reqs[sl].coreAt <= reqs[sl].sentAt
ObsNotBeforeAnswer == ~hist.obsBeforeAnswer

\* ---- The Lease and its renewal task (README:122-141; Scenario 2) --------

\* client.rs:963 "Waits until the status changes from Held".  Expected
\* VIOLATED (D-3).
WaitLostNeverHeld == \A s \in Sessions : hist.wlRet[s] # "Held"

\* README:133-137: status() is the renewal task's state; Held only while a
\* renewer runs.  Expected VIOLATED (D-3).
HeldImpliesRenewerAlive ==
    \A s \in Sessions : (lease[s].owned /\ lease[s].status = "Held") => TaskRenewing(s)

\* README:140-141 "Dropping a Lease stops renewal": no request from the
\* session's task once the Lease is gone.  Expected VIOLATED (D-4).
NoSendAfterDrop == \A s \in Sessions : ~task[s].sentAfterDrop

\* client.rs:224-228, README:114-116: per key, at most one of {an acquire in
\* progress, a renewal task that can still send}.  Expected VIOLATED (D-4).
SessionLive(s, k) ==
    \/ acq[s].pc \in AcqWaiting /\ acq[s].key = k
    \/ TaskCanSend(s) /\ lease[s].key = k
OneSessionPerKey ==
    \A k \in Keys : \A s1, s2 \in Sessions : (SessionLive(s1, k) /\ SessionLive(s2, k)) => s1 = s2

\* README:274: Internal means the core returned something unexpected.
\* release() also returns it when the task was torn down.  Expected
\* VIOLATED (D-3).
ReleaseNeverInternal == \A s \in Sessions : hist.relRet[s].kind # "err-internal"

\* README:131-132: guard() is None once the session is over.  Expected to hold.
GuardNoneOnceStatusEnded ==
    \A s \in Sessions : (lease[s].owned /\ lease[s].status # "Held") => ~GuardNow(s).some

\* README:134 Lost: "a renewal found another owner".  Expected to hold.
LostImpliesNotNamed ==
    \A s \in Sessions : (lease[s].owned /\ lease[s].status = "Lost") => ~Named(s)

\* ---- Releasing (README:197-204; Scenario 3) ------------------------------

\* README:199-200 "Ok means the session ended and the release write was
\* sent".  Expected VIOLATED (D-5).
ReleaseOkImpliesReleaseSent ==
    \A s \in Sessions : hist.relRet[s].kind = "ok" => hist.relRet[s].writeSent

\* step_release_spec, README:906-908: once the core holds a release, the
\* only write the session sends is the release.  Expected to hold.
NoRenewalAfterReleaseAccepted == \A s \in Sessions : ~task[s].renewAfterRel

\* README:202-203: Err(NotReleased) means nothing was written.  Expected to hold.
NotReleasedImpliesNoReleaseWrite ==
    \A s \in Sessions : hist.relRet[s].kind = "err-notreleased" => ~hist.relRet[s].writeSent

\* ---- LockClient::read (README:270, 276-278; Scenario 5) -----------------

\* Err(Store) means "retrying will not fix": only for a Fatal answer.
\* Expected VIOLATED (D-6).
ReadErrorClass == hist.rdRet.kind = "err-store" => hist.rdRet.cause = "fatal"

\* ---- Retry pacing (README:287-298; Scenario 4) ---------------------------

\* A token is spent only when a retry follows.  Expected VIOLATED (D-8).
TokensSpentOnlyByRetries == ~hist.tokenNoRetry
\* A retry delay never exceeds the heartbeat period.  Expected VIOLATED
\* when retry_backoff > heartbeat_period (D-7).
RetryDelayAtMostPeriod == ~hist.delayOverPeriod

\* ---- Structural ------------------------------------------------------------

TypeOK ==
    /\ now \in 0..MaxTime
    /\ \A k \in Keys : rec[k].present \in BOOLEAN /\ rec[k].version \in Nat
    /\ active \subseteq Keys
    /\ budget.tokens \in 0..BucketCap /\ budget.streak \in 0..StreakCap
    /\ \A s \in Sessions :
          /\ acq[s].pc \in AcqPcs
          /\ acq[s].core.kind \in StateKinds
          /\ task[s].st \in TaskSts
          /\ lease[s].status \in Statuses
          /\ lease[s].reply \in RelKinds
          /\ lease[s].shared.kind \in StateKinds
          /\ relf[s] \in {"none", "waiting", "done", "dropped"}
    /\ \A sl \in Slots : reqs[sl].kind \in {"none", "read", "cas"}

\* The claim set is exactly the keys of acquire futures in progress and of
\* Lease values alive (client.rs:649-663, 783-792, 890).
ClaimsMatchSessions ==
    active = {acq[s].key : s \in {t \in Sessions : acq[t].pc \in AcqWaiting}}
             \cup {lease[s].key : s \in {t \in Sessions : lease[t].exists}}

\* An owned handle is a live Lease value; a waiting release future owns it.
HandleConsistent ==
    \A s \in Sessions :
        /\ lease[s].owned => lease[s].exists
        /\ relf[s] = "waiting" => (lease[s].exists /\ ~lease[s].owned)

\* Only one request at a time per future, and only from a future awaiting it.
RequestsBelongToWaiters ==
    \A s \in Sessions :
        /\ reqs[AcqSlot(s)].kind # "none" => acq[s].pc \in {"ReadOut", "CasOut"}
        /\ reqs[TaskSlot(s)].kind # "none" => task[s].st = "ReqOut"

\* Spec 1.2 encoding invariant: fence <= version.
FenceNotAboveVersion == \A k \in Keys : rec[k].present => rec[k].fence <= rec[k].version

\* A reply on the oneshot comes only from a task that took the request.
ReplyOnlyIfTaken == \A s \in Sessions : lease[s].reply # "none" => task[s].reply

=============================================================================
