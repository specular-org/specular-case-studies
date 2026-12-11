--------------------------------- MODULE MC ---------------------------------
(***************************************************************************)
(* Model-checking wrapper for base.tla (lease-client @ e45b920).           *)
(*                                                                         *)
(* Bounded: every action that introduces non-determinism the code does not *)
(* control (DynamoDB / network faults, SDK construction failures, caller   *)
(* cancellation and starvation, task panics, runtime shutdown) and the     *)
(* application's own choices that end a Lease (drop, release). Not        *)
(* bounded: the reactive steps (store processing, SDK attempt handling,    *)
(* timeouts, every driver / holder / release step, the app's fenced        *)
(* writes beyond MaxAppTries). Time is bounded by MaxTime.                  *)
(***************************************************************************)
EXTENDS base

CONSTANTS
    K1, K2,           \* model values for keys used by the layouts below
    MaxTime,          \* last tick explored
    FaultKinds,       \* SUBSET {"read","cas","fenced"}: calls whose attempts may be faulted
    MaxDelay,         \* Delay: a request is held in the network (may land late / never)
    MaxLost,          \* processed, the answer is lost (the call times out)
    MaxErrAfter,      \* processed, answered with a 500 / transport error
    MaxReject,        \* throttled / 500 before processing
    MaxDropConn,      \* connection dropped, request may still arrive
    MaxFatal,         \* non-retryable error code
    MaxConstruct,     \* ConstructionFailure (0 attempts)
    MaxStarve,        \* the caller stops polling acquire
    MaxAcqDrop,       \* the caller drops acquire
    MaxPanic,         \* the holder task panics
    MaxShutdown,      \* a client's runtime shuts down
    MaxRelDrop,       \* the caller drops release() part-way
    MaxLeaseDrop,     \* the application drops a Lease
    MaxRelease,       \* the application calls release()
    ReleaseBy         \* last tick at which the application calls release() (liveness cfg)

VARIABLE flt          \* fault counters

mcvars == <<vars, flt>>

FltInit == [delay |-> 0, lost |-> 0, errAfter |-> 0, reject |-> 0, drop |-> 0, fatal |-> 0,
            construct |-> 0, starve |-> 0, acqDrop |-> 0, panic |-> 0, shutdown |-> 0,
            relDrop |-> 0, leaseDrop |-> 0, release |-> 0]

-----------------------------------------------------------------------------
(* Session layouts (SessClient / SessKey / WriteSess are functions; a cfg   *)
(* picks one with `SessClient <- L1_SessClient` etc.)                        *)

\* L1: one client, one session, one key; every logical write uses session 1
L1_SessClient == [i \in Sess |-> 1]
L1_SessKey    == [i \in Sess |-> K1]
\* L2: client i runs session i, all on K1 (contention, takeover)
L2_SessClient == [i \in Sess |-> i]
L2_SessKey    == [i \in Sess |-> K1]
\* L3: client 1 runs sessions 1 and 2 on K1 one after the other (re-acquire after a
\* drop while the old holder's last poll may run); client 2 runs session 3 on K1
L3_SessClient == [i \in Sess |-> IF i <= 2 THEN 1 ELSE 2]
L3_SessKey    == [i \in Sess |-> K1]
\* LF: client (process) i runs session i on key Ki (forked workers on their own keys)
LF_SessClient == [i \in Sess |-> i]
LF_SessKey    == [i \in Sess |-> IF i = 1 THEN K1 ELSE K2]
\* LK: one client, session i on key Ki (several keys on one client)
LK_SessClient == [i \in Sess |-> 1]
LK_SessKey    == [i \in Sess |-> IF i = 1 THEN K1 ELSE K2]

\* logical writes: all on session 1, or write w on session w
W1_WriteSess == [w \in Write |-> 1]
WW_WriteSess == [w \in Write |-> w]

-----------------------------------------------------------------------------
(* Wrappers *)
FaultableMsg(m) == calls[m.cid].kind \in FaultKinds

MCDelay(m) ==
    /\ flt.delay < MaxDelay /\ FaultableMsg(m) /\ Delay(m)
    /\ flt' = [flt EXCEPT !.delay = @ + 1]

MCDeliverFault(m, f) ==
    /\ FaultableMsg(m)
    /\ IF f = "lost" THEN flt.lost < MaxLost ELSE flt.errAfter < MaxErrAfter
    /\ DeliverReadCasFault(m, f) \/ FencedArriveFault(m, f)
    /\ flt' = IF f = "lost" THEN [flt EXCEPT !.lost = @ + 1] ELSE [flt EXCEPT !.errAfter = @ + 1]

MCCommitFault(k, m, f) ==
    /\ FaultableMsg(m)
    /\ IF f = "lost" THEN flt.lost < MaxLost ELSE flt.errAfter < MaxErrAfter
    /\ FencedCommitFault(k, m, f)
    /\ flt' = IF f = "lost" THEN [flt EXCEPT !.lost = @ + 1] ELSE [flt EXCEPT !.errAfter = @ + 1]

MCRejectBefore(m, e) ==
    /\ flt.reject < MaxReject /\ FaultableMsg(m) /\ RejectBefore(m, e)
    /\ flt' = [flt EXCEPT !.reject = @ + 1]

MCDropConn(m) ==
    /\ flt.drop < MaxDropConn /\ FaultableMsg(m) /\ DropConn(m)
    /\ flt' = [flt EXCEPT !.drop = @ + 1]

MCFatalReply(m) ==
    /\ flt.fatal < MaxFatal /\ FaultableMsg(m) /\ FatalReply(m)
    /\ flt' = [flt EXCEPT !.fatal = @ + 1]

MCConstructFail(cid) ==
    /\ flt.construct < MaxConstruct /\ cid \in 1..nCalls /\ calls[cid].kind \in FaultKinds
    /\ ConstructFail(cid)
    /\ flt' = [flt EXCEPT !.construct = @ + 1]

MCAcqStarve(i) ==
    /\ flt.starve < MaxStarve /\ AcqStarve(i)
    /\ flt' = [flt EXCEPT !.starve = @ + 1]

MCAcqDrop(i) ==
    /\ flt.acqDrop < MaxAcqDrop /\ AcqDrop(i)
    /\ flt' = [flt EXCEPT !.acqDrop = @ + 1]

MCHolderPanic(i) ==
    /\ flt.panic < MaxPanic /\ HolderPanic(i)
    /\ flt' = [flt EXCEPT !.panic = @ + 1]

MCRuntimeShutdown(c) ==
    /\ flt.shutdown < MaxShutdown /\ RuntimeShutdown(c)
    /\ flt' = [flt EXCEPT !.shutdown = @ + 1]

MCReleaseDropFut(i) ==
    /\ flt.relDrop < MaxRelDrop /\ ReleaseDropFut(i)
    /\ flt' = [flt EXCEPT !.relDrop = @ + 1]

MCLeaseDrop(i) ==
    /\ flt.leaseDrop < MaxLeaseDrop /\ LeaseDrop(i)
    /\ flt' = [flt EXCEPT !.leaseDrop = @ + 1]

MCReleaseCall(i) ==
    /\ flt.release < MaxRelease /\ now <= ReleaseBy /\ ReleaseCall(i)
    /\ flt' = [flt EXCEPT !.release = @ + 1]

MCTick == now < MaxTime /\ Tick /\ UNCHANGED flt

-----------------------------------------------------------------------------
(* Unbounded (reactive / deterministic) steps pass through with UNCHANGED flt, *)
(* one wrapper per base action so counterexamples name the action.            *)
MC_AcquireStart(i)    == AcquireStart(i) /\ UNCHANGED flt
MC_AcqCallDone(i)     == AcqCallDone(i) /\ UNCHANGED flt
MC_AcqBackoffDone(i)  == AcqBackoffDone(i) /\ UNCHANGED flt
MC_AcqWake(i)         == AcqWake(i) /\ UNCHANGED flt
MC_AcqUnstarve(i)     == AcqUnstarve(i) /\ UNCHANGED flt
MC_HolderInit(i)      == HolderInit(i) /\ UNCHANGED flt
MC_HolderTimer(i)     == HolderTimer(i) /\ UNCHANGED flt
MC_HolderRenew(i)     == HolderRenew(i) /\ UNCHANGED flt
MC_HolderRecv(i)      == HolderRecv(i) /\ UNCHANGED flt
MC_HolderRecvNone(i)  == HolderRecvNone(i) /\ UNCHANGED flt
MC_HolderCallDone(i)  == HolderCallDone(i) /\ UNCHANGED flt
MC_HolderBackoffDone(i) == HolderBackoffDone(i) /\ UNCHANGED flt
MC_HolderInnerRecv(i) == HolderInnerRecv(i) /\ UNCHANGED flt
MC_HolderEndA(i)      == HolderEndA(i) /\ UNCHANGED flt
MC_HolderEndB(i)      == HolderEndB(i) /\ UNCHANGED flt
MC_TaskComplete(i)    == TaskComplete(i) /\ UNCHANGED flt
MC_HolderCancel(i)    == HolderCancel(i) /\ UNCHANGED flt
MC_ReleaseReserve(i)  == ReleaseReserve(i) /\ UNCHANGED flt
MC_ReleasePush(i)     == ReleasePush(i) /\ UNCHANGED flt
MC_ReleaseGotReply(i) == ReleaseGotReply(i) /\ UNCHANGED flt
MC_ReleaseNoReply(i)  == ReleaseNoReply(i) /\ UNCHANGED flt
MC_ReleaseFallback(i) == ReleaseFallback(i) /\ UNCHANGED flt
MC_DeliverReadCas(m)  == DeliverReadCas(m) /\ UNCHANGED flt
MC_FencedArrive(m)    == FencedArrive(m) /\ UNCHANGED flt
MC_FencedCommit(k, m) == FencedCommit(k, m) /\ UNCHANGED flt
MC_SdkRetry(cid)      == SdkRetry(cid) /\ UNCHANGED flt
MC_CasConflict(cid)   == CasConflict(cid) /\ UNCHANGED flt
MC_CasResend(cid)     == CasResend(cid) /\ UNCHANGED flt
MC_AppIssue(w)        == AppIssue(w) /\ UNCHANGED flt
MC_AppDone(w)         == AppDone(w) /\ UNCHANGED flt
MC_AppRead(w)         == AppRead(w) /\ UNCHANGED flt

AcqSteps(i) ==
    \/ MC_AcquireStart(i) \/ MC_AcqCallDone(i) \/ MC_AcqBackoffDone(i) \/ MC_AcqWake(i)
    \/ MC_AcqUnstarve(i)

HolderSteps(i) ==
    \/ MC_HolderInit(i) \/ MC_HolderTimer(i) \/ MC_HolderRenew(i) \/ MC_HolderRecv(i)
    \/ MC_HolderRecvNone(i) \/ MC_HolderCallDone(i) \/ MC_HolderBackoffDone(i)
    \/ MC_HolderInnerRecv(i) \/ MC_HolderEndA(i) \/ MC_HolderEndB(i) \/ MC_TaskComplete(i)
    \/ MC_HolderCancel(i)

ReleaseSteps(i) ==
    \/ MC_ReleaseReserve(i) \/ MC_ReleasePush(i) \/ MC_ReleaseGotReply(i)
    \/ MC_ReleaseNoReply(i) \/ MC_ReleaseFallback(i)

StoreSteps ==
    \/ \E m \in net : MC_DeliverReadCas(m) \/ MC_FencedArrive(m)
    \/ \E k \in Key : \E m \in txn[k] : MC_FencedCommit(k, m)

SdkSteps(cid) == MC_SdkRetry(cid) \/ MC_CasConflict(cid) \/ MC_CasResend(cid)

AppSteps(w) == MC_AppIssue(w) \/ MC_AppDone(w) \/ MC_AppRead(w)

\* Store, SDK and fault steps quantify over state-dependent sets (net, txn, the call ids
\* in use); TLC names such a step by its enclosing operator, so each kind has its own.
Deliver_         == \E m \in net : MC_DeliverReadCas(m)
FencedArrive_    == \E m \in net : MC_FencedArrive(m)
FencedCommit_    == \E k \in Key : \E m \in txn[k] : MC_FencedCommit(k, m)
DeliverFault_    == \E m \in net : \E f \in {"S500", "Transport", "lost"} : MCDeliverFault(m, f)
CommitFault_     == \E k \in Key : \E m \in txn[k] : \E f \in {"S500", "Transport", "lost"} :
                        MCCommitFault(k, m, f)
RejectBefore_    == \E m \in net : \E e \in {"Throttle", "S500"} : MCRejectBefore(m, e)
DropConn_        == \E m \in net : MCDropConn(m)
FatalReply_      == \E m \in net : MCFatalReply(m)
Delay_           == \E m \in net : MCDelay(m)
SdkRetry_        == \E cid \in 1..nCalls : MC_SdkRetry(cid)
CasConflict_     == \E cid \in 1..nCalls : MC_CasConflict(cid)
CasResend_       == \E cid \in 1..nCalls : MC_CasResend(cid)
ConstructFail_   == \E cid \in 1..nCalls : MCConstructFail(cid)

MCNext ==
    \/ \E i \in Sess :
          \/ MC_AcquireStart(i) \/ MC_AcqCallDone(i) \/ MC_AcqBackoffDone(i) \/ MC_AcqWake(i)
          \/ MC_AcqUnstarve(i)
          \/ MC_HolderInit(i) \/ MC_HolderTimer(i) \/ MC_HolderRenew(i) \/ MC_HolderRecv(i)
          \/ MC_HolderRecvNone(i) \/ MC_HolderCallDone(i) \/ MC_HolderBackoffDone(i)
          \/ MC_HolderInnerRecv(i) \/ MC_HolderEndA(i) \/ MC_HolderEndB(i)
          \/ MC_TaskComplete(i) \/ MC_HolderCancel(i)
          \/ MC_ReleaseReserve(i) \/ MC_ReleasePush(i) \/ MC_ReleaseGotReply(i)
          \/ MC_ReleaseNoReply(i) \/ MC_ReleaseFallback(i)
          \/ MCAcqStarve(i) \/ MCAcqDrop(i) \/ MCHolderPanic(i) \/ MCReleaseDropFut(i)
          \/ MCLeaseDrop(i) \/ MCReleaseCall(i)
    \/ Deliver_ \/ FencedArrive_ \/ FencedCommit_
    \/ DeliverFault_ \/ CommitFault_ \/ RejectBefore_ \/ DropConn_ \/ FatalReply_ \/ Delay_
    \/ SdkRetry_ \/ CasConflict_ \/ CasResend_ \/ ConstructFail_
    \/ \E w \in Write : MC_AppIssue(w) \/ MC_AppDone(w) \/ MC_AppRead(w)
    \/ \E c \in Client : MCRuntimeShutdown(c)
    \/ MCTick

MCInit == Init /\ flt = FltInit

MCSpec == MCInit /\ [][MCNext]_mcvars

-----------------------------------------------------------------------------
(* Liveness (brief section 5: ReleaseReturns).                              *)
(* Weak fairness per process on its non-fault steps: tokio polls a spawned  *)
(* task whose awaited event is ready (the holder: client.rs:949-955); the  *)
(* caller keeps polling release(); DynamoDB answers what it receives (A5);  *)
(* the SDK and the timers run (client.rs:573, 591; lib.rs:551-555, 624-628 *)
(* bound the holder by the lease end); time advances. No fairness on any   *)
(* fault, on acquire, or on the application's choices.                      *)
Fairness ==
    /\ WF_mcvars(MCTick)
    /\ WF_mcvars(StoreSteps)
    /\ \A cid \in CallId : WF_mcvars(cid \in 1..nCalls /\ SdkSteps(cid))
    /\ \A i \in Sess : WF_mcvars(HolderSteps(i))
    /\ \A i \in Sess : WF_mcvars(ReleaseSteps(i))

LiveSpec == MCSpec /\ Fairness

RelPending(i) == rl[i].pc \in {"reserve", "push", "await", "fallback"}
RelDone(i)    == rl[i].pc \in {"returned", "dropped"}

\* every release() call returns (issue #5; add9cfa)
ReleaseReturns == \A i \in Sess : RelPending(i) ~> RelDone(i)

\* premise check for the liveness cfg: must be violated (a release is pending somewhere)
NoReleasePending == \A i \in Sess : ~RelPending(i)

-----------------------------------------------------------------------------
(* Reachability probes: each must be VIOLATED by a cfg that claims to reach  *)
(* the behaviour (premise checks; not safety properties).                   *)
NoLeaseHandedOut    == \A i \in Sess : ob[i].handAt = -1
NoRenewalConfirmed  == \A i \in Sess : ~(lz[i].handed /\ cs[i].tag \in HolderTags
                                         /\ cs[i].ls > ob[i].handLs)
NoHeartbeatTCE      == \A cid \in 1..nCalls : ~(calls[cid].role = "holder" /\ calls[cid].sdk > 0)
NoExpired           == \A i \in Sess : lz[i].status # "Expired"
NoReleaseReturned   == \A i \in Sess : rl[i].pc # "returned"
NoFencedApplied     == \A w \in Write : applied[w] = 0
NoLostSession       == \A i \in Sess : lz[i].status # "Lost"
NoTakeover          == \A k \in Key : ~IsAbsent(rec[k]) => rec[k].fence <= 1

\* Search-ordering aid for MC_hunt_s1_tce.cfg (CONSTRAINT GuideD1): explores only the D-1
\* schedule -- no heartbeat PutItem applies, write w is issued at tick 2w, and a fenced
\* transaction is in progress while a heartbeat is out. It only prunes behaviours: a
\* violation found under it is a behaviour of MCSpec; no violation under it proves nothing.
NoHeartbeatApplied ==
    \A cid \in 1..nCalls : ~(calls[cid].role = "holder" /\ calls[cid].kind = "cas" /\ calls[cid].took)
GuideD1 ==
    /\ NoHeartbeatApplied
    /\ \A cid \in 1..nCalls : calls[cid].kind = "fenced" => calls[cid].sentAt = 2 * calls[cid].wid
    /\ (\E cid \in 1..nCalls : /\ calls[cid].role = "holder" /\ calls[cid].kind = "cas"
                                /\ calls[cid].st \in {"inflight", "answered", "resend"})
       => \E k \in Key : txn[k] # {}

-----------------------------------------------------------------------------
(* Bug-hunting filters (spec/changelog.md, bug hunting). Each states the same *)
(* promise as a base.tla invariant for the sessions a known finding does not *)
(* touch, so a hunt can go on past that finding's counterexample.           *)

\* A session whose lease was handed out with room for its first renewal and one retry a
\* period later (heartbeat at once, client.rs:1117-1129; the retry answered within rpc_timeout):
\* handAt - handLs <= HOLD - PERIOD - RPC. D-4's late hand-outs (MC_hunt_s1_handout r1-r3:
\* 0 and 1 tick of validity left) are excluded.
OnTimeHandOut(i) == ob[i].handAt # -1 /\ ob[i].handAt - ob[i].handLs <= HOLD - PERIOD - RPC
RenewalAnsweredInTimeExtendsOnTime ==
    \A i \in Sess : OnTimeHandOut(i) => (~ob[i].lateOk /\ ~ob[i].expEarly)
ExpiredOnlyWhenUnansweredOnTime ==
    \A i \in Sess : OnTimeHandOut(i) => ~ob[i].expAns

\* ReleaseResultMatchesRecord without the two teardown labels of a holder that stopped
\* without reporting (Store("the lease's renewal task stopped") and Internal: issue #24, and
\* D-10, MC_hunt_s4_release r1); Ok, NotReleased and a terminal Store error are still checked.
ReleaseResultMatchesRecordNoTeardown ==
    \A i \in Sess : rl[i].pc = "returned" =>
        /\ rl[i].res = "Ok" => (ob[i].relSent \/ ob[i].lost)
        /\ rl[i].res = "ErrNotReleased" => ~ob[i].relSent
        /\ rl[i].res = "ErrStore" => ~ob[i].relApplied

-----------------------------------------------------------------------------
(* Views and constraints *)

\* the fault counters do not distinguish states for exploration
MCView == vars

\* time bound as a constraint, for cfgs that prefer it to the MCTick guard
TimeConstraint == now <= MaxTime

\* invariants grouped for cfgs
StandardInvariants ==
    /\ MutualExclusion /\ FenceMonotone /\ FencedOrdered /\ OwnerOnly /\ NoSpuriousLoss
StructuralInvariants ==
    /\ TypeOK /\ ClaimConsistent /\ OneCallPerProcess /\ StatusOnlyFromEnd
    /\ HolderStateShape /\ ReplyHeldByLiveHolder /\ CallsAllocated /\ FenceBelowVersion
=============================================================================
