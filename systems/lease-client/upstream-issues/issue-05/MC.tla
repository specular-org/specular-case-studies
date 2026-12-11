--------------------------------- MODULE MC ---------------------------------
(***************************************************************************)
(* Model-checking wrapper for base.tla.                                    *)
(*                                                                         *)
(* Counters bound the workload (calls callers start) and the faults.       *)
(* Reactive actions (driver and holder steps, the store processing a       *)
(* request, a delayed write landing, the connect task, time) are never     *)
(* bounded.  Every counter is checked and incremented on the same          *)
(* transition.                                                             *)
(*                                                                         *)
(* No VIEW: the counters decide which faults are still possible, so        *)
(* projecting them away would merge states with different futures.         *)
(***************************************************************************)
EXTENDS base

CONSTANTS
    \* workload
    MaxAcquireLimit,      \* acquire calls
    MaxStatusLimit,       \* Lease::status calls
    MaxWaitLostLimit,     \* Lease::wait_lost calls
    MaxReleaseLimit,      \* Lease::release calls
    MaxFencedLimit,       \* fenced calls
    \* store and network faults
    MaxDelayLimit,        \* DelayRequest
    MaxLoseLimit,         \* LoseResponse
    MaxRejectLimit,       \* StoreRejectOther
    MaxReadFailLimit,     \* StoreFailRead
    MaxFatalLimit,        \* StoreAnswerFatal, FencedAnswerFatal
    MaxSdkLimit,          \* SdkAttemptLost, FencedAttemptLost
    MaxFencedFaultLimit,  \* FencedAnswerRetry, FencedAnswerUnknown (DynamoDB);
                          \* FencedStmtError, FencedCommitError (DSQL)
    \* client-side faults and early ends
    MaxDieLimit,          \* HolderDies (panic in the task, runtime shutdown)
    MaxCancelLimit,       \* CancelAcquire, CancelRelease, CancelFenced
    MaxLeaseDropLimit,    \* LeaseDrop
    MaxCrashLimit,        \* Crash
    \* DSQL connection faults
    MaxConnFailLimit,     \* ConnectFail
    MaxConnStallLimit,    \* ConnectStall
    MaxConnCloseLimit,    \* ServerCloseConn
    MaxWireStallLimit     \* WireStall

VARIABLE cnt      \* how often each bounded action has happened

mc_vars == <<vars, cnt>>

Lim == [acquire |-> MaxAcquireLimit, status |-> MaxStatusLimit,
        waitlost |-> MaxWaitLostLimit, release |-> MaxReleaseLimit,
        fenced |-> MaxFencedLimit,
        delay |-> MaxDelayLimit, lose |-> MaxLoseLimit, reject |-> MaxRejectLimit,
        readfail |-> MaxReadFailLimit, fatal |-> MaxFatalLimit, sdk |-> MaxSdkLimit,
        fencedfault |-> MaxFencedFaultLimit,
        die |-> MaxDieLimit, cancel |-> MaxCancelLimit, leasedrop |-> MaxLeaseDropLimit,
        crash |-> MaxCrashLimit,
        connfail |-> MaxConnFailLimit, connstall |-> MaxConnStallLimit,
        connclose |-> MaxConnCloseLimit, wirestall |-> MaxWireStallLimit]

Can(f)  == cnt[f] < Lim[f]
Bump(f) == cnt' = [cnt EXCEPT ![f] = @ + 1]

----------------------------------------------------------------------------
\* Workload: calls a caller starts

MCAcquireStart(c, k, w) == Can("acquire") /\ AcquireStart(c, k, w) /\ Bump("acquire")
MCStatusBegin(t, s)     == Can("status") /\ StatusBegin(t, s) /\ Bump("status")
MCWaitLostBegin(t, s)   == Can("waitlost") /\ WaitLostBegin(t, s) /\ Bump("waitlost")
MCReleaseReserve(t, s)  == Can("release") /\ ReleaseReserve(t, s) /\ Bump("release")
MCFencedCall(t, s)      == Can("fenced") /\ FencedCall(t, s) /\ Bump("fenced")

Workload ==
    \/ \E c \in Client, k \in Key, w \in AcquireWaits : MCAcquireStart(c, k, w)
    \/ \E t \in Thread, s \in Sess :
          \/ MCStatusBegin(t, s) \/ MCWaitLostBegin(t, s)
          \/ MCReleaseReserve(t, s) \/ MCFencedCall(t, s)

----------------------------------------------------------------------------
\* Faults

MCDelayRequest(s)      == Can("delay") /\ DelayRequest(s) /\ Bump("delay")
MCLoseResponse(s)      == Can("lose") /\ LoseResponse(s) /\ Bump("lose")
MCStoreRejectOther(s)  == Can("reject") /\ StoreRejectOther(s) /\ Bump("reject")
MCStoreFailRead(s)     == Can("readfail") /\ StoreFailRead(s) /\ Bump("readfail")
MCStoreAnswerFatal(s)  == Can("fatal") /\ StoreAnswerFatal(s) /\ Bump("fatal")
MCSdkAttemptLost(s)    == Can("sdk") /\ SdkAttemptLost(s) /\ Bump("sdk")
MCHolderDies(s)        == Can("die") /\ HolderDies(s) /\ Bump("die")
MCCancelAcquire(s)     == Can("cancel") /\ CancelAcquire(s) /\ Bump("cancel")
MCLeaseDrop(s)         == Can("leasedrop") /\ LeaseDrop(s) /\ Bump("leasedrop")

MCFencedAttemptLost(t)   == Can("sdk") /\ FencedAttemptLost(t) /\ Bump("sdk")
MCFencedAnswerFatal(t)   == Can("fatal") /\ FencedAnswerFatal(t) /\ Bump("fatal")
MCFencedAnswerRetry(t)   == Can("fencedfault") /\ FencedAnswerRetry(t) /\ Bump("fencedfault")
MCFencedAnswerUnknown(t) == Can("fencedfault") /\ FencedAnswerUnknown(t) /\ Bump("fencedfault")
MCFencedStmtError(t, how) ==
    Can("fencedfault") /\ FencedStmtError(t, how) /\ Bump("fencedfault")
MCFencedCommitError(t, drop) ==
    Can("fencedfault") /\ FencedCommitError(t, drop) /\ Bump("fencedfault")
MCWireStall(t)           == Can("wirestall") /\ WireStall(t) /\ Bump("wirestall")
MCCancelRelease(t)       == Can("cancel") /\ CancelRelease(t) /\ Bump("cancel")
MCCancelFenced(t)        == Can("cancel") /\ CancelFenced(t) /\ Bump("cancel")

MCConnectFail(c)     == Can("connfail") /\ ConnectFail(c) /\ Bump("connfail")
MCConnectStall(c)    == Can("connstall") /\ ConnectStall(c) /\ Bump("connstall")
MCServerCloseConn(c) == Can("connclose") /\ ServerCloseConn(c) /\ Bump("connclose")
MCCrash(c)           == Can("crash") /\ Crash(c) /\ Bump("crash")

Faults ==
    \/ \E s \in Sess :
          \/ MCDelayRequest(s) \/ MCLoseResponse(s) \/ MCStoreRejectOther(s)
          \/ MCStoreFailRead(s) \/ MCStoreAnswerFatal(s) \/ MCSdkAttemptLost(s)
          \/ MCHolderDies(s) \/ MCCancelAcquire(s) \/ MCLeaseDrop(s)
    \/ \E t \in Thread :
          \/ MCFencedAttemptLost(t) \/ MCFencedAnswerFatal(t) \/ MCFencedAnswerRetry(t)
          \/ MCFencedAnswerUnknown(t) \/ MCWireStall(t) \/ MCCancelRelease(t)
          \/ MCCancelFenced(t) \/ \E drop \in BOOLEAN : MCFencedCommitError(t, drop)
          \/ \E how \in {"Retry", "Unknown", "Fatal"} : MCFencedStmtError(t, how)
    \/ \E c \in Client :
          \/ MCConnectFail(c) \/ MCConnectStall(c) \/ MCServerCloseConn(c) \/ MCCrash(c)

----------------------------------------------------------------------------
\* Reactive steps (never bounded).  One wrapper per base action, so that a
\* counterexample names the step taken.

MCTick == Tick /\ UNCHANGED cnt

\* Driver::perform / ConnSlot::with_conn steps of a session
MCDrvPerformDone(s)    == DrvPerformDone(s) /\ UNCHANGED cnt
MCDrvPerformTimeout(s) == DrvPerformTimeout(s) /\ UNCHANGED cnt
MCDrvBackoffDone(s)    == DrvBackoffDone(s) /\ UNCHANGED cnt
MCDrvWake(s)           == DrvWake(s) /\ UNCHANGED cnt
MCSlotProceedDrv(s)    == SlotProceedDrv(s) /\ UNCHANGED cnt
MCSlotConnectedDrv(s)  == SlotConnectedDrv(s) /\ UNCHANGED cnt
\* holder_task steps of a session
MCHolderInit(s)             == HolderInit(s) /\ UNCHANGED cnt
MCHolderBeat(s)             == HolderBeat(s) /\ UNCHANGED cnt
MCHolderRecvRelease(s)      == HolderRecvRelease(s) /\ UNCHANGED cnt
MCHolderRecvReleaseInner(s) == HolderRecvReleaseInner(s) /\ UNCHANGED cnt
MCHolderExitStep(s)         == HolderExitStep(s) /\ UNCHANGED cnt

\* An acquire future or a holder task takes its next step.
SessProc(s) ==
    \/ MCDrvPerformDone(s) \/ MCDrvPerformTimeout(s) \/ MCDrvBackoffDone(s) \/ MCDrvWake(s)
    \/ MCSlotProceedDrv(s) \/ MCSlotConnectedDrv(s)
    \/ MCHolderInit(s) \/ MCHolderBeat(s) \/ MCHolderRecvRelease(s)
    \/ MCHolderRecvReleaseInner(s) \/ MCHolderExitStep(s)

MCStoreApply(s)             == StoreApply(s) /\ UNCHANGED cnt
MCStoreReadBack(s)          == StoreReadBack(s) /\ UNCHANGED cnt
MCStoreRejectTxnConflict(s) == StoreRejectTxnConflict(s) /\ UNCHANGED cnt

\* The store processes a request of session s.
StoreProc(s) == MCStoreApply(s) \/ MCStoreReadBack(s) \/ MCStoreRejectTxnConflict(s)

MCStatusFinish(t)         == StatusFinish(t) /\ UNCHANGED cnt
MCWaitLostChanged(t)      == WaitLostChanged(t) /\ UNCHANGED cnt
MCWaitLostCheck(t)        == WaitLostCheck(t) /\ UNCHANGED cnt
MCWaitLostStatusWatch(t)  == WaitLostStatusWatch(t) /\ UNCHANGED cnt
MCWaitLostStatusFinish(t) == WaitLostStatusFinish(t) /\ UNCHANGED cnt
MCReleasePush(t)          == ReleasePush(t) /\ UNCHANGED cnt
MCReleaseAwait(t)         == ReleaseAwait(t) /\ UNCHANGED cnt
MCReleaseFbWatch(t)       == ReleaseFbWatch(t) /\ UNCHANGED cnt
MCReleaseFbFinish(t)      == ReleaseFbFinish(t) /\ UNCHANGED cnt
MCReleaseFbTerminal(t)    == ReleaseFbTerminal(t) /\ UNCHANGED cnt
MCFencedSend(t)           == FencedSend(t) /\ UNCHANGED cnt
MCFencedCommit(t)         == FencedCommit(t) /\ UNCHANGED cnt
MCFencedMutexTimeout(t)   == FencedMutexTimeout(t) /\ UNCHANGED cnt
MCFencedSlotProceed(t)    == FencedSlotProceed(t) /\ UNCHANGED cnt
MCFencedSlotConnected(t)  == FencedSlotConnected(t) /\ UNCHANGED cnt
MCFencedTxnLockRow(t)     == FencedTxnLockRow(t) /\ UNCHANGED cnt
MCFencedTxnCommit(t)      == FencedTxnCommit(t) /\ UNCHANGED cnt

\* A caller thread goes on with the call it is in.
ThreadProc(t) ==
    \/ MCStatusFinish(t)
    \/ MCWaitLostChanged(t) \/ MCWaitLostCheck(t) \/ MCWaitLostStatusWatch(t)
    \/ MCWaitLostStatusFinish(t)
    \/ MCReleasePush(t) \/ MCReleaseAwait(t) \/ MCReleaseFbWatch(t) \/ MCReleaseFbFinish(t)
    \/ MCReleaseFbTerminal(t)
    \/ MCFencedSend(t) \/ MCFencedCommit(t) \/ MCFencedMutexTimeout(t)
    \/ MCFencedSlotProceed(t) \/ MCFencedSlotConnected(t) \/ MCFencedTxnLockRow(t)
    \/ MCFencedTxnCommit(t)

\* The connect task of client c finishes.
ConnProc(c) == ConnectDone(c) /\ UNCHANGED cnt

\* A write whose caller stopped waiting lands.
MCOrphanApply == \E o \in orphans : OrphanApply(o) /\ UNCHANGED cnt

MCInit == Init /\ cnt = [f \in DOMAIN Lim |-> 0]

MCNext ==
    \/ MCTick
    \/ \E s \in Sess : SessProc(s) \/ StoreProc(s)
    \/ \E t \in Thread : ThreadProc(t)
    \/ \E c \in Client : ConnProc(c)
    \/ MCOrphanApply
    \/ Workload
    \/ Faults

MCSpec == MCInit /\ [][MCNext]_mc_vars

----------------------------------------------------------------------------
\* Symmetry.  Keys and threads are interchangeable; clients are too when
\* PromptClients is all of Client or empty (and likewise PromptThreads).

SymKeysThreads == Permutations(Key) \cup Permutations(Thread)
SymKeys        == Permutations(Key)
SymAll         == Permutations(Client) \cup Permutations(Key) \cup Permutations(Thread)

----------------------------------------------------------------------------
\* Liveness (references/liveness-pattern.md)

\* Weak fairness per process on its non-fault steps:
\*  - a holder task is spawned on the runtime (client.rs:921) and "always
\*    polled" (await-audit notes, client.rs:987, 1012-1015); an acquire future
\*    is polled by its caller (the properties are about polled calls);
\*  - a healthy store processes a request it received (docs/spec.md 1.3);
\*  - a caller thread that is inside a call keeps polling it (the properties
\*    say "a call that is polled");
\*  - the connect runs in its own spawned task (conn_slot.rs:180).
\* No fairness on faults, on calls being started, on delayed writes landing,
\* or on time passing.
Fairness ==
    /\ \A s \in Sess : WF_mc_vars(SessProc(s))
    /\ \A s \in Sess : WF_mc_vars(StoreProc(s))
    /\ \A t \in Thread : WF_mc_vars(ThreadProc(t))
    /\ \A c \in Client : WF_mc_vars(ConnProc(c))

LiveSpec == MCSpec /\ Fairness

\* Premise checks for a passing liveness run: use as INVARIANT (no PROPERTY)
\* in the same cfg; TLC must report it violated.
NoReleaseCallInv == \A t \in Thread : thr[t].op # "release"
NoFencedCallInv  == \A t \in Thread : thr[t].op # "fenced"
NoConnectingInv  == \A c \in Client : slot[c].st # "Connecting"

=============================================================================
