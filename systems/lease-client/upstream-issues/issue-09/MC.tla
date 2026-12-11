--------------------------------- MODULE MC ---------------------------------
(***************************************************************************)
(* Model-checking wrapper for base.tla (lease-client).                     *)
(*                                                                         *)
(* Counter-bounded (they introduce nondeterminism):                        *)
(*   faults   RequestFail, StoreFatal, Crash, TaskDeath, PausedTick,      *)
(*            SdkDuplicate, StoreExecCasPostCommitErr, StoreExecCasOcc,    *)
(*            FencedStall, AppCancelAcquire                                *)
(*   caller   AppAcquire (per client), AppDrop, AppRelease, fenced-write   *)
(*            starts (MemFenced / DynamoFencedBegin / DsqlFencedLock)      *)
(* Unbounded (they react to existing state): the core and driver steps,   *)
(* timers, responses, store execution, the holder task's select branches   *)
(* and teardown, fenced commits, release completion, Tick.                 *)
(***************************************************************************)
EXTENDS base

lc == INSTANCE base

CONSTANTS
    MaxFail,          \* RequestFail: timeouts, transient read errors, Unknown answers
    MaxFatal,         \* StoreFatal
    MaxCrash,         \* Crash (process crash and restart)
    MaxDrop,          \* AppDrop (Lease dropped without release)
    MaxCancel,        \* AppCancelAcquire
    MaxDeath,         \* TaskDeath (D-9 trigger)
    MaxPause,         \* PausedTick
    MaxDup,           \* SdkDuplicate (DynamoDB SDK retry of an applied PutItem)
    MaxPostCommitErr, \* StoreExecCasPostCommitErr (DSQL, D-16)
    MaxOcc,           \* StoreExecCasOcc (DSQL 40001 against an open fenced transaction)
    MaxStall,         \* FencedStall (D-4)
    MaxFenced,        \* fenced writes started, all clients (workload)
    MaxAcquire,       \* acquire calls per client (workload)
    MaxRelease,       \* release calls, all clients (workload)
    MaxNonce          \* writes sent (state constraint)

VARIABLE fc

mcVars == <<vars, fc>>

MCInit ==
    /\ Init
    /\ fc = [fail |-> 0, fatal |-> 0, crash |-> 0, drop |-> 0, cancel |-> 0, death |-> 0,
             pause |-> 0, dup |-> 0, pce |-> 0, occ |-> 0, stall |-> 0, fenced |-> 0,
             release |-> 0, acq |-> [c \in Client |-> 0]]

\* ---- Counter-bounded wrappers ----
MCRequestFail(c) ==
    /\ fc.fail < MaxFail /\ RequestFail(c) /\ fc' = [fc EXCEPT !.fail = @ + 1]
MCStoreFatal(c) ==
    /\ fc.fatal < MaxFatal /\ StoreFatal(c) /\ fc' = [fc EXCEPT !.fatal = @ + 1]
MCCrash(c) ==
    /\ fc.crash < MaxCrash /\ Crash(c) /\ fc' = [fc EXCEPT !.crash = @ + 1]
MCAppDrop(c) ==
    /\ fc.drop < MaxDrop /\ AppDrop(c) /\ fc' = [fc EXCEPT !.drop = @ + 1]
MCAppCancelAcquire(c) ==
    /\ fc.cancel < MaxCancel /\ AppCancelAcquire(c) /\ fc' = [fc EXCEPT !.cancel = @ + 1]
MCTaskDeath(c) ==
    /\ fc.death < MaxDeath /\ TaskDeath(c) /\ fc' = [fc EXCEPT !.death = @ + 1]
MCPausedTick ==
    /\ fc.pause < MaxPause /\ PausedTick /\ fc' = [fc EXCEPT !.pause = @ + 1]
MCSdkDuplicate(c) ==
    /\ fc.dup < MaxDup /\ SdkDuplicate(c) /\ fc' = [fc EXCEPT !.dup = @ + 1]
MCStoreExecCasPostCommitErr(w) ==
    /\ fc.pce < MaxPostCommitErr /\ StoreExecCasPostCommitErr(w) /\ fc' = [fc EXCEPT !.pce = @ + 1]
MCStoreExecCasOcc(w) ==
    /\ fc.occ < MaxOcc /\ StoreExecCasOcc(w) /\ fc' = [fc EXCEPT !.occ = @ + 1]
MCFencedStall(c) ==
    /\ fc.stall < MaxStall /\ FencedStall(c) /\ fc' = [fc EXCEPT !.stall = @ + 1]
MCAppAcquire(c) ==
    /\ fc.acq[c] < MaxAcquire /\ AppAcquire(c) /\ fc' = [fc EXCEPT !.acq[c] = @ + 1]
MCAppRelease(c) ==
    /\ fc.release < MaxRelease /\ AppRelease(c) /\ fc' = [fc EXCEPT !.release = @ + 1]
MCFencedStart(c) ==
    /\ fc.fenced < MaxFenced
    /\ MemFenced(c) \/ DynamoFencedBegin(c) \/ DsqlFencedLock(c)
    /\ fc' = [fc EXCEPT !.fenced = @ + 1]

\* ---- Unbounded (reactive) actions of one client's processes ----
\* (driver loop, holder task, store handling of its requests, fenced commits,
\* completion of release()).
ClientProgress(c) ==
    \/ DriverStep(c) \/ Wake(c) \/ BackoffDone(c)
    \/ DsqlLock(c) \/ ConnWaitTimeout(c) \/ StoreExecRead(c) \/ DsqlReread(c) \/ Respond(c)
    \/ HolderTimer(c) \/ HolderRecvRelease(c) \/ HolderStep(c) \/ HolderInnerRelease(c)
    \/ HolderTeardown(c)
    \/ AppReleaseDone(c)
    \/ DynamoFencedCommit(c) \/ DsqlFencedBegin(c) \/ DsqlFencedCommit(c)

MCNext ==
    \/ \E c \in Client :
          \/ ClientProgress(c) /\ UNCHANGED fc
          \/ MCAppAcquire(c) \/ MCAppRelease(c) \/ MCAppDrop(c) \/ MCFencedStart(c)
          \/ MCRequestFail(c) \/ MCStoreFatal(c) \/ MCCrash(c) \/ MCAppCancelAcquire(c)
          \/ MCTaskDeath(c) \/ MCSdkDuplicate(c) \/ MCFencedStall(c)
    \/ \E w \in net :
          \/ StoreExecCas(w) /\ UNCHANGED fc
          \/ MCStoreExecCasPostCommitErr(w) \/ MCStoreExecCasOcc(w)
    \/ Tick /\ UNCHANGED fc
    \/ MCPausedTick

MCSpec == MCInit /\ [][MCNext]_mcVars

\* ---- Liveness: fairness justified by the implementation ----
\* Each client's tasks are tokio tasks that run whenever they are woken: the
\* acquire future is driven by its caller (client.rs:612-628), the holder
\* task by the runtime (client.rs:907-913, :1043-1169).  The store answers
\* (StoreTimely premise).  tokio's timers advance time (Tick).  No fairness
\* on faults or on the application's own calls.
StoreProgress == \E w \in net : StoreExecCas(w)
Fairness ==
    /\ \A c \in Client : WF_mcVars(ClientProgress(c) /\ UNCHANGED fc)
    /\ WF_mcVars(StoreProgress /\ UNCHANGED fc)
    /\ WF_mcVars(Tick /\ UNCHANGED fc)
LiveSpec == MCSpec /\ Fairness

\* ---- Oracle check (Phase 3): P9's stated bound, lease + poll + 2 rpc, which
\* spec.md (P9) says the composed behaviour can exceed by one or two rpc.  Used
\* only by MC_hunt_s1_takeover_oraclecheck.cfg (TBOUND <- MCStatedTBOUND) to show
\* the revised TakeoverWithinBound can still be violated.
MCStatedTBOUND == LEASE + POLL + 2 * RPC

\* ---- State-space control ----
MCConstraint == nonceCtr <= MaxNonce
\* Counters are bookkeeping; the kinds of fault used stay visible in `faults`.
MCView == vars

=============================================================================
