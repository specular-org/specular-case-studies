--------------------------------- MODULE MC ---------------------------------
(***************************************************************************)
(* Model checking wrapper for base.tla (lease-client async driver).        *)
(*                                                                         *)
(* Bounded (they introduce nondeterminism; one counter each, checked and   *)
(* incremented on the same step):                                          *)
(*   store faults: Unknown / Transient / Fatal answers; a future taking    *)
(*     its rpc_timeout (the store did not answer in time);                 *)
(*   caller cancellation: dropping an acquire future, a Lease or a         *)
(*     release() future; a runtime shutting down under a renewal task;     *)
(*   rival activity: reads, takeovers, renewals, releases;                 *)
(*   caller workload: LockClient::read calls, fenced writes, wait_lost     *)
(*     returns, release() calls (one acquire per session slot by           *)
(*     construction).                                                      *)
(* Not bounded (reactive): every acquire-future and renewal-task step, the *)
(* store linearizing a request and giving a normal answer, a late write    *)
(* landing, the rival noticing it lost, time (bounded by MaxTime).         *)
(* Poll gaps need no wrapper: the caller polls through actions that carry  *)
(* no fairness, so time can pass while a future is ready.                  *)
(*                                                                         *)
(* One deviation from base, for state space only: MCTaskWake polls a task  *)
(* only when something it waits on is ready.  A spurious poll yields at    *)
(* once without sending; the abort window it would open is the same one a *)
(* ready poll opens.                                                       *)
(*                                                                         *)
(* Each base action has a named wrapper so counterexamples name it.        *)
(***************************************************************************)
EXTENDS base

\* Original (un-overridden) definitions, for wrappers.
b == INSTANCE base

CONSTANTS
    MaxStoreUnknown,    \* cas answered Unknown
    MaxStoreTransient,  \* read answered Transient
    MaxStoreFatal,      \* read or cas answered Fatal
    MaxTimeouts,        \* a future takes its rpc_timeout (answer lost or late)
    MaxDropAcquire,     \* the caller drops an acquire future at an await
    MaxDropLease,       \* the caller drops a Lease or a release() future
    MaxShutdown,        \* a runtime running a renewal task shuts down
    MaxRivalRead,
    MaxRivalTakeover,
    MaxRivalRenew,
    MaxRivalRelease,
    MaxReads,           \* LockClient::read calls
    MaxFenced,          \* fenced writes with guard()
    MaxWaitLost,        \* wait_lost() returns observed
    MaxReleaseCalls,    \* release() calls (at most one per Lease)
    ReleaseSlack,       \* liveness cfg only: release() is called at least this long before MaxTime
    PromptRuntime       \* liveness cfg only: time does not pass while a renewal task has a ready step

VARIABLE fc

mcVars == <<vars, fc>>

FcZero == [unknown |-> 0, transient |-> 0, fatal |-> 0, timeout |-> 0,
           dropAcq |-> 0, dropLease |-> 0, shutdown |-> 0,
           rRead |-> 0, rTake |-> 0, rRenew |-> 0, rRel |-> 0,
           reads |-> 0, fenced |-> 0, waitLost |-> 0, rel |-> 0]

Inc(f) == fc' = [fc EXCEPT ![f] = @ + 1]
Under(f, m) == fc[f] < m

-----------------------------------------------------------------------------
\* ---- Caller: acquire future (reactive steps unbounded) ---------------------

MCCallAcquire(s, k, w)   == b!CallAcquire(s, k, w) /\ UNCHANGED fc
MCAcquireReadDone(s)     == b!AcquireReadDone(s) /\ UNCHANGED fc
MCAcquireReadFatal(s)    == b!AcquireReadFatal(s) /\ UNCHANGED fc
MCAcquireBackoffDone(s)  == b!AcquireBackoffDone(s) /\ UNCHANGED fc
MCAcquireCasOk(s)        == b!AcquireCasOk(s) /\ UNCHANGED fc
MCAcquireCasConflict(s)  == b!AcquireCasConflict(s) /\ UNCHANGED fc
MCAcquireCasFatal(s)     == b!AcquireCasFatal(s) /\ UNCHANGED fc
MCAcquireWake(s)         == b!AcquireWake(s) /\ UNCHANGED fc
\* A timeout is a store that did not answer in time: bounded.
MCAcquireReadFailed(s, via) ==
    IF via = "timeout"
    THEN Under("timeout", MaxTimeouts) /\ b!AcquireReadFailed(s, via) /\ Inc("timeout")
    ELSE b!AcquireReadFailed(s, via) /\ UNCHANGED fc
MCAcquireCasUnknown(s, via) ==
    IF via = "timeout"
    THEN Under("timeout", MaxTimeouts) /\ b!AcquireCasUnknown(s, via) /\ Inc("timeout")
    ELSE b!AcquireCasUnknown(s, via) /\ UNCHANGED fc
MCDropAcquire(s) == Under("dropAcq", MaxDropAcquire) /\ b!DropAcquire(s) /\ Inc("dropAcq")

\* ---- Caller: the Lease ----------------------------------------------------

MCDropLease(s) == Under("dropLease", MaxDropLease) /\ b!DropLease(s) /\ Inc("dropLease")
MCDropReleaseFuture(s) ==
    Under("dropLease", MaxDropLease) /\ b!DropReleaseFuture(s) /\ Inc("dropLease")
\* release() is called early enough to finish before time runs out (liveness
\* cfg; ReleaseSlack = 0 elsewhere).
MCCallRelease(s) ==
    /\ Under("rel", MaxReleaseCalls)
    /\ now + ReleaseSlack <= MaxTime
    /\ b!CallRelease(s)
    /\ Inc("rel")
MCReleaseReturn(s) == b!ReleaseReturn(s) /\ UNCHANGED fc
MCWaitLostReturn(s) == Under("waitLost", MaxWaitLost) /\ b!WaitLostReturn(s) /\ Inc("waitLost")
MCFencedWrite(s) == Under("fenced", MaxFenced) /\ b!FencedWrite(s) /\ Inc("fenced")

\* ---- Caller: LockClient::read ---------------------------------------------

MCCallRead(k) == Under("reads", MaxReads) /\ b!CallRead(k) /\ Inc("reads")
MCReadReturn(via) ==
    IF via = "timeout"
    THEN Under("timeout", MaxTimeouts) /\ b!ReadReturn(via) /\ Inc("timeout")
    ELSE b!ReadReturn(via) /\ UNCHANGED fc
MCDropRead == b!DropRead /\ UNCHANGED fc

\* ---- Renewal task ---------------------------------------------------------

MCTaskWake(s) == TaskReadyInPoll(s) /\ b!TaskWake(s) /\ UNCHANGED fc     \* see header
MCTaskYield(s)                 == b!TaskYield(s) /\ UNCHANGED fc
MCTaskCancel(s)                == b!TaskCancel(s) /\ UNCHANGED fc
MCTaskStart(s)                 == b!TaskStart(s) /\ UNCHANGED fc
MCTaskHeartbeatTimer(s)        == b!TaskHeartbeatTimer(s) /\ UNCHANGED fc
MCTaskReleaseRequestOuter(s)   == b!TaskReleaseRequestOuter(s) /\ UNCHANGED fc
MCTaskLeaseGone(s)             == b!TaskLeaseGone(s) /\ UNCHANGED fc
MCTaskCasOk(s)                 == b!TaskCasOk(s) /\ UNCHANGED fc
MCTaskCasConflict(s)           == b!TaskCasConflict(s) /\ UNCHANGED fc
MCTaskCasFatal(s)              == b!TaskCasFatal(s) /\ UNCHANGED fc
MCTaskReadDone(s)              == b!TaskReadDone(s) /\ UNCHANGED fc
MCTaskReadFatal(s)             == b!TaskReadFatal(s) /\ UNCHANGED fc
MCTaskBackoffDone(s)           == b!TaskBackoffDone(s) /\ UNCHANGED fc
MCTaskReleaseRequestInner(s)   == b!TaskReleaseRequestInner(s) /\ UNCHANGED fc
MCTaskReleaseChannelClosed(s)  == b!TaskReleaseChannelClosed(s) /\ UNCHANGED fc
MCTaskCasUnknown(s, via) ==
    IF via = "timeout"
    THEN Under("timeout", MaxTimeouts) /\ b!TaskCasUnknown(s, via) /\ Inc("timeout")
    ELSE b!TaskCasUnknown(s, via) /\ UNCHANGED fc
MCTaskReadFailed(s, via) ==
    IF via = "timeout"
    THEN Under("timeout", MaxTimeouts) /\ b!TaskReadFailed(s, via) /\ Inc("timeout")
    ELSE b!TaskReadFailed(s, via) /\ UNCHANGED fc

MCRuntimeShutdown(s) == Under("shutdown", MaxShutdown) /\ b!RuntimeShutdown(s) /\ Inc("shutdown")

\* ---- Store -----------------------------------------------------------------

MCStoreLinearize(sl) == b!StoreLinearize(sl) /\ UNCHANGED fc
MCStoreAnswer(sl, a) ==
    CASE a = "unknown"   -> Under("unknown", MaxStoreUnknown) /\ b!StoreAnswer(sl, a) /\ Inc("unknown")
      [] a = "transient" -> Under("transient", MaxStoreTransient) /\ b!StoreAnswer(sl, a) /\ Inc("transient")
      [] a = "fatal"     -> Under("fatal", MaxStoreFatal) /\ b!StoreAnswer(sl, a) /\ Inc("fatal")
      [] OTHER           -> b!StoreAnswer(sl, a) /\ UNCHANGED fc
\* Quantified over keys (a constant set) so counterexamples name the step.
MCStoreApplyOrphan(k) == \E o \in orphans : o.key = k /\ b!StoreApplyOrphan(o) /\ UNCHANGED fc

\* ---- Rival -----------------------------------------------------------------

MCRivalRead(k)     == Under("rRead", MaxRivalRead) /\ b!RivalRead(k) /\ Inc("rRead")
MCRivalTakeover(k) == Under("rTake", MaxRivalTakeover) /\ b!RivalTakeover(k) /\ Inc("rTake")
MCRivalRenew(k)    == Under("rRenew", MaxRivalRenew) /\ b!RivalRenew(k) /\ Inc("rRenew")
MCRivalRelease(k)  == Under("rRel", MaxRivalRelease) /\ b!RivalRelease(k) /\ Inc("rRel")
MCRivalLost(k)     == b!RivalLost(k) /\ UNCHANGED fc

\* ---- Time ------------------------------------------------------------------

\* With PromptRuntime (liveness cfg only) the runtime polls a ready renewal
\* task, and the caller a ready release() future, before the clock moves on,
\* as tokio's paused clock auto-advances only when every task is idle.
\* Store answers are not prompt: the clock moves while a request is out, so
\* timeouts still fire.
RuntimeIdle ==
    \A s \in Sessions :
        /\ ~task[s].midPoll
        /\ (task[s].st \in AliveSt /\ ~task[s].abortReq) => ~TaskReadyInPoll(s)
        /\ relf[s] = "waiting" => ~(lease[s].reply # "none" \/ task[s].st \in {"Done", "Dead"})
MCTick == (PromptRuntime => RuntimeIdle) /\ b!Tick /\ UNCHANGED fc

-----------------------------------------------------------------------------
MCCallerNext ==
    \/ \E s \in Sessions, k \in Keys, w \in AcquireWaits : MCCallAcquire(s, k, w)
    \/ \E s \in Sessions :
          \/ MCAcquireReadDone(s) \/ MCAcquireReadFatal(s) \/ MCAcquireBackoffDone(s)
          \/ MCAcquireCasOk(s) \/ MCAcquireCasConflict(s) \/ MCAcquireCasFatal(s)
          \/ MCAcquireWake(s)
          \/ \E via \in ViaChoices : MCAcquireReadFailed(s, via) \/ MCAcquireCasUnknown(s, via)
          \/ MCDropAcquire(s)
          \/ MCDropLease(s) \/ MCCallRelease(s) \/ MCReleaseReturn(s) \/ MCDropReleaseFuture(s)
          \/ MCWaitLostReturn(s) \/ MCFencedWrite(s)
    \/ \E k \in Keys : MCCallRead(k)
    \/ \E via \in {"rec", "fatal", "transient", "timeout"} : MCReadReturn(via)
    \/ MCDropRead

MCTaskNext(s) ==
    \/ MCTaskWake(s) \/ MCTaskYield(s) \/ MCTaskCancel(s)
    \/ MCTaskStart(s) \/ MCTaskHeartbeatTimer(s) \/ MCTaskReleaseRequestOuter(s)
    \/ MCTaskLeaseGone(s)
    \/ MCTaskCasOk(s) \/ MCTaskCasConflict(s) \/ MCTaskCasFatal(s)
    \/ MCTaskReadDone(s) \/ MCTaskReadFatal(s) \/ MCTaskBackoffDone(s)
    \/ \E via \in ViaChoices : MCTaskCasUnknown(s, via) \/ MCTaskReadFailed(s, via)
    \/ MCTaskReleaseRequestInner(s) \/ MCTaskReleaseChannelClosed(s)

MCStoreNext ==
    \/ \E sl \in Slots : MCStoreLinearize(sl)
    \/ \E sl \in Slots, a \in Answers : MCStoreAnswer(sl, a)
    \/ \E k \in Keys : MCStoreApplyOrphan(k)

MCRivalNext ==
    \E k \in Keys :
        \/ MCRivalRead(k) \/ MCRivalTakeover(k) \/ MCRivalRenew(k) \/ MCRivalRelease(k)
        \/ MCRivalLost(k)

MCNext ==
    \/ MCCallerNext
    \/ \E s \in Sessions : MCTaskNext(s) \/ MCRuntimeShutdown(s)
    \/ MCStoreNext
    \/ MCRivalNext
    \/ MCTick

MCInit == Init /\ fc = FcZero

MCSpec == MCInit /\ [][MCNext]_mcVars

-----------------------------------------------------------------------------
\* State space control.
StateConstraint == StateBound

\* Hunting filter (guide: filter an already-analysed counterexample with a
\* state constraint): the caller polls every acquire future whenever it is
\* ready, so no poll gap (D-1) occurs; what remains is reachable with a
\* prompt caller (D-2).
PromptCaller == \A s \in Sessions : ~acq[s].gap
StateConstraintPromptCaller == StateBound /\ PromptCaller

\* Sessions are interchangeable slots, keys interchangeable names.
Symmetry == Permutations(Sessions) \cup Permutations(Keys)

\* The view leaves out the fault counters (mc-spec-pattern): states that
\* differ only in how much of the fault budget they used are merged.
ModelView == vars

-----------------------------------------------------------------------------
(***************************************************************************)
(* Liveness (brief section 5 ReleaseReturns; liveness-pattern.md).          *)
(*                                                                         *)
(* Fairness, from what the implementation guarantees:                      *)
(*  - each renewal task: weak fairness on all its non-fault steps.  tokio  *)
(*    polls a woken task (its timer, the store future or the channel woke  *)
(*    it) and the poll runs to its yield (client.rs:1072-1131);            *)
(*  - the store eventually answers a renewal task's request: lost and      *)
(*    failed answers are the bounded faults (faults stop), and a timeout   *)
(*    counts against MaxTimeouts;                                          *)
(*  - time advances (Tick): timers and rpc_timeout fire (client.rs:566,    *)
(*    585, 1074);                                                          *)
(*  - the caller polls the release() future it awaits (README:23           *)
(*    `lease.release().await`).                                             *)
(* No fairness on the rival, on the acquire future, on drops or shutdown.  *)
(* The liveness cfg sets PromptRuntime (see RuntimeIdle) and ReleaseSlack  *)
(* so that bounded time does not stop a release that would finish.         *)
(***************************************************************************)
TaskFairSteps(s) ==
    \/ MCTaskWake(s) \/ MCTaskYield(s) \/ MCTaskCancel(s)
    \/ MCTaskStart(s) \/ MCTaskHeartbeatTimer(s) \/ MCTaskReleaseRequestOuter(s)
    \/ MCTaskLeaseGone(s)
    \/ MCTaskCasOk(s) \/ MCTaskCasConflict(s) \/ MCTaskCasFatal(s)
    \/ MCTaskReadDone(s) \/ MCTaskReadFatal(s) \/ MCTaskBackoffDone(s)
    \/ \E via \in ViaChoices : MCTaskCasUnknown(s, via) \/ MCTaskReadFailed(s, via)
    \/ MCTaskReleaseRequestInner(s) \/ MCTaskReleaseChannelClosed(s)

StoreServes(s) ==
    \/ MCStoreLinearize(TaskSlot(s))
    \/ \E a \in {"rec", "ok", "conflict"} : MCStoreAnswer(TaskSlot(s), a)

Fairness ==
    /\ \A s \in Sessions : WF_mcVars(TaskFairSteps(s))
    /\ \A s \in Sessions : WF_mcVars(StoreServes(s))
    /\ \A s \in Sessions : WF_mcVars(MCReleaseReturn(s))
    /\ WF_mcVars(MCTick)

LiveSpec == MCSpec /\ Fairness

\* A release() that has been called eventually returns (or is dropped).
ReleaseReturns == \A s \in Sessions : relf[s] = "waiting" ~> relf[s] # "waiting"

\* Premise check for ReleaseReturns: run the liveness cfg with this as an
\* INVARIANT instead of the PROPERTY; TLC must report it violated, or the
\* liveness result is vacuous.
NoReleaseCalled == \A s \in Sessions : relf[s] # "waiting"

=============================================================================
