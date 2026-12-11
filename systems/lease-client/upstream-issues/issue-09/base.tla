-------------------------------- MODULE base --------------------------------
(***************************************************************************)
(* lease-client (distributed-lock-client 0.1.0, revision 08ebed8).        *)
(*                                                                         *)
(* Category A (distributed / message passing): clients coordinate only    *)
(* through one linearizable lock record, with requests that can be        *)
(* delayed, lost, duplicated by SDK retries, or land after the client      *)
(* gave up on them.  The async driver's tasks (acquire's drive loop, the   *)
(* holder task with its biased select!s, Lease drop/abort) are extra       *)
(* per-client processes in the same spec (modeling-brief.md section 1).   *)
(*                                                                         *)
(* Layers, each annotated with source lines (paths relative to             *)
(* crates/):                                                               *)
(*  1. the sans-IO core lock_core::step, transcribed operator by operator *)
(*     (lock-core/src/lib.rs:201-938);                                     *)
(*  2. the driver: Driver::step/perform/drive/backoff/give_up_at,          *)
(*     LockClient::acquire, Lease, holder_task                             *)
(*     (lock-client/src/client.rs:477-1169);                               *)
(*  3. the store: one record, linearizable read/cas, sent writes that may *)
(*     apply at any later time (zombies), and the three backends'          *)
(*     outcome mapping (store.rs, dynamodb.rs, dsql.rs);                  *)
(*  4. the application: acquire, release, drop, cancellation, fenced      *)
(*     writes (README "Using it").                                         *)
(*                                                                         *)
(* Time is one global discrete clock `now`; every client's local clock is *)
(* `now` (clock-rate error and the pause bound are folded into           *)
(* HOLD < LEASE, proved by hold_window_spec / holder_acts_before_takeover, *)
(* brief section 3.1).  "Urgency": time advances only when no driver      *)
(* work is due (timers fire on time, an event in hand is stepped at once,  *)
(* a request is resolved by its rpc_timeout).  PausedTick is the fault     *)
(* that lets time pass anyway (client pause, spec 1.1).                    *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Client,         \* client processes, as integers 1..N; client c starts with owner id c
    Backend,        \* "mem" (MemStore), "ddb" (DynamoStore), "dsql" (DsqlStore)
    LEASE,          \* Config::lease in ticks (lock_core::Config.lease)
    HOLD,           \* Config::hold() in ticks (lock_core::Config.hold)
    POLL,           \* heartbeat_period in ticks (lock_core::Config.poll, client.rs:195-200)
    RPC,            \* rpc_timeout in ticks
    RETRY,          \* retry_backoff in ticks
    WAIT,           \* the `wait` the application passes to acquire, in ticks
    FENCED_MAX,     \* longest a healthy (not stalled) fenced transaction stays open, in ticks
    MaxTime,        \* bound on `now`
    U64Max,         \* stands for u64::MAX in the core's range checks (set above every reachable version)
    StoreTimely,    \* TRUE: every sent request is executed and answered within RPC (healthy store premise)
    FencedAfterEnd, \* TRUE: the application may keep using a saved FenceGuard after its session ended (README:160-161)
    AcquireBy       \* workload bound: latest time at which the application starts an acquire

ASSUME Backend \in {"mem", "ddb", "dsql"}
ASSUME Client \subseteq Nat \ {0}
\* client.rs:139-159: rpc_timeout, heartbeat_period and retry_backoff are each >= 1 ms.
ASSUME POLL >= 1 /\ RPC >= 1 /\ RETRY >= 1
\* lib.rs:826-844 + client.rs:111-124: the hold window is below the lease (holdSafe_lt_lease).
ASSUME 0 < HOLD /\ HOLD < LEASE
\* lib.rs:879-893 / client.rs:178-190 (heartbeat_fits with rho = 0):
\* max(heartbeat_period, rpc_timeout) + rpc_timeout < hold.
ASSUME (IF POLL > RPC THEN POLL ELSE RPC) + RPC < HOLD
ASSUME WAIT >= 0 /\ FENCED_MAX >= 0 /\ MaxTime >= 0 /\ U64Max >= 1
ASSUME StoreTimely \in BOOLEAN /\ FencedAfterEnd \in BOOLEAN

(***************************************************************************)
(* Encodings of the core's types (lib.rs:31-199).                          *)
(***************************************************************************)
Infinity == 2147483647
NOTIME == -1                 \* Option<Millis>::None (own_write, landed, lease_start)
\* Option<u64> for versions: 0 is None.  Versions start at 1 and version 0
\* is never written (codec.rs:113-115), so 0 cannot collide with a real one.
NOVER == 0
\* Option<Record>::None (record absent).  A real record always has version >= 1.
ABSENT == [owner |-> 0, fence |-> 0, version |-> 0, released |-> FALSE, writer |-> 0]
Rec(o, f, v, rel, n) == [owner |-> o, fence |-> f, version |-> v, released |-> rel, writer |-> n]
\* Sent (lib.rs:62-68); nonce 0 is never drawn (client.rs:239-243), so it is Option<Sent>::None.
NOSENT == [nonce |-> 0, at |-> 0]
SentAt(n, t) == [nonce |-> n, at |-> t]
\* Observation (lib.rs:71-79); version -1 encodes Option<Observation>::None.
NOOBS == [version |-> -1, released |-> FALSE, at |-> 0]

\* State (lib.rs:81-146), one uniform record; unused fields hold defaults so
\* that equal core states are equal TLA+ values.
MkState(st, dl, prev, obs, pend, f, cur, v, ls, rel) ==
    [st |-> st, deadline |-> dl, prev |-> prev, obs |-> obs, pending |-> pend,
     fence |-> f, cur |-> cur, version |-> v, leaseStart |-> ls, release |-> rel]
SIdle == MkState("Idle", 0, NOOBS, NOOBS, NOSENT, 0, NOSENT, 0, 0, FALSE)
SReading(dl, prev, pend) == MkState("Reading", dl, prev, NOOBS, pend, 0, NOSENT, 0, 0, FALSE)
SWaiting(dl, obs, pend) == MkState("Waiting", dl, NOOBS, obs, pend, 0, NOSENT, 0, 0, FALSE)
SWriting(dl, f, cur, pend) == MkState("Writing", dl, NOOBS, NOOBS, pend, f, cur, 0, 0, FALSE)
SResolving(dl, f, cur, pend) == MkState("Resolving", dl, NOOBS, NOOBS, pend, f, cur, 0, 0, FALSE)
SHolding(f, v, ls, pend) == MkState("Holding", 0, NOOBS, NOOBS, pend, f, NOSENT, v, ls, FALSE)
SRenewing(f, v, ls, cur, pend, rel) == MkState("Renewing", 0, NOOBS, NOOBS, pend, f, cur, v, ls, rel)
SRenewResolving(f, v, ls, cur, pend, rel) ==
    MkState("RenewResolving", 0, NOOBS, NOOBS, pend, f, cur, v, ls, rel)
SReleasing == MkState("Releasing", 0, NOOBS, NOOBS, NOSENT, 0, NOSENT, 0, 0, FALSE)

HolderStates == {"Holding", "Renewing", "RenewResolving"}
AcquireStates == {"Reading", "Waiting", "Writing", "Resolving"}

\* Event (lib.rs:148-171)
MkEv(k, dl, r) == [k |-> k, deadline |-> dl, r |-> r]
EvAcquire(dl) == MkEv("Acquire", dl, ABSENT)
EvReadDone(r) == MkEv("ReadDone", 0, r)
EvReadFailed == MkEv("ReadFailed", 0, ABSENT)
EvCasOk == MkEv("CasOk", 0, ABSENT)
EvCasConflict(r) == MkEv("CasConflict", 0, r)
EvCasUnknown == MkEv("CasUnknown", 0, ABSENT)
EvWake == MkEv("Wake", 0, ABSENT)
EvRenew == MkEv("Renew", 0, ABSENT)
EvRelease == MkEv("Release", 0, ABSENT)
NOEV == MkEv("None", 0, ABSENT)

\* Command (lib.rs:173-199)
MkCmd(k, ex, new, t, f) == [k |-> k, expect |-> ex, new |-> new, t |-> t, fence |-> f]
CNothing == MkCmd("Nothing", NOVER, ABSENT, 0, 0)
CRead == MkCmd("Read", NOVER, ABSENT, 0, 0)
CCas(ex, new) == MkCmd("Cas", ex, new, 0, 0)
CSleep(t) == MkCmd("SleepUntil", NOVER, ABSENT, t, 0)
CAcquired(f) == MkCmd("Acquired", NOVER, ABSENT, 0, f)
CNotAcquired == MkCmd("NotAcquired", NOVER, ABSENT, 0, 0)
CLost == MkCmd("Lost", NOVER, ABSENT, 0, 0)
CReleased == MkCmd("Released", NOVER, ABSENT, 0, 0)
CNotReleased == MkCmd("NotReleased", NOVER, ABSENT, 0, 0)
CExpired == MkCmd("Expired", NOVER, ABSENT, 0, 0)

Max(a, b) == IF a >= b THEN a ELSE b
Min(a, b) == IF a <= b THEN a ELSE b
SetMin(S) == CHOOSE x \in S : \A y \in S : x <= y

(***************************************************************************)
(* LAYER 1: the sans-IO core, lock_core::step (lock-core/src/lib.rs).      *)
(* Pure operators; each mirrors one Rust function.  A step returns         *)
(* <<new state, command>>.  `nonce` is the fresh nonce Driver::step draws  *)
(* (client.rs:482-487); `now` the local time it reads.                     *)
(***************************************************************************)

\* lib.rs:202-204 written_by
WrittenBy(me, r, s) == r.owner = me /\ ~r.released /\ r.writer = s.nonce

\* lib.rs:208-222 own_write: Some(cur.at) / Some(p.at) / None (NOTIME)
OwnWrite(me, r, cur, pending) ==
    IF WrittenBy(me, r, cur) THEN cur.at                        \* lib.rs:209-211
    ELSE IF pending # NOSENT                                     \* lib.rs:212-213 Some(p)
         THEN IF WrittenBy(me, r, pending) THEN pending.at ELSE NOTIME   \* lib.rs:214-218
         ELSE NOTIME                                             \* lib.rs:220

\* lib.rs:227-238 landed
Landed(me, r, pending) ==
    IF pending # NOSENT
    THEN IF WrittenBy(me, r, pending) THEN pending.at ELSE NOTIME
    ELSE NOTIME

\* lib.rs:242-248 same_version (Option equality; 0 encodes None)
SameVersion(a, b) == a = b

\* lib.rs:250-271 observe
Observe(r, prev, now) ==
    LET version  == IF r # ABSENT THEN r.version ELSE NOVER        \* lib.rs:251-254
        released == IF r # ABSENT THEN r.released ELSE TRUE
        \* lib.rs:255-265: keep the old timer only if the version is unchanged
        at == IF prev # NOOBS
              THEN IF SameVersion(prev.version, version) THEN prev.at ELSE now
              ELSE now
    IN [version |-> version, released |-> released, at |-> at]

\* lib.rs:274-285 next_version; -1 encodes None (end of range)
NextVersion(v) ==
    IF v = NOVER THEN 1
    ELSE IF v < U64Max THEN v + 1 ELSE -1

\* lib.rs:289-291 may_write
MayWrite(obs, now) == obs.released \/ (now >= obs.at /\ now - obs.at >= LEASE)

\* lib.rs:299-312 wake_at
WakeAt(obs, deadline, now) ==
    LET leaseEnd == IF obs.at <= deadline /\ deadline - obs.at >= LEASE   \* lib.rs:302-306
                    THEN obs.at + LEASE ELSE deadline
    IN IF now <= leaseEnd /\ leaseEnd - now > POLL                      \* lib.rs:307-311
       THEN now + POLL ELSE leaseEnd

\* lib.rs:315-364 decide
Decide(me, deadline, obs, pending, now, nonce) ==
    IF now > deadline THEN <<SIdle, CNotAcquired>>                      \* lib.rs:324-326
    ELSE IF MayWrite(obs, now)                                          \* lib.rs:327
         THEN LET v == NextVersion(obs.version) IN                      \* lib.rs:328
              IF v # -1
              THEN <<SWriting(deadline, v, SentAt(nonce, now), pending),       \* lib.rs:329-349
                     CCas(obs.version, Rec(me, v, v, FALSE, nonce))>>
              ELSE <<SIdle, CNotAcquired>>                              \* lib.rs:351
         ELSE <<SWaiting(deadline, obs, pending),                      \* lib.rs:353-362
                CSleep(WakeAt(obs, deadline, now))>>

\* lib.rs:366-376 hold
Hold(r, at) == <<SHolding(r.fence, r.version, at, NOSENT), CAcquired(r.fence)>>

\* lib.rs:380-386 bump
Bump(v) == IF v < U64Max THEN v + 1 ELSE v

\* lib.rs:390-398 session_write
SessionWrite(me, fence, version, released, nonce) == Rec(me, fence, version, released, nonce)

\* lib.rs:402-429 release_held
ReleaseHeld(me, fence, version, leaseStart, pending, nonce) ==
    IF version < U64Max
    THEN <<SReleasing, CCas(version, SessionWrite(me, fence, version + 1, TRUE, nonce))>>   \* lib.rs:410-417
    ELSE <<SHolding(fence, version, leaseStart, pending), CNothing>>                       \* lib.rs:418-428

\* lib.rs:433-455 held
Held(me, fence, version, leaseStart, pending, release, nonce) ==
    IF release THEN ReleaseHeld(me, fence, version, leaseStart, pending, nonce)   \* lib.rs:442-443
    ELSE <<SHolding(fence, version, leaseStart, pending), CNothing>>             \* lib.rs:444-454

\* lib.rs:459-465 abandon
Abandon(release) == IF release THEN <<SIdle, CNotReleased>> ELSE <<SIdle, CExpired>>

\* lib.rs:918-925 lease_start
LeaseStartOf(s) == IF s.st \in HolderStates THEN s.leaseStart ELSE NOTIME
\* lib.rs:910-915 is_valid
IsValid(s, now) ==
    LET start == LeaseStartOf(s) IN
    start # NOTIME /\ now >= start /\ now - start <= HOLD
\* lib.rs:931-938 fence (0 encodes None; fences are >= 1)
FenceOf(s) == IF s.st \in HolderStates THEN s.fence ELSE 0

\* lib.rs:901-907 condition_holds
ConditionHolds(expect, cur) ==
    \/ expect = NOVER /\ cur = ABSENT
    \/ expect # NOVER /\ cur # ABSENT /\ cur.version = expect

\* lib.rs:468-654 step_holder
StepHolder(me, s, ev, now, nonce) ==
    CASE s.st = "Holding" ->                                             \* lib.rs:477-506
            CASE ev.k = "Renew" ->                                       \* lib.rs:483-503
                    IF s.version < U64Max
                    THEN <<SRenewing(s.fence, s.version, s.leaseStart, SentAt(nonce, now), s.pending, FALSE),
                           CCas(s.version, SessionWrite(me, s.fence, s.version + 1, FALSE, nonce))>>
                    ELSE <<s, CNothing>>
              [] ev.k = "Release" ->                                     \* lib.rs:504
                    ReleaseHeld(me, s.fence, s.version, s.leaseStart, s.pending, nonce)
              [] OTHER -> <<s, CNothing>>                                \* lib.rs:505
      [] s.st = "Renewing" ->                                            \* lib.rs:507-583
            CASE ev.k = "CasOk" ->                                       \* lib.rs:515
                    Held(me, s.fence, Bump(s.version), s.cur.at, s.pending, s.release, nonce)
              [] ev.k = "CasConflict" ->                                 \* lib.rs:516-550
                    IF ev.r # ABSENT
                    THEN IF ev.r.fence = s.fence                         \* lib.rs:518
                         THEN LET at == OwnWrite(me, ev.r, s.cur, s.pending) IN
                              IF at # NOTIME                             \* lib.rs:520-521 own or pending heartbeat landed
                              THEN Held(me, s.fence, ev.r.version, at, NOSENT, s.release, nonce)
                              ELSE IF ev.r.owner = me /\ ~ev.r.released  \* lib.rs:523-539 untracked write of this session
                                   THEN Held(me, s.fence, ev.r.version, s.leaseStart, s.pending, s.release, nonce)
                                   ELSE <<SIdle, CLost>>                 \* lib.rs:540-542
                         ELSE <<SIdle, CLost>>                           \* lib.rs:545-547
                    ELSE <<SIdle, CLost>>                                \* lib.rs:549
              [] ev.k = "CasUnknown" ->                                  \* lib.rs:551-569
                    IF ~IsValid(s, now)
                    THEN Abandon(s.release)                              \* lib.rs:552-555
                    ELSE <<SRenewResolving(s.fence, s.version, s.leaseStart, s.cur, s.pending, s.release),
                           CRead>>                                       \* lib.rs:557-567
              [] ev.k = "Release" ->                                     \* lib.rs:571-581
                    <<SRenewing(s.fence, s.version, s.leaseStart, s.cur, s.pending, TRUE), CNothing>>
              [] OTHER -> <<s, CNothing>>                                \* lib.rs:582
      [] s.st = "RenewResolving" ->                                      \* lib.rs:584-645
            CASE ev.k = "ReadDone" ->                                    \* lib.rs:592-623
                    IF ev.r # ABSENT
                    THEN IF ev.r.owner = me /\ ev.r.fence = s.fence /\ ~ev.r.released   \* lib.rs:594
                         THEN IF ev.r.version = s.version                \* lib.rs:595-597 not landed yet
                              THEN Held(me, s.fence, s.version, s.leaseStart, s.cur, s.release, nonce)
                              ELSE LET at == OwnWrite(me, ev.r, s.cur, s.pending) IN   \* lib.rs:599
                                   IF at # NOTIME                        \* lib.rs:600-602
                                   THEN Held(me, s.fence, ev.r.version, at, NOSENT, s.release, nonce)
                                   ELSE Held(me, s.fence, ev.r.version, s.leaseStart, s.pending,   \* lib.rs:607-615
                                             s.release, nonce)
                         ELSE <<SIdle, CLost>>                           \* lib.rs:618-620
                    ELSE <<SIdle, CLost>>                                \* lib.rs:622
              [] ev.k = "ReadFailed" ->                                  \* lib.rs:624-632
                    IF ~IsValid(s, now) THEN Abandon(s.release) ELSE <<s, CRead>>
              [] ev.k = "Release" ->                                     \* lib.rs:633-643
                    <<SRenewResolving(s.fence, s.version, s.leaseStart, s.cur, s.pending, TRUE), CNothing>>
              [] OTHER -> <<s, CNothing>>                                \* lib.rs:644
      [] s.st = "Releasing" ->                                           \* lib.rs:646-651
            IF ev.k \in {"CasOk", "CasConflict", "CasUnknown"}
            THEN <<SIdle, CReleased>> ELSE <<s, CNothing>>
      [] OTHER -> <<s, CNothing>>                                        \* lib.rs:652

\* lib.rs:657-675 read
ReadCmd(deadline, prev, pending, now) ==
    IF now > deadline THEN <<SIdle, CNotAcquired>>
    ELSE <<SReading(deadline, prev, pending), CRead>>

\* lib.rs:679-810 step
Step(me, s, ev, now, nonce) ==
    CASE s.st = "Idle" ->                                                \* lib.rs:688-691
            IF ev.k = "Acquire" THEN ReadCmd(ev.deadline, NOOBS, NOSENT, now) ELSE <<s, CNothing>>
      [] s.st = "Reading" ->                                             \* lib.rs:692-714
            CASE ev.k = "ReadDone" ->
                    IF ev.r # ABSENT
                    THEN LET at == Landed(me, ev.r, s.pending) IN        \* lib.rs:698-701
                         IF at # NOTIME THEN Hold(ev.r, at)
                         ELSE Decide(me, s.deadline, Observe(ev.r, s.prev, now), s.pending, now, nonce)   \* lib.rs:702-705
                    ELSE Decide(me, s.deadline, Observe(ev.r, s.prev, now), s.pending, now, nonce)        \* lib.rs:707-710
              [] ev.k = "ReadFailed" -> ReadCmd(s.deadline, s.prev, s.pending, now)   \* lib.rs:712
              [] OTHER -> <<s, CNothing>>
      [] s.st = "Waiting" ->                                             \* lib.rs:715-729
            IF ev.k = "Wake"
            THEN IF MayWrite(s.obs, now) \/ now > s.deadline             \* lib.rs:721-722
                 THEN Decide(me, s.deadline, s.obs, s.pending, now, nonce)
                 ELSE ReadCmd(s.deadline, s.obs, s.pending, now)         \* lib.rs:724-725 poll
            ELSE <<s, CNothing>>
      [] s.st = "Writing" ->                                             \* lib.rs:730-774
            CASE ev.k = "CasOk" ->                                       \* lib.rs:736-744
                    <<SHolding(s.fence, s.fence, s.cur.at, NOSENT), CAcquired(s.fence)>>
              [] ev.k = "CasConflict" ->                                 \* lib.rs:745-757
                    IF ev.r # ABSENT
                    THEN LET at == OwnWrite(me, ev.r, s.cur, s.pending) IN
                         IF at # NOTIME THEN Hold(ev.r, at)              \* lib.rs:747
                         ELSE Decide(me, s.deadline, Observe(ev.r, NOOBS, now), s.pending, now, nonce)   \* lib.rs:748-751
                    ELSE Decide(me, s.deadline, Observe(ABSENT, NOOBS, now), s.pending, now, nonce)      \* lib.rs:753-756
              [] ev.k = "CasUnknown" ->                                  \* lib.rs:758-772
                    IF now > s.deadline THEN <<SIdle, CNotAcquired>>
                    ELSE <<SResolving(s.deadline, s.fence, s.cur, s.pending), CRead>>
              [] OTHER -> <<s, CNothing>>
      [] s.st = "Resolving" ->                                           \* lib.rs:775-804
            CASE ev.k = "ReadDone" ->
                    IF ev.r # ABSENT
                    THEN LET at == OwnWrite(me, ev.r, s.cur, s.pending) IN
                         IF at # NOTIME THEN Hold(ev.r, at)              \* lib.rs:783
                         \* lib.rs:784-789: `cur` may still land; it becomes the pending write
                         ELSE Decide(me, s.deadline, Observe(ev.r, NOOBS, now), s.cur, now, nonce)
                    ELSE Decide(me, s.deadline, Observe(ABSENT, NOOBS, now), s.cur, now, nonce)   \* lib.rs:791-794
              [] ev.k = "ReadFailed" ->                                  \* lib.rs:796-802
                    IF now > s.deadline THEN <<SIdle, CNotAcquired>> ELSE <<s, CRead>>
              [] OTHER -> <<s, CNothing>>
      [] s.st \in {"Holding", "Renewing", "RenewResolving", "Releasing"} ->   \* lib.rs:805-808
            StepHolder(me, s, ev, now, nonce)

(***************************************************************************)
(* LAYERS 2-4: driver, store, application.                                 *)
(***************************************************************************)
VARIABLES
    now,        \* global discrete time = every client's local clock (Clock::now, client.rs:325-328)
    rec,        \* the store's lock record (ABSENT or Rec); never deleted (A7)
    net,        \* sent conditional writes the store has not executed yet (in flight, incl. zombies)
    nonceCtr,   \* nonces drawn for writes so far: the k-th write sent carries nonce k
    nextOwner,  \* largest owner id issued; a restarted process draws a fresh one (client.rs:674-676)
    me,         \* [Client -> owner id of the current process]
    cs,         \* [Client -> the driver's local core state `s` (client.rs:615-621, :1050, :1098-1099)]
    pc,         \* [Client -> driver program counter]
    mode,       \* [Client -> "none" | "acquire" (Driver::drive in acquire) | "holder" (holder_task)]
    ev,         \* [Client -> event in hand while pc = "Step"]
    rq,         \* [Client -> the driver's outstanding store request]
    tmr,        \* [Client -> wake time while pc = "Sleep" / "Backoff"]
    acqDl,      \* [Client -> deadline of the acquire in progress (client.rs:793-794)]
    pub,        \* [Client -> Shared.state, what is_valid/guard read (client.rs:840-876, :942-957)]
    status,     \* [Client -> the watch channel's LeaseStatus; "None" when there is no Lease]
    app,        \* [Client -> application: "idle" | "acquiring" | "hold" | "releasing"]
    relQ,       \* [Client -> a release request sits in the release mpsc channel (capacity 1)]
    reply,      \* [Client -> holder_task's `reply` is Some (client.rs:1064)]
    result,     \* [Client -> how the holder session ended, while pc = "Teardown"]
    nextBeat,   \* [Client -> holder_task's next_beat (client.rs:1059-1063)]
    conn,       \* [Client -> the DsqlStore connection mutex: "free" | "driver" | "fenced"]
    tx,         \* [Client -> the application's fenced transaction in progress, or NOTX]
    guardSaved, \* [Client -> the session's FenceGuard the application kept, or NOGUARD]
    wsent,      \* ghost: wsent[n] = local send time of the write with nonce n
    verAt,      \* ghost: verAt[v] = time version v was created in the store
    lastFenced, \* ghost: fence of the last committed fenced write (P3)
    viol,       \* ghost: violations recorded at the moment they happen
    faults,     \* ghost: kinds of fault injected so far
    goneAt      \* ghost: time the last holder session stopped renewing (-1: none yet)

storeVars  == <<rec, net, verAt>>
idVars     == <<nonceCtr, nextOwner, me, wsent>>
drvVars    == <<cs, pc, mode, ev, rq, tmr, acqDl>>
leaseVars  == <<pub, status, app, relQ, reply, result, nextBeat, guardSaved>>
fencedVars == <<conn, tx, lastFenced>>
ghostVars  == <<viol, faults, goneAt>>
vars == <<now, storeVars, idVars, drvVars, leaseVars, fencedVars, ghostVars>>

\* Request and transaction records.
NOANS == [k |-> "none", r |-> ABSENT]
Ans(k, r) == [k |-> k, r |-> r]
NORQ == [kind |-> "none", nonce |-> 0, expect |-> NOVER, new |-> ABSENT, sentAt |-> 0,
         ans |-> NOANS, applied |-> FALSE, dup |-> FALSE]
WriteOf(c, o, n, ex, new, t) ==
    [c |-> c, owner |-> o, nonce |-> n, expect |-> ex, new |-> new, sentAt |-> t]
\* `locked` (DSQL only): the fenced call holds the store's one connection
\* (from `with_conn`'s mutex until the call returns, dsql.rs:388, :549-577);
\* `open`: the transaction exists at the service (DynamoDB: TransactWriteItems
\* in progress; DSQL: the lock-row UPDATE matched, until COMMIT).
NOTX == [locked |-> FALSE, open |-> FALSE, owner |-> 0, fence |-> 0, since |-> 0,
         dirty |-> FALSE, stalled |-> FALSE]
NOGUARD == [owner |-> 0, fence |-> 0]

LeaseAlive(c) == app[c] \in {"hold", "releasing"}
TaskAlive(c) == mode[c] = "holder"

(***************************************************************************)
(* Driver helpers.                                                         *)
(***************************************************************************)
\* client.rs:636-647 give_up_at
GiveUpAt(s) ==
    IF s.st \in AcquireStates THEN s.deadline
    ELSE IF s.st \in {"Renewing", "RenewResolving"} THEN s.leaseStart + HOLD
    ELSE NOTIME

\* client.rs:536-537: cap = max(retry_backoff, poll).  Jitter and the retry
\* budget (client.rs:434-475, :538-545) only pick a delay in [1, cap]; the
\* model allows every delay in that range (brief section 3.2).
BackoffCap == Max(RETRY, POLL)

\* client.rs:546-552 backoff: the wake-up time for a chosen delay b.
BackoffUntil(s, b) ==
    LET dl == GiveUpAt(s) IN
    IF dl = NOTIME THEN now + b ELSE Min(now + b, dl + 1)

\* A failed read (Transient, timeout, a DSQL connect that could not be had
\* in time): perform backs off, then returns ReadFailed (client.rs:572-576).
ReadFailurePath(c) ==
    LET dl == GiveUpAt(cs[c]) IN
    IF dl # NOTIME /\ now > dl                           \* client.rs:549: past give_up_at, no sleep
    THEN /\ pc' = [pc EXCEPT ![c] = "Step"]
         /\ ev' = [ev EXCEPT ![c] = EvReadFailed]
         /\ UNCHANGED tmr
    ELSE \E b \in 1..BackoffCap :                        \* client.rs:553-555 sleep_until(until)
         /\ pc' = [pc EXCEPT ![c] = "Backoff"]
         /\ tmr' = [tmr EXCEPT ![c] = BackoffUntil(cs[c], b)]
         /\ UNCHANGED ev

\* Is the holder task's inner select ready to take a release request?
\* client.rs:1105-1108: the guard is `reply.is_none() && !closed &&
\* heartbeat_out(s)`, and `biased` polls the finished perform first.
\* (`closed` is only set once the Lease is gone, which aborts the task:
\* AppDrop removes the task in the same step.)
InnerReleaseReady(c) ==
    /\ TaskAlive(c)
    /\ pc[c] \in {"Await", "ConnWait", "Sleep", "Backoff"}
    /\ relQ[c] /\ ~reply[c]
    /\ cs[c].st \in {"Renewing", "RenewResolving"}                  \* client.rs:1036-1038 heartbeat_out
    /\ ~(pc[c] \in {"Sleep", "Backoff"} /\ now >= tmr[c])            \* perform already finished: it wins

\* perform's send (client.rs:565-566, :579-585).  The request leaves in the
\* same poll as the step that produced it.  DSQL first takes the store's one
\* connection (dsql.rs:387-408): if the mutex is held, the request waits
\* (pc "ConnWait"), and that wait counts against rpc_timeout.
IssueRead(c) ==
    /\ rq' = [rq EXCEPT ![c] = [NORQ EXCEPT !.kind = "read", !.sentAt = now]]
    /\ IF Backend = "dsql" /\ conn[c] # "free"
       THEN /\ pc' = [pc EXCEPT ![c] = "ConnWait"]
            /\ UNCHANGED conn
       ELSE /\ pc' = [pc EXCEPT ![c] = "Await"]
            /\ conn' = IF Backend = "dsql" THEN [conn EXCEPT ![c] = "driver"] ELSE conn
    /\ UNCHANGED <<net, nonceCtr, wsent, tmr>>

\* The nonce was drawn by Driver::step (client.rs:483-486) for this step; the
\* model draws one only for steps that write (nonceCtr + 1).
IssueCas(c, cmd) ==
    LET w == WriteOf(c, me[c], cmd.new.writer, cmd.expect, cmd.new, now) IN
    /\ rq' = [rq EXCEPT ![c] = [NORQ EXCEPT !.kind = "cas", !.nonce = cmd.new.writer,
                                   !.expect = cmd.expect, !.new = cmd.new, !.sentAt = now]]
    /\ nonceCtr' = nonceCtr + 1
    /\ wsent' = Append(wsent, now)
    /\ IF Backend = "dsql" /\ conn[c] # "free"
       THEN /\ pc' = [pc EXCEPT ![c] = "ConnWait"]
            /\ UNCHANGED <<conn, net>>
       ELSE /\ pc' = [pc EXCEPT ![c] = "Await"]
            /\ net' = net \cup {w}
            /\ conn' = IF Backend = "dsql" THEN [conn EXCEPT ![c] = "driver"] ELSE conn
    /\ UNCHANGED tmr

\* client.rs:602-605 + :354-358 Clock::sleep_until: sleeps max(1, t - now) ms.
IssueSleep(c, cmd) ==
    /\ pc' = [pc EXCEPT ![c] = "Sleep"]
    /\ tmr' = [tmr EXCEPT ![c] = Max(cmd.t, now + 1)]
    /\ UNCHANGED <<rq, net, nonceCtr, wsent, conn>>

\* P5 (spec P5, narrowed): a step that concludes, from a Conflict or from a
\* heartbeat's resolving read, that the lock is lost or not acquired, while
\* the store holds a write the client still tracks (its `cur` or `pending`).
P5Check(c, s, e, s2, cmd) ==
    LET concludesLoss ==
          \/ s.st = "Writing" /\ e.k = "CasConflict" /\ cmd.k # "Acquired"
          \/ s.st = "Renewing" /\ e.k = "CasConflict" /\ cmd.k = "Lost"
          \/ s.st = "RenewResolving" /\ e.k = "ReadDone" /\ cmd.k = "Lost"
        trackedLanded == \E t \in {s.cur, s.pending} : t # NOSENT /\ WrittenBy(me[c], rec, t)
    IN IF concludesLoss /\ trackedLanded THEN {"P5"} ELSE {}

\* P8 (spec P8): no request is issued while acquiring once now > deadline.
P8Check(c, cmd) ==
    IF cmd.k \in {"Read", "Cas"} /\ now > acqDl[c] THEN {"P8"} ELSE {}

\* No write of a session after release() returned or the status left Held.
NWARCheck(c, cmd) ==
    IF cmd.k = "Cas" /\ (status[c] # "Held" \/ ~LeaseAlive(c))
    THEN {"NoWriteAfterRelease"} ELSE {}

(***************************************************************************)
(* Driver actions: LockClient::acquire's drive loop (client.rs:612-628,    *)
(* :782-810) and perform (client.rs:558-608).                              *)
(***************************************************************************)

\* client.rs:620-623: one iteration of Driver::drive inside acquire: step
\* the core, then perform the command (send a request, sleep, or return).
DriverStep(c) ==
    /\ mode[c] = "acquire" /\ pc[c] = "Step"
    /\ LET res == Step(me[c], cs[c], ev[c], now, nonceCtr + 1)
           s2  == res[1]
           cmd == res[2]
       IN
       /\ cs' = [cs EXCEPT ![c] = s2]
       /\ ev' = [ev EXCEPT ![c] = NOEV]
       /\ viol' = viol \cup P5Check(c, cs[c], ev[c], s2, cmd) \cup P8Check(c, cmd)
       /\ CASE cmd.k = "Read" ->                                         \* client.rs:565-578
                 /\ IssueRead(c)
                 /\ UNCHANGED <<mode, acqDl, leaseVars, goneAt>>
            [] cmd.k = "Cas" ->                                          \* client.rs:579-601
                 /\ IssueCas(c, cmd)
                 /\ UNCHANGED <<mode, acqDl, leaseVars, goneAt>>
            [] cmd.k = "SleepUntil" ->                                   \* client.rs:602-605
                 /\ IssueSleep(c, cmd)
                 /\ UNCHANGED <<mode, acqDl, leaseVars, goneAt>>
            [] cmd.k = "Acquired" ->
                 \* client.rs:606 perform -> Ok(None); drive returns (client.rs:625);
                 \* acquire builds the Lease (client.rs:799-806, Lease::start :894-924),
                 \* which publishes s (shared.set, :904) and spawns holder_task, whose
                 \* schedule starts at the lease start (client.rs:1050-1063).
                 LET since == IF now >= s2.leaseStart THEN now - s2.leaseStart ELSE 0 IN
                 /\ mode' = [mode EXCEPT ![c] = "holder"]
                 /\ pc' = [pc EXCEPT ![c] = "HolderWait"]
                 /\ pub' = [pub EXCEPT ![c] = s2]
                 /\ status' = [status EXCEPT ![c] = "Held"]                \* client.rs:906
                 /\ app' = [app EXCEPT ![c] = "hold"]
                 /\ nextBeat' = [nextBeat EXCEPT ![c] = now + (IF POLL >= since THEN POLL - since ELSE 0)]
                 /\ guardSaved' = [guardSaved EXCEPT ![c] = [owner |-> me[c], fence |-> cmd.fence]]
                 /\ relQ' = [relQ EXCEPT ![c] = FALSE]
                 /\ reply' = [reply EXCEPT ![c] = FALSE]
                 /\ acqDl' = [acqDl EXCEPT ![c] = 0]
                 \* ghost: a new session exists, so no takeover is pending
                 /\ goneAt' = -1
                 /\ UNCHANGED <<result, rq, tmr, net, nonceCtr, wsent, conn>>
            [] OTHER ->
                 \* client.rs:807 NotAcquired -> Ok(None); client.rs:808 any other command
                 \* -> Err(Internal).  acquire returns; its Claim is dropped (client.rs:659-663).
                 /\ mode' = [mode EXCEPT ![c] = "none"]
                 /\ pc' = [pc EXCEPT ![c] = "NoSession"]
                 /\ app' = [app EXCEPT ![c] = "idle"]
                 /\ acqDl' = [acqDl EXCEPT ![c] = 0]
                 /\ UNCHANGED <<pub, status, relQ, reply, result, nextBeat, guardSaved,
                                rq, tmr, net, nonceCtr, wsent, conn, goneAt>>
    /\ UNCHANGED <<now, rec, verAt, nextOwner, me, tx, lastFenced, faults>>

\* A timer the core asked for fired (client.rs:602-605).
Wake(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Sleep" /\ now >= tmr[c]
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ ev' = [ev EXCEPT ![c] = EvWake]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, rq, acqDl, leaseVars, fencedVars, ghostVars>>

\* The backoff before a failed read is reported ends (client.rs:574-575).
BackoffDone(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Backoff" /\ now >= tmr[c]
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ ev' = [ev EXCEPT ![c] = EvReadFailed]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, rq, acqDl, leaseVars, fencedVars, ghostVars>>

\* DSQL: the request gets the store's one connection (dsql.rs:388, tokio
\* Mutex) and goes out on it.  A write is "sent" only now.
DsqlLock(c) ==
    /\ Backend = "dsql" /\ mode[c] # "none" /\ pc[c] = "ConnWait" /\ conn[c] = "free"
    /\ conn' = [conn EXCEPT ![c] = "driver"]
    /\ pc' = [pc EXCEPT ![c] = "Await"]
    /\ net' = IF rq[c].kind = "cas"
              THEN net \cup {WriteOf(c, me[c], rq[c].nonce, rq[c].expect, rq[c].new, rq[c].sentAt)}
              ELSE net
    /\ UNCHANGED <<now, rec, verAt, idVars, cs, mode, ev, rq, tmr, acqDl, leaseVars, tx, lastFenced, ghostVars>>

\* DSQL: rpc_timeout fires while the request still waits for the
\* connection (client.rs:566 / :585 drop the future, dsql.rs:388).  Nothing
\* was sent; a write is reported Unknown (client.rs:595-598), a read fails.
ConnWaitTimeout(c) ==
    /\ Backend = "dsql" /\ mode[c] # "none" /\ pc[c] = "ConnWait"
    /\ now >= rq[c].sentAt + RPC
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ IF rq[c].kind = "cas"
       THEN /\ pc' = [pc EXCEPT ![c] = "Step"]
            /\ ev' = [ev EXCEPT ![c] = EvCasUnknown]
            /\ UNCHANGED tmr
       ELSE ReadFailurePath(c)
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, acqDl, leaseVars, fencedVars, ghostVars>>

\* The store's answer reaches the driver (client.rs:565-600).  A DSQL
\* request that finished releases the mutex and keeps the connection
\* (dsql.rs:435-437).  The adapter outcome was fixed when the store executed
\* the request (StoreExec*, DsqlReread, SdkDuplicate).
Respond(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Await"
    /\ rq[c].ans.k \in {"ReadDone", "Ok", "Conflict", "Unknown"}
    /\ conn' = IF Backend = "dsql" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    \* spec 1.3: a Conflict promises the write was not applied (hypothesis E).
    \* An SDK retry of an applied PutItem is the exception A8 sanctions.
    /\ viol' = IF rq[c].kind = "cas" /\ rq[c].ans.k = "Conflict" /\ rq[c].applied /\ ~rq[c].dup
               THEN viol \cup {"ConflictImpliesNotApplied"} ELSE viol
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ ev' = [ev EXCEPT ![c] =
                CASE rq[c].ans.k = "ReadDone" -> EvReadDone(rq[c].ans.r)    \* client.rs:567-570 (check_lease passes: A2)
                  [] rq[c].ans.k = "Ok"       -> EvCasOk                    \* client.rs:586-589
                  [] rq[c].ans.k = "Conflict" -> EvCasConflict(rq[c].ans.r) \* client.rs:590-593
                  [] OTHER                    -> EvCasUnknown]              \* client.rs:595-598
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, tmr, acqDl, leaseVars, tx, lastFenced, faults, goneAt>>

\* FAULT: the request times out, or the store answers with a transient error
\* (read) or Unknown (write): client.rs:572-576, :594-598.  A write keeps
\* travelling and may still apply (it stays in `net` unless executed).  DSQL
\* discards the connection (dsql.rs:118-130 Discard).
RequestFail(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Await"
    /\ conn' = IF Backend = "dsql" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ faults' = faults \cup {"fail"}
    /\ IF rq[c].kind = "cas"
       THEN /\ pc' = [pc EXCEPT ![c] = "Step"]
            /\ ev' = [ev EXCEPT ![c] = EvCasUnknown]
            /\ UNCHANGED tmr
       ELSE ReadFailurePath(c)
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, acqDl, leaseVars, tx, lastFenced, viol, goneAt>>

\* Err(Error::Store) ends the drive (client.rs:571, :599).
DriveFails(c) ==
    IF mode[c] = "acquire"
    THEN /\ mode' = [mode EXCEPT ![c] = "none"]                         \* acquire returns Err (client.rs:795-798)
         /\ pc' = [pc EXCEPT ![c] = "NoSession"]
         /\ app' = [app EXCEPT ![c] = "idle"]
         /\ cs' = [cs EXCEPT ![c] = SIdle]
         /\ acqDl' = [acqDl EXCEPT ![c] = 0]
         /\ UNCHANGED result
    ELSE /\ pc' = [pc EXCEPT ![c] = "Teardown"]                         \* client.rs:1123 break 'session Err(e)
         /\ result' = [result EXCEPT ![c] = "Fatal"]
         /\ UNCHANGED <<mode, app, cs, acqDl>>

\* FAULT: the store answers Fatal (store.rs:23-25; dynamodb.rs FATAL_CODES,
\* decode errors; dsql.rs classify's fatal set).  A Fatal write was not applied.
StoreFatal(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Await" /\ rq[c].ans.k = "none"
    /\ net' = {w \in net : ~(rq[c].kind = "cas" /\ w.c = c /\ w.nonce = rq[c].nonce)}
    /\ conn' = IF Backend = "dsql" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ faults' = faults \cup {"fatal"}
    /\ DriveFails(c)
    /\ UNCHANGED <<now, rec, verAt, idVars, ev, tmr, pub, status, relQ, reply, nextBeat,
                   guardSaved, tx, lastFenced, viol, goneAt>>

(***************************************************************************)
(* The holder task (client.rs:1043-1169).                                  *)
(***************************************************************************)

\* Outer select, timer branch (client.rs:1072-1085).  `biased`: a due timer
\* wins over a release request.  next_beat += period, or now + period when
\* already past (missed beats are not made up).
HolderTimer(c) ==
    /\ mode[c] = "holder" /\ pc[c] = "HolderWait"
    /\ now >= nextBeat[c]
    /\ LET nb == nextBeat[c] + POLL IN
       nextBeat' = [nextBeat EXCEPT ![c] = IF nb <= now THEN now + POLL ELSE nb]
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ ev' = [ev EXCEPT ![c] = EvRenew]
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, rq, tmr, acqDl, pub, status, app, relQ, reply,
                   result, guardSaved, fencedVars, ghostVars>>

\* Outer select, release branch (client.rs:1086-1092).
HolderRecvRelease(c) ==
    /\ mode[c] = "holder" /\ pc[c] = "HolderWait"
    /\ relQ[c]
    /\ now < nextBeat[c]                                              \* client.rs:1073 biased
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ reply' = [reply EXCEPT ![c] = TRUE]                            \* client.rs:1088
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ ev' = [ev EXCEPT ![c] = EvRelease]                             \* client.rs:1089
    /\ UNCHANGED <<now, storeVars, idVars, cs, mode, rq, tmr, acqDl, pub, status, app, result,
                   nextBeat, guardSaved, fencedVars, ghostVars>>

\* Inner loop (client.rs:1097-1131): step, publish, perform.
HolderStep(c) ==
    /\ mode[c] = "holder" /\ pc[c] = "Step"
    /\ LET res == Step(me[c], cs[c], ev[c], now, nonceCtr + 1)       \* client.rs:1098
           s2  == res[1]
           cmd == res[2]
       IN
       /\ cs' = [cs EXCEPT ![c] = s2]
       /\ pub' = [pub EXCEPT ![c] = s2]                               \* client.rs:1100 shared.set(s)
       /\ ev' = [ev EXCEPT ![c] = NOEV]
       /\ viol' = viol \cup P5Check(c, cs[c], ev[c], s2, cmd) \cup NWARCheck(c, cmd)
       /\ CASE cmd.k = "Read" -> IssueRead(c) /\ UNCHANGED result     \* client.rs:1101
            [] cmd.k = "Cas" -> IssueCas(c, cmd) /\ UNCHANGED result
            [] cmd.k = "SleepUntil" -> IssueSleep(c, cmd) /\ UNCHANGED result
            [] cmd.k = "Nothing" /\ ~reply[c] ->                       \* client.rs:1126-1127 back to the outer select
                 /\ pc' = [pc EXCEPT ![c] = "HolderWait"]
                 /\ UNCHANGED <<result, rq, tmr, net, nonceCtr, wsent, conn>>
            [] OTHER ->                                                \* client.rs:1128 break 'session Ok(cmd)
                 /\ pc' = [pc EXCEPT ![c] = "Teardown"]
                 /\ result' = [result EXCEPT ![c] =
                                 IF cmd.k \in {"Lost", "Released", "Expired", "NotReleased"}
                                 THEN cmd.k ELSE "Internal"]
                 /\ UNCHANGED <<rq, tmr, net, nonceCtr, wsent, conn>>
    /\ UNCHANGED <<now, rec, verAt, nextOwner, me, mode, acqDl, status, app, relQ, reply,
                   nextBeat, guardSaved, tx, lastFenced, faults, goneAt>>

\* Inner select, release branch (client.rs:1105-1119): while a heartbeat is
\* out and perform has not finished, a release request is handed to the core.
HolderInnerRelease(c) ==
    /\ InnerReleaseReady(c)
    /\ LET res == Step(me[c], cs[c], EvRelease, now, nonceCtr + 1) IN  \* client.rs:1112
       /\ cs' = [cs EXCEPT ![c] = res[1]]
       /\ pub' = [pub EXCEPT ![c] = res[1]]                            \* client.rs:1115
       \* client.rs:1113 debug_assert_eq!(c2, Command::Nothing) (step_release_spec)
       /\ viol' = IF res[2].k = "Nothing" THEN viol ELSE viol \cup {"ReleaseStepSends"}
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ reply' = [reply EXCEPT ![c] = TRUE]                             \* client.rs:1111
    /\ UNCHANGED <<now, storeVars, idVars, pc, mode, ev, rq, tmr, acqDl, status, app, result,
                   nextBeat, guardSaved, fencedVars, faults, goneAt>>

\* Teardown (client.rs:1133-1168).  The step before already published the
\* core's Idle; here the status is published, then the reply sent.  The
\* task then returns, dropping the release receiver (and any request still
\* queued in it) and the reply sender.
HolderTeardown(c) ==
    /\ mode[c] = "holder" /\ pc[c] = "Teardown"
    /\ CASE result[c] = "Lost" ->                                      \* client.rs:1143-1148
              /\ status' = [status EXCEPT ![c] = "Lost"]
              /\ UNCHANGED pub
         [] result[c] = "Released" ->                                  \* client.rs:1149-1154
              /\ status' = [status EXCEPT ![c] = "Released"]
              /\ UNCHANGED pub
         [] result[c] = "Expired" ->                                   \* client.rs:1155-1158
              /\ pub' = [pub EXCEPT ![c] = SIdle]
              /\ status' = [status EXCEPT ![c] = "Expired"]
         [] OTHER ->                                                   \* client.rs:1133-1141 fail(): NotReleased, Fatal, Internal
              /\ pub' = [pub EXCEPT ![c] = SIdle]
              /\ status' = [status EXCEPT ![c] = "Failed"]
    /\ reply' = [reply EXCEPT ![c] = FALSE]
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ mode' = [mode EXCEPT ![c] = "none"]
    /\ pc' = [pc EXCEPT ![c] = "NoSession"]
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ nextBeat' = [nextBeat EXCEPT ![c] = 0]
    /\ goneAt' = now
    /\ UNCHANGED <<now, storeVars, idVars, ev, rq, tmr, acqDl, app, guardSaved, fencedVars, viol, faults>>

(***************************************************************************)
(* The store and the backends' outcome mapping.                            *)
(***************************************************************************)

\* The driver is still waiting for this write's answer (its first attempt).
IsCurrent(w) ==
    /\ mode[w.c] # "none" /\ pc[w.c] = "Await"
    /\ rq[w.c].kind = "cas" /\ rq[w.c].nonce = w.nonce /\ rq[w.c].ans.k = "none"

\* DynamoDB: a PutItem on the lock item while a TransactWriteItems that
\* includes it (the fenced write's ConditionCheck) is in progress fails with
\* TransactionConflictException, which is not retried (aws-sdk-dynamodb
\* put_item.rs:474-483) and which the adapter reports as Unknown
\* (dynamodb.rs:273-277).  Brief Scenario 1 / D-2.
DdbTxConflict == Backend = "ddb" /\ \E d \in Client : tx[d].open

\* dynamodb.rs:63-71 condition_failed: ALL_OLD checked with condition_holds.
CondFailed(expect, cur) ==
    IF ConditionHolds(expect, cur) THEN Ans("Unknown", ABSENT) ELSE Ans("Conflict", cur)

\* DSQL: a committed write of the lock row puts every open fenced transaction
\* in conflict; its COMMIT then aborts with 40001 (OCC, A6; dsql.rs:483-487).
MarkDirty == [d \in Client |-> IF tx[d].open THEN [tx[d] EXCEPT !.dirty = TRUE] ELSE tx[d]]

\* A sent conditional write reaches the store and is executed, at any time
\* after it was sent (late landing included: spec 1.1, brief Scenario 2).
\*   MemStore::cas_now (store.rs:108-117): applies iff version = expect.
\*   DynamoStore::cas (dynamodb.rs:236-283): PutItem with the condition;
\*     ConditionalCheckFailed carries ALL_OLD -> condition_failed.
\*   DsqlStore::cas (dsql.rs:693-753): autocommit UPDATE/INSERT; 1 row -> Ok,
\*     0 rows -> re-read on the same connection (DsqlReread).
StoreExecCas(w) ==
    /\ w \in net
    /\ LET holds   == ConditionHolds(w.expect, rec)
           applied == holds /\ ~DdbTxConflict
           ans == CASE DdbTxConflict -> Ans("Unknown", ABSENT)                       \* dynamodb.rs:273-277
                    [] Backend = "dsql" -> IF applied THEN Ans("Ok", ABSENT)           \* dsql.rs:729-730
                                           ELSE Ans("Reread", ABSENT)                  \* dsql.rs:731, :738
                    [] applied -> Ans("Ok", ABSENT)                                     \* store.rs:111-113, dynamodb.rs:262
                    [] Backend = "ddb" -> CondFailed(w.expect, rec)                     \* dynamodb.rs:264-271
                    [] OTHER -> Ans("Conflict", rec)                                    \* store.rs:114-116
       IN
       /\ net' = net \ {w}
       /\ rec' = IF applied THEN w.new ELSE rec
       /\ verAt' = IF applied THEN Append(verAt, now) ELSE verAt
       /\ viol' = IF applied /\ w.new.fence < rec.fence THEN viol \cup {"P2"} ELSE viol
       /\ tx' = IF applied /\ Backend = "dsql" THEN MarkDirty ELSE tx
       /\ rq' = IF IsCurrent(w)
                THEN [rq EXCEPT ![w.c].ans = ans, ![w.c].applied = applied]
                ELSE rq
    /\ UNCHANGED <<now, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, conn, lastFenced, faults, goneAt>>

\* FAULT (D-16): a DSQL autocommit cas commits, but the server answers with a
\* SQLSTATE other than 40001 (40003, XX000, 57014, ...).  classify calls it
\* NotApplied (dsql.rs:271-272), so the adapter re-reads (dsql.rs:732-739).
StoreExecCasPostCommitErr(w) ==
    /\ Backend = "dsql" /\ w \in net /\ IsCurrent(w)
    /\ ConditionHolds(w.expect, rec)
    /\ net' = net \ {w}
    /\ rec' = w.new
    /\ verAt' = Append(verAt, now)
    /\ viol' = IF w.new.fence < rec.fence THEN viol \cup {"P2"} ELSE viol
    /\ tx' = MarkDirty
    /\ rq' = [rq EXCEPT ![w.c].ans = Ans("Reread", ABSENT), ![w.c].applied = TRUE]
    /\ faults' = faults \cup {"pce"}
    /\ UNCHANGED <<now, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, conn, lastFenced, goneAt>>

\* FAULT: a DSQL cas statement is aborted with 40001 because a fenced
\* transaction on another connection wrote the lock row and committed first
\* (dsql.rs:262 NotApplied, then the re-read).  The write is not applied.
StoreExecCasOcc(w) ==
    /\ Backend = "dsql" /\ w \in net
    /\ \E d \in Client : tx[d].open
    /\ ConditionHolds(w.expect, rec)
    /\ net' = net \ {w}
    /\ rq' = IF IsCurrent(w) THEN [rq EXCEPT ![w.c].ans = Ans("Reread", ABSENT)] ELSE rq
    /\ faults' = faults \cup {"occ"}
    /\ UNCHANGED <<now, rec, verAt, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, fencedVars, viol, goneAt>>

\* DSQL: the re-read after a cas that did not report 1 row, on the same
\* connection, later than the statement (dsql.rs:738-744); not_applied
\* reports Unknown if the condition still holds, else Conflict (dsql.rs:174-180).
DsqlReread(c) ==
    /\ Backend = "dsql" /\ mode[c] # "none" /\ pc[c] = "Await"
    /\ rq[c].kind = "cas" /\ rq[c].ans.k = "Reread"
    /\ rq' = [rq EXCEPT ![c].ans = IF ConditionHolds(rq[c].expect, rec)
                                   THEN Ans("Unknown", ABSENT) ELSE Ans("Conflict", rec)]
    /\ UNCHANGED <<now, storeVars, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, fencedVars, ghostVars>>

\* A read executes at the store (store.rs:121-123; dynamodb.rs:210-224
\* GetItem ConsistentRead; dsql.rs:687-691, :440-478).  The answer reaches the
\* driver later (Respond), so it can be stale by then.
StoreExecRead(c) ==
    /\ mode[c] # "none" /\ pc[c] = "Await"
    /\ rq[c].kind = "read" /\ rq[c].ans.k = "none"
    /\ rq' = [rq EXCEPT ![c].ans = Ans("ReadDone", rec)]
    /\ UNCHANGED <<now, storeVars, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, fencedVars, ghostVars>>

\* FAULT (A8): the first PutItem attempt applied, its response was lost, and
\* the SDK retried; the retry fails its condition against the client's own
\* write and returns ALL_OLD (dynamodb.rs:263-271).
SdkDuplicate(c) ==
    /\ Backend = "ddb" /\ mode[c] # "none" /\ pc[c] = "Await"
    /\ rq[c].kind = "cas" /\ rq[c].ans.k = "Ok"
    /\ rq' = [rq EXCEPT ![c].ans = IF DdbTxConflict THEN Ans("Unknown", ABSENT)
                                   ELSE CondFailed(rq[c].expect, rec),
                        ![c].dup = TRUE]
    /\ faults' = faults \cup {"dup"}
    /\ UNCHANGED <<now, storeVars, idVars, cs, pc, mode, ev, tmr, acqDl, leaseVars, fencedVars, viol, goneAt>>

(***************************************************************************)
(* The application (README "Using it").                                    *)
(***************************************************************************)

\* client.acquire(key, wait) (client.rs:782-798): claim the key (KeyInUse
\* otherwise), deadline = now + wait, drive from Idle on Acquire.
AppAcquire(c) ==
    /\ app[c] = "idle" /\ mode[c] = "none" /\ now <= AcquireBy
    /\ app' = [app EXCEPT ![c] = "acquiring"]
    /\ mode' = [mode EXCEPT ![c] = "acquire"]
    /\ pc' = [pc EXCEPT ![c] = "Step"]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ acqDl' = [acqDl EXCEPT ![c] = now + WAIT]
    /\ ev' = [ev EXCEPT ![c] = EvAcquire(now + WAIT)]
    /\ status' = [status EXCEPT ![c] = "None"]
    /\ UNCHANGED <<now, storeVars, idVars, rq, tmr, pub, relQ, reply, result, nextBeat, guardSaved,
                   fencedVars, ghostVars>>

\* The application drops the acquire future at an await (README:111-114,
\* client.rs:773-778): the Claim is freed; a write in flight keeps going.
AppCancelAcquire(c) ==
    /\ app[c] = "acquiring" /\ mode[c] = "acquire"
    /\ pc[c] \in {"Await", "ConnWait", "Sleep", "Backoff"}
    /\ app' = [app EXCEPT ![c] = "idle"]
    /\ mode' = [mode EXCEPT ![c] = "none"]
    /\ pc' = [pc EXCEPT ![c] = "NoSession"]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ acqDl' = [acqDl EXCEPT ![c] = 0]
    /\ conn' = IF Backend = "dsql" /\ conn[c] = "driver" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    /\ faults' = faults \cup {"cancel"}
    /\ UNCHANGED <<now, storeVars, idVars, ev, pub, status, relQ, reply, result, nextBeat,
                   guardSaved, tx, lastFenced, viol, goneAt>>

\* lease.release() (client.rs:988-1012).  With the task running the request
\* goes into the channel; with the task gone, the result comes from the status
\* (Held there is Error::Internal, D-9).
AppRelease(c) ==
    /\ app[c] = "hold"
    /\ IF TaskAlive(c)
       THEN /\ relQ' = [relQ EXCEPT ![c] = TRUE]                     \* client.rs:990
            /\ app' = [app EXCEPT ![c] = "releasing"]
            /\ UNCHANGED <<status, pub, viol>>
       ELSE /\ app' = [app EXCEPT ![c] = "idle"]                      \* client.rs:995-1011; the Lease is consumed
            /\ status' = [status EXCEPT ![c] = "None"]
            /\ pub' = [pub EXCEPT ![c] = SIdle]
            /\ viol' = IF status[c] = "Held" THEN viol \cup {"ReleaseInternal"} ELSE viol
            /\ UNCHANGED relQ
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, reply, result, nextBeat, guardSaved,
                   fencedVars, faults, goneAt>>

\* release() returns once the task replied or went away (client.rs:991-1011);
\* then the Lease is dropped and its Claim freed.
AppReleaseDone(c) ==
    /\ app[c] = "releasing" /\ ~TaskAlive(c)
    /\ app' = [app EXCEPT ![c] = "idle"]
    /\ status' = [status EXCEPT ![c] = "None"]
    /\ pub' = [pub EXCEPT ![c] = SIdle]
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ viol' = IF status[c] = "Held" THEN viol \cup {"ReleaseInternal"} ELSE viol
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, reply, result, nextBeat, guardSaved,
                   fencedVars, faults, goneAt>>

\* Dropping a Lease (or a release() future) (client.rs:1026-1030): the Claim
\* is freed at once (client.rs:659-663) and the task aborted at its next
\* await.  A task in the middle of a poll with an event in hand finishes the
\* poll: one more step, whose write (if any) is sent (brief section 3.3).
AppDrop(c) ==
    /\ LeaseAlive(c)
    /\ app' = [app EXCEPT ![c] = "idle"]
    /\ status' = [status EXCEPT ![c] = "None"]
    /\ pub' = [pub EXCEPT ![c] = SIdle]
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ reply' = [reply EXCEPT ![c] = FALSE]
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ nextBeat' = [nextBeat EXCEPT ![c] = 0]
    /\ mode' = [mode EXCEPT ![c] = "none"]
    /\ pc' = [pc EXCEPT ![c] = "NoSession"]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ ev' = [ev EXCEPT ![c] = NOEV]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ conn' = IF Backend = "dsql" /\ conn[c] = "driver" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    /\ goneAt' = IF TaskAlive(c) THEN now ELSE goneAt
    /\ faults' = faults \cup {"drop"}
    /\ \/ UNCHANGED <<net, nonceCtr, wsent>>
       \/ /\ TaskAlive(c) /\ pc[c] = "Step"
          /\ LET res == Step(me[c], cs[c], ev[c], now, nonceCtr + 1)
                 cmd == res[2]
             IN /\ cmd.k = "Cas"
                /\ Backend = "dsql" => conn[c] = "free"
                /\ net' = net \cup {WriteOf(c, me[c], cmd.new.writer, cmd.expect, cmd.new, now)}
                /\ nonceCtr' = nonceCtr + 1
                /\ wsent' = Append(wsent, now)
    /\ UNCHANGED <<now, rec, verAt, nextOwner, me, acqDl, guardSaved, tx, lastFenced, viol>>

\* FAULT (spec 1.1): the client process crashes and restarts with no memory
\* and a fresh owner id (LockClient::new, client.rs:674-676).  Records persist
\* and writes in flight may still land.  A DSQL fenced transaction dies with
\* its connection; a DynamoDB TransactWriteItems already sent still runs.
Crash(c) ==
    /\ nextOwner' = nextOwner + 1
    /\ me' = [me EXCEPT ![c] = nextOwner + 1]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ pc' = [pc EXCEPT ![c] = "NoSession"]
    /\ mode' = [mode EXCEPT ![c] = "none"]
    /\ ev' = [ev EXCEPT ![c] = NOEV]
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ acqDl' = [acqDl EXCEPT ![c] = 0]
    /\ pub' = [pub EXCEPT ![c] = SIdle]
    /\ status' = [status EXCEPT ![c] = "None"]
    /\ app' = [app EXCEPT ![c] = "idle"]
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ reply' = [reply EXCEPT ![c] = FALSE]
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ nextBeat' = [nextBeat EXCEPT ![c] = 0]
    /\ guardSaved' = [guardSaved EXCEPT ![c] = NOGUARD]
    /\ conn' = [conn EXCEPT ![c] = "free"]
    /\ tx' = IF Backend = "ddb" THEN tx ELSE [tx EXCEPT ![c] = NOTX]
    /\ goneAt' = IF TaskAlive(c) THEN now ELSE goneAt
    /\ faults' = faults \cup {"crash"}
    /\ UNCHANGED <<now, storeVars, nonceCtr, wsent, lastFenced, viol>>

\* FAULT (D-9 trigger): the holder task ends without publishing anything (a
\* panicking Store future or fenced closure, or the runtime shutting down while
\* the Lease lives).  holder_task has no unwind/cancel path that publishes.
TaskDeath(c) ==
    /\ TaskAlive(c)
    /\ mode' = [mode EXCEPT ![c] = "none"]
    /\ pc' = [pc EXCEPT ![c] = "NoSession"]
    /\ cs' = [cs EXCEPT ![c] = SIdle]
    /\ rq' = [rq EXCEPT ![c] = NORQ]
    /\ ev' = [ev EXCEPT ![c] = NOEV]
    /\ tmr' = [tmr EXCEPT ![c] = 0]
    /\ result' = [result EXCEPT ![c] = "none"]
    /\ reply' = [reply EXCEPT ![c] = FALSE]
    /\ relQ' = [relQ EXCEPT ![c] = FALSE]
    /\ nextBeat' = [nextBeat EXCEPT ![c] = 0]
    /\ conn' = IF Backend = "dsql" /\ conn[c] = "driver" THEN [conn EXCEPT ![c] = "free"] ELSE conn
    /\ goneAt' = now
    /\ faults' = faults \cup {"death"}
    /\ UNCHANGED <<now, storeVars, idVars, acqDl, pub, status, app, guardSaved, tx, lastFenced, viol>>

(***************************************************************************)
(* Fenced writes (spec 3.5; README "Relying on the lock").                 *)
(***************************************************************************)

\* lease.guard() (client.rs:950-957): Some while the published state names a
\* session.  With FencedAfterEnd the application may also keep using the guard
\* it got before the session ended (README:160-161: "the store decides").
CurrentGuard(c) ==
    IF LeaseAlive(c) /\ FenceOf(pub[c]) # 0
    THEN [owner |-> me[c], fence |-> FenceOf(pub[c])] ELSE NOGUARD
UsableGuard(c) ==
    IF CurrentGuard(c) # NOGUARD THEN CurrentGuard(c)
    ELSE IF FencedAfterEnd THEN guardSaved[c] ELSE NOGUARD

\* The store-side check (spec 1.3, 3.5): owner, fence, not released.
GuardHolds(g) == rec # ABSENT /\ rec.owner = g.owner /\ rec.fence = g.fence /\ ~rec.released

\* P3 at the commit instant: the store names the guard's session, and the
\* fences of committed fenced writes never decrease.
P3Commit(g) == IF GuardHolds(g) /\ g.fence >= lastFenced THEN {} ELSE {"P3"}

\* Ghost (Phase 3): a fenced call started while the client's holder task is
\* not running: its Lease was dropped, its session ended, or its task died,
\* so the application is acting with the guard of a session nobody renews.
\* README "Holding": "Stop acting on the lock when it leaves Held"; P9's
\* premise is a holder that crashed.  Only TakeoverWithinBound reads it.
NoTaskMark(c) == IF TaskAlive(c) THEN faults ELSE faults \cup {"fencedNoTask"}

\* Ghost (Phase 3): README "Relying on the lock" (DSQL) and dsql.rs:494-500 ask
\* for fenced transactions "well under rpc_timeout", because a fenced call
\* holds the store's one connection.  A DSQL fenced call that has held it
\* for rpc_timeout or longer is outside that rule: LongFenced while it runs,
\* "fencedLong" once it ended.  Only HealthyHolderKeepsLease reads them.
LongMark(c) == IF now >= tx[c].since + RPC THEN faults \cup {"fencedLong"} ELSE faults
LongFenced == \E d \in Client : tx[d].locked /\ now >= tx[d].since + RPC

\* MemStore::fenced (store.rs:97-105): check and apply under the store mutex.
MemFenced(c) ==
    /\ Backend = "mem"
    /\ UsableGuard(c) # NOGUARD
    /\ LET g == UsableGuard(c) IN
       IF GuardHolds(g)
       THEN /\ lastFenced' = g.fence                                   \* Some(f()): applied
            /\ viol' = viol \cup P3Commit(g)
       ELSE UNCHANGED <<lastFenced, viol>>                              \* None: rejected
    /\ faults' = NoTaskMark(c)
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, conn, tx, goneAt>>

\* DynamoStore::fenced (dynamodb.rs:139-179): TransactWriteItems with a
\* ConditionCheck on the lock item reaches DynamoDB and is in progress.
DynamoFencedBegin(c) ==
    /\ Backend = "ddb" /\ ~tx[c].open
    /\ UsableGuard(c) # NOGUARD
    /\ tx' = [tx EXCEPT ![c] = [NOTX EXCEPT !.open = TRUE, !.owner = UsableGuard(c).owner,
                                            !.fence = UsableGuard(c).fence, !.since = now]]
    /\ faults' = NoTaskMark(c)
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, conn, lastFenced, viol, goneAt>>

\* The transaction commits: the ConditionCheck is evaluated (no write to the
\* item can land meanwhile: DdbTxConflict).  Applied, or Rejected when the
\* first cancellation reason is ConditionalCheckFailed (dynamodb.rs:180-192).
\* It runs at DynamoDB even if the client process has crashed.
DynamoFencedCommit(c) ==
    /\ Backend = "ddb" /\ tx[c].open
    /\ LET g == [owner |-> tx[c].owner, fence |-> tx[c].fence] IN
       IF GuardHolds(g)
       THEN /\ lastFenced' = g.fence
            /\ viol' = viol \cup P3Commit(g)
       ELSE UNCHANGED <<lastFenced, viol>>
    /\ tx' = [tx EXCEPT ![c] = NOTX]
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, conn, faults, goneAt>>

\* DsqlStore::fenced_inner (dsql.rs:547-552): `with_conn` takes the store's
\* one connection (dsql.rs:388) before anything is sent, and keeps it until
\* the call returns: through BEGIN and the lock-row UPDATE, and through the
\* ROLLBACK when that UPDATE matches no row.  The guard is the one the
\* application passed.  A driver request issued meanwhile waits (ConnWait).
\* `since` is the start of the whole call, which FENCED_MAX bounds (TxDue).
DsqlFencedLock(c) ==
    /\ Backend = "dsql" /\ ~tx[c].locked /\ conn[c] = "free"
    \* dsql.rs:45, :388: tokio::sync::Mutex grants the lock in request order,
    \* so a fenced call that arrives while the driver already waits for the
    \* connection queues behind it.
    /\ pc[c] # "ConnWait"
    /\ UsableGuard(c) # NOGUARD
    /\ tx' = [tx EXCEPT ![c] = [NOTX EXCEPT !.locked = TRUE, !.owner = UsableGuard(c).owner,
                                            !.fence = UsableGuard(c).fence, !.since = now]]
    /\ conn' = [conn EXCEPT ![c] = "fenced"]
    /\ faults' = NoTaskMark(c)
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, lastFenced, viol, goneAt>>

\* dsql.rs:553-568: BEGIN, then UPDATE lock SET writer = writer WHERE key,
\* owner, fence, released = false.  1 row -> the lock row is in the
\* transaction's write set; the transaction is open and keeps the
\* connection.  0 rows -> ROLLBACK -> Rejected; the connection is released
\* (with_conn returns).
DsqlFencedBegin(c) ==
    /\ Backend = "dsql" /\ tx[c].locked /\ ~tx[c].open
    /\ IF GuardHolds([owner |-> tx[c].owner, fence |-> tx[c].fence])
       THEN /\ tx' = [tx EXCEPT ![c].open = TRUE]
            /\ UNCHANGED conn
       ELSE /\ tx' = [tx EXCEPT ![c] = NOTX]
            /\ conn' = [conn EXCEPT ![c] = "free"]
    /\ faults' = IF ~GuardHolds([owner |-> tx[c].owner, fence |-> tx[c].fence])
                 THEN LongMark(c) ELSE faults
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, lastFenced, viol, goneAt>>

\* COMMIT (dsql.rs:569-588, commit_failure :299-307): 40001 if the lock row
\* was written since BEGIN (-> Retry), else Applied.  Its own lock-row write
\* conflicts with other open transactions.  The connection is released.
DsqlFencedCommit(c) ==
    /\ Backend = "dsql" /\ tx[c].open
    /\ IF tx[c].dirty
       THEN /\ tx' = [tx EXCEPT ![c] = NOTX]
            /\ UNCHANGED <<lastFenced, viol>>
       ELSE LET g == [owner |-> tx[c].owner, fence |-> tx[c].fence] IN
            /\ lastFenced' = g.fence
            /\ viol' = viol \cup P3Commit(g)
            /\ tx' = [d \in Client |-> IF d = c THEN NOTX
                                       ELSE IF tx[d].open THEN [tx[d] EXCEPT !.dirty = TRUE]
                                       ELSE tx[d]]
    /\ conn' = [conn EXCEPT ![c] = "free"]
    /\ faults' = LongMark(c)
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, goneAt>>

\* FAULT (D-4): a fenced call whose statement or COMMIT response is lost on
\* a half-open connection; fenced has no timeout (dsql.rs:501-507), so it
\* stays open (and on DSQL keeps the connection) for as long as it likes.
\* On DSQL the lost response can also be the lock-row UPDATE's.
FencedStall(c) ==
    /\ tx[c].open \/ tx[c].locked
    /\ ~tx[c].stalled
    /\ tx' = [tx EXCEPT ![c].stalled = TRUE]
    /\ faults' = faults \cup {"stall"}
    /\ UNCHANGED <<now, storeVars, idVars, drvVars, leaseVars, conn, lastFenced, viol, goneAt>>

(***************************************************************************)
(* Time.                                                                   *)
(***************************************************************************)

\* When each piece of pending work becomes due: an event in hand is stepped
\* at once; timers fire on time; a request is resolved by its rpc_timeout
\* (tokio::time::timeout, client.rs:566/:585); a ready select branch runs.
DriverDue(c) ==
    IF mode[c] = "none" THEN Infinity
    ELSE IF InnerReleaseReady(c) THEN now
    ELSE CASE pc[c] \in {"Step", "Teardown"} -> now
           [] pc[c] \in {"Sleep", "Backoff"} -> tmr[c]
           [] pc[c] = "HolderWait" -> IF relQ[c] THEN now ELSE nextBeat[c]
           [] pc[c] = "Await" -> rq[c].sentAt + RPC
           [] pc[c] = "ConnWait" -> IF conn[c] = "free" THEN now ELSE rq[c].sentAt + RPC
           [] OTHER -> Infinity
AppDue(c) == IF app[c] = "releasing" /\ ~TaskAlive(c) THEN now ELSE Infinity
TxDue(c) == IF (tx[c].open \/ tx[c].locked) /\ ~tx[c].stalled THEN tx[c].since + FENCED_MAX ELSE Infinity
\* StoreTimely: every sent write is executed within rpc_timeout of its send.
NetDue == IF StoreTimely THEN {w.sentAt + RPC : w \in net} ELSE {}
NextDue == SetMin({DriverDue(c) : c \in Client} \cup {AppDue(c) : c \in Client}
                  \cup {TxDue(c) : c \in Client} \cup NetDue \cup {Infinity})

\* Time passes up to the next due point (TickTo is also what the trace spec
\* uses to jump to the next logged time).  No code counterpart: the passage of
\* time.  The due points are the driver's tokio timers: sleep_until
\* (client.rs:354-358, :603), the backoff sleep (:554), rpc_timeout
\* (:566, :585) and the heartbeat timer (:1074).
TickTo(t) ==
    /\ now < t /\ t <= NextDue
    /\ now' = t
    /\ UNCHANGED <<storeVars, idVars, drvVars, leaseVars, fencedVars, ghostVars>>

Tick == now < MaxTime /\ TickTo(now + 1)

\* FAULT (spec 1.1, brief 3.3): a client pause / late scheduling: time passes
\* although some work is due (missed heartbeats are not made up).
PausedTick ==
    /\ now < MaxTime /\ NextDue <= now
    /\ now' = now + 1
    /\ faults' = faults \cup {"pause"}
    /\ UNCHANGED <<storeVars, idVars, drvVars, leaseVars, fencedVars, viol, goneAt>>

(***************************************************************************)
(* Specification.                                                          *)
(***************************************************************************)
Init ==
    /\ now = 0
    /\ rec = ABSENT
    /\ net = {}
    /\ verAt = <<>>
    /\ nonceCtr = 0
    /\ nextOwner = CHOOSE m \in Client : \A x \in Client : x <= m
    /\ me = [c \in Client |-> c]
    /\ wsent = <<>>
    /\ cs = [c \in Client |-> SIdle]
    /\ pc = [c \in Client |-> "NoSession"]
    /\ mode = [c \in Client |-> "none"]
    /\ ev = [c \in Client |-> NOEV]
    /\ rq = [c \in Client |-> NORQ]
    /\ tmr = [c \in Client |-> 0]
    /\ acqDl = [c \in Client |-> 0]
    /\ pub = [c \in Client |-> SIdle]
    /\ status = [c \in Client |-> "None"]
    /\ app = [c \in Client |-> "idle"]
    /\ relQ = [c \in Client |-> FALSE]
    /\ reply = [c \in Client |-> FALSE]
    /\ result = [c \in Client |-> "none"]
    /\ nextBeat = [c \in Client |-> 0]
    /\ conn = [c \in Client |-> "free"]
    /\ tx = [c \in Client |-> NOTX]
    /\ guardSaved = [c \in Client |-> NOGUARD]
    /\ lastFenced = 0
    /\ viol = {}
    /\ faults = {}
    /\ goneAt = -1

\* Every non-fault action of client c's processes (application, acquire's
\* drive loop, holder task) and the store's handling of its requests.
ClientStep(c) ==
    \/ AppAcquire(c) \/ DriverStep(c) \/ Wake(c) \/ BackoffDone(c)
    \/ DsqlLock(c) \/ ConnWaitTimeout(c) \/ StoreExecRead(c) \/ DsqlReread(c) \/ Respond(c)
    \/ HolderTimer(c) \/ HolderRecvRelease(c) \/ HolderStep(c) \/ HolderInnerRelease(c)
    \/ HolderTeardown(c)
    \/ AppRelease(c) \/ AppReleaseDone(c) \/ AppDrop(c)
    \/ MemFenced(c) \/ DynamoFencedBegin(c) \/ DynamoFencedCommit(c)
    \/ DsqlFencedLock(c) \/ DsqlFencedBegin(c) \/ DsqlFencedCommit(c)

ClientFault(c) ==
    \/ RequestFail(c) \/ StoreFatal(c) \/ AppCancelAcquire(c) \/ Crash(c) \/ TaskDeath(c)
    \/ SdkDuplicate(c) \/ FencedStall(c)

Next ==
    \/ \E c \in Client : ClientStep(c) \/ ClientFault(c)
    \/ \E w \in net : StoreExecCas(w) \/ StoreExecCasPostCommitErr(w) \/ StoreExecCasOcc(w)
    \/ Tick
    \/ PausedTick

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties.  Brief section 5 names; "viol" tags are recorded by the     *)
(* action at the moment the property is decided.                            *)
(***************************************************************************)

\* --- Standard protocol safety (spec section 2) ---------------------------

\* P1: no two clients with a live Lease judge it valid at the same time
\* (Lease::is_valid, client.rs:942-945, on the published state).
MutualExclusion ==
    \A c1, c2 \in Client :
        c1 # c2 => ~(/\ LeaseAlive(c1) /\ IsValid(pub[c1], now)
                     /\ LeaseAlive(c2) /\ IsValid(pub[c2], now))

\* P2: the store's fence never decreases (checked at every applied write),
\* and no client holds a fence the store has not reached.
FenceMonotonic ==
    /\ "P2" \notin viol
    /\ \A c \in Client : (LeaseAlive(c) /\ pub[c].st \in HolderStates) => pub[c].fence <= rec.fence

\* P3: every committed fenced write matched the store's (owner, fence,
\* not released) when it committed, and committed fences never decrease.
FencedOrdered == "P3" \notin viol

\* P4 (owner_only): a heartbeat or release write in flight that the store
\* would apply (version = expect) is by the store's owner, at its fence.
\* Heartbeat/release writes keep the fence: new.fence # new.version.
OwnerOnly ==
    \A w \in net :
        (/\ w.expect # NOVER /\ w.new.fence # w.new.version
         /\ rec # ABSENT /\ rec.version = w.expect)
          => (rec.owner = w.owner /\ rec.fence = w.new.fence)

\* P5 (narrowed): see P5Check.
NoSpuriousLoss == "P5" \notin viol

\* P7, holder side: if the store names c's session, c's lease start is no
\* later than the send time of the write that produced the store's record.
LeaseFromSend ==
    \A c \in Client :
        (/\ cs[c].st \in HolderStates
         /\ rec # ABSENT /\ rec.owner = me[c] /\ rec.fence = cs[c].fence /\ ~rec.released
         /\ rec.writer \in 1..Len(wsent))
          => cs[c].leaseStart <= wsent[rec.writer]

\* P7, waiter side: a waiter's timer for a version starts no earlier than
\* the time the store created that version.
WaiterFromReceive ==
    \A c \in Client :
        LET o == CASE cs[c].st = "Waiting" -> cs[c].obs
                   [] cs[c].st = "Reading" -> cs[c].prev
                   [] OTHER -> NOOBS
        IN (o.version > 0 /\ o.version <= Len(verAt)) => o.at >= verAt[o.version]

\* P8: no request is issued while acquiring past the deadline, and (with no
\* pause) acquire returns by deadline + rpc_timeout.
AcquireDeadline ==
    /\ "P8" \notin viol
    /\ ("pause" \notin faults) =>
          \A c \in Client : mode[c] = "acquire" => now <= acqDl[c] + RPC

\* --- Extension invariants (Scenarios) -----------------------------------

\* Scenario 3 / D-16: spec 1.3 "Conflict means the write was definitely not
\* applied" (hypothesis E), at the adapter boundary.  SDK retries (A8) are
\* excluded: they are the sanctioned exception.
ConflictImpliesNotApplied == "ConflictImpliesNotApplied" \notin viol

\* Scenario 1 / D-2: with a healthy store (StoreTimely), no injected fault,
\* no pause and no crash, a holder that has not asked to release keeps a
\* valid lease while its status is Held, and never ends Lost/Expired/Failed.
\* Phase 3 (Case A): runs in which a DSQL fenced call held the connection for
\* rpc_timeout or longer (LongFenced, "fencedLong") are outside the
\* documented rule and excluded; DynamoDB transactions are not affected.
HealthFaults == {"fail", "fatal", "crash", "drop", "cancel", "death", "pause",
                 "dup", "pce", "occ", "stall", "fencedLong"}
HealthyHolderKeepsLease ==
    (StoreTimely /\ faults \cap HealthFaults = {} /\ ~LongFenced) =>
        \A c \in Client :
            /\ (app[c] = "hold" /\ status[c] = "Held" /\ pub[c].st \in HolderStates)
                  => IsValid(pub[c], now)
            /\ status[c] \in {"None", "Held", "Released"}

\* Scenario 4: once the status left Held, the Lease gives no guard and is
\* not valid (README:131-137).
StatusSessionConsistency ==
    \A c \in Client :
        (LeaseAlive(c) /\ status[c] \notin {"Held", "None"})
            => (FenceOf(pub[c]) = 0 /\ ~IsValid(pub[c], now))

\* Scenario 4: a Lease's status never returns to Held (temporal).
StatusNeverReturnsToHeld ==
    [][\A c \in Client : status[c] \notin {"Held", "None"} => status'[c] \in {status[c], "None"}]_vars

\* Scenario 4: no write of a session after release() returned or its status
\* left Held (README:204 "stop acting on the lock").
NoWriteAfterRelease == "NoWriteAfterRelease" \notin viol

\* Scenario 4 / README:906-908: a release taken while a heartbeat is out is
\* handed to the core at once (its release flag), and that step sends nothing.
ReleaseHandoff ==
    /\ "ReleaseStepSends" \notin viol
    /\ \A c \in Client :
          (TaskAlive(c) /\ reply[c] /\ cs[c].st \in {"Renewing", "RenewResolving"}) => cs[c].release

\* Scenario 4 / D-9: wait_lost (client.rs:963-971) returns at once when the
\* status sender is gone; it must not return Held.  Likewise release() must
\* not end in Error::Internal.
WaitLostReturnsOnEnd ==
    /\ \A c \in Client : (LeaseAlive(c) /\ ~TaskAlive(c)) => status[c] # "Held"
    /\ "ReleaseInternal" \notin viol

\* Scenario 1 (waiter side, MC-5), spec P9 composed bound (spec.md:269-277):
\* after the last holder session stopped renewing, a single waiter acquires
\* within LEASE + POLL + 4 * RPC (read in flight included), given a timely
\* store and no injected fault.  A bounded-time safety property, as P9 is
\* stated.  P9's premise is a holder that crashed: runs in which a client
\* starts a fenced call while its holder task is not running ("fencedNoTask",
\* NoTaskMark) are outside it (Phase 3, Case A; spec/changelog.md).
TBOUND == LEASE + POLL + 4 * RPC
TakeoverFaults == {"fail", "fatal", "pause", "dup", "pce", "occ", "stall", "cancel",
                   "fencedNoTask"}
TakeoverWithinBound ==
    (StoreTimely /\ faults \cap TakeoverFaults = {} /\ goneAt >= 0) =>
        \A w \in Client :
            (mode[w] = "acquire" /\ \A d \in Client \ {w} : mode[d] # "acquire")
                => now <= Max(goneAt, acqDl[w] - WAIT) + TBOUND

\* Liveness form (MC_hunt_s1_takeover_live.cfg): once a holder session has
\* ended while a client acquires, the acquire eventually returns (acquired,
\* or given up at its deadline).
TakeoverPremise == goneAt >= 0 /\ \E w \in Client : mode[w] = "acquire"
NoTakeoverPremise == ~TakeoverPremise
TakeoverLive == TakeoverPremise ~> (\A w \in Client : mode[w] # "acquire")

\* --- Structural invariants ----------------------------------------------

StateNames == {"Idle", "Reading", "Waiting", "Writing", "Resolving",
               "Holding", "Renewing", "RenewResolving", "Releasing"}
TypeOK ==
    /\ now \in 0..MaxTime
    /\ rec.version \in Nat /\ rec.fence \in Nat /\ rec.released \in BOOLEAN
    /\ nonceCtr \in Nat /\ nonceCtr = Len(wsent)
    /\ \A c \in Client :
          /\ cs[c].st \in StateNames /\ pub[c].st \in StateNames
          /\ pc[c] \in {"NoSession", "Step", "Await", "ConnWait", "Sleep", "Backoff",
                        "HolderWait", "Teardown"}
          /\ mode[c] \in {"none", "acquire", "holder"}
          /\ app[c] \in {"idle", "acquiring", "hold", "releasing"}
          /\ status[c] \in {"None", "Held", "Lost", "Failed", "Expired", "Released"}
          /\ conn[c] \in {"free", "driver", "fenced"}
          /\ relQ[c] \in BOOLEAN /\ reply[c] \in BOOLEAN
          /\ rq[c].kind \in {"none", "read", "cas"}
          /\ rq[c].ans.k \in {"none", "ReadDone", "Ok", "Conflict", "Unknown", "Reread"}
          /\ result[c] \in {"none", "Lost", "Released", "Expired", "NotReleased", "Fatal", "Internal"}
          /\ ev[c].k \in {"None", "Acquire", "ReadDone", "ReadFailed", "CasOk", "CasConflict",
                          "CasUnknown", "Wake", "Renew", "Release"}

\* The driver's bookkeeping agrees with itself.
DriverConsistency ==
    \A c \in Client :
        /\ (mode[c] = "none") <=> (pc[c] = "NoSession")
        /\ (mode[c] = "acquire") <=> (app[c] = "acquiring")
        /\ mode[c] = "holder" => LeaseAlive(c)
        /\ pc[c] \in {"HolderWait", "Teardown"} => mode[c] = "holder"
        /\ (pc[c] \in {"Await", "ConnWait"}) <=> (rq[c].kind # "none")
        /\ (pc[c] = "Step") <=> (ev[c] # NOEV)
        /\ TaskAlive(c) => pub[c] = cs[c]
        /\ (reply[c] \/ relQ[c]) => app[c] = "releasing"
        /\ status[c] # "None" => LeaseAlive(c)

\* DSQL: the connection is held by the driver exactly while it awaits a
\* request on it, and by a fenced call exactly while one runs (locked); a
\* transaction is open only inside such a call.
ConnConsistency ==
    Backend = "dsql" =>
        \A c \in Client :
            /\ (conn[c] = "driver") <=> (pc[c] = "Await")
            /\ (conn[c] = "fenced") <=> tx[c].locked
            /\ tx[c].open => tx[c].locked

\* Writes in flight are well formed (lib.rs: version = expect + 1, the
\* nonce is the writer); versions are created one at a time.
NetWellFormed ==
    /\ \A w \in net :
          /\ w.nonce \in 1..nonceCtr /\ w.new.writer = w.nonce
          /\ w.new.version = (IF w.expect = NOVER THEN 1 ELSE w.expect + 1)
    /\ rec.version = Len(verAt)

\* Model-sanity witnesses (expected to be violated: shows the behaviour is
\* reachable).  Not checked as safety properties.
WitnessNoHeartbeat == ~\E c \in Client : pub[c].st = "Holding" /\ pub[c].version > pub[c].fence
WitnessNoTakeover == ~\E c \in Client : LeaseAlive(c) /\ pub[c].st \in HolderStates /\ pub[c].fence >= 2
WitnessNoRelease == ~\E c \in Client : status[c] = "Released"

=============================================================================
