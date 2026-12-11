-------------------------------- MODULE MC --------------------------------
(***************************************************************************)
(* Model checking wrapper for base (lease-client DSQL backend at e45b920). *)
(*                                                                         *)
(* Counter-bounded (they introduce non-determinism):                       *)
(*   connection faults (silent, resume, lost), injected server answers     *)
(*   (SQLSTATE errors, applied-then-error, drops), caller drops of fenced, *)
(*   credential stalls / resumes / failures, startup stalls / refusals,   *)
(*   takeovers, and the application's direct or client reads (workload).  *)
(*   Fenced calls are bounded by base's MaxFencedCalls.                    *)
(* Unbounded (they react to existing state): every Urgent action of base   *)
(*   (slot checks, connect stages, the server's normal answers, answer    *)
(*   handling, due timers, heartbeats), and Tick, which TimeBound caps at  *)
(*   MaxClock in the safety cfgs and leaves free in the liveness cfg.      *)
(***************************************************************************)
EXTENDS base, TLC

CONSTANTS
    MaxSilent,        \* ConnGoesSilent
    MaxResume,        \* ConnResumes (late processing)
    MaxLost,          \* ConnLost
    MaxErr,           \* SQLSTATE answers, incl. applied-then-error
    MaxDrop,          \* a connection dropping while it processes a statement
    FaultVariants,    \* which non-"ok" server answers this cfg injects
    MaxCallerDrop,    \* FencedCallerDrop
    MaxCredsStall, MaxCredsResume, MaxCredsFail,
    MaxTlsStall, MaxStartupRefuse, RefuseKinds,
    MaxTakeover,
    MaxReads,         \* ReaderStart (client / direct readers)
    TimeBound,        \* TRUE: Tick stops at MaxClock (safety); FALSE: liveness
    \* Instantiation helpers (a cfg cannot write functions):
    FKeyTarget,       \* the key every fenced actor's guard names
    RKeyTarget,       \* the key every reader reads
    RKindAll,         \* the kind of every reader
    FirstAddrMode,    \* AddrMode[1]
    OtherAddrMode     \* AddrMode[i] for i > 1

MCFKey == [a \in FActors |-> FKeyTarget]
MCRKey == [r \in RActors |-> RKeyTarget]
MCRKind == [r \in RActors |-> RKindAll]
MCAddrMode == [i \in 1..NAddr |-> IF i = 1 THEN FirstAddrMode ELSE OtherAddrMode]

VARIABLE fc
mcvars == <<vars, fc>>

FC0 == [silent |-> 0, resume |-> 0, lost |-> 0, err |-> 0, drop |-> 0, cdrop |-> 0,
        cstall |-> 0, cresume |-> 0, cfail |-> 0, tstall |-> 0, trefuse |-> 0,
        takeover |-> 0, reads |-> 0]

MCInit == Init /\ fc = FC0

Below(f, n) == fc[f] < n
Bump(f) == fc' = [fc EXCEPT ![f] = @ + 1]

-----------------------------------------------------------------------------
(* Counter-bounded fault injection                                         *)
-----------------------------------------------------------------------------
\* The server's injected answers: drops share one counter, SQLSTATE answers
\* another; the normal answer ("ok") is in Urgent, unbounded.
FaultOk(v) ==
    /\ v \in FaultVariants
    /\ IF v \in {"drop", "applied_drop"}
       THEN Below("drop", MaxDrop) /\ Bump("drop")
       ELSE Below("err", MaxErr) /\ Bump("err")
MCServerBeginFault(c, v)     == FaultOk(v) /\ ServerBegin(c, v)
MCServerLockRowFault(c, v)   == FaultOk(v) /\ ServerLockRow(c, v)
MCServerStatementFault(c, v) == FaultOk(v) /\ ServerStatement(c, v)
MCServerCommitFault(c, v)    == FaultOk(v) /\ ServerCommit(c, v)
MCServerRollbackFault(c, v)  == FaultOk(v) /\ ServerRollback(c, v)
MCServerCasWriteFault(c, v)  == FaultOk(v) /\ ServerCasWrite(c, v)
MCServerReadFault(c, v)      == FaultOk(v) /\ ServerRead(c, v)
MCServerFault(c) ==
    \E v \in FaultVariants :
        \/ MCServerBeginFault(c, v) \/ MCServerLockRowFault(c, v)
        \/ MCServerStatementFault(c, v) \/ MCServerCommitFault(c, v)
        \/ MCServerRollbackFault(c, v) \/ MCServerCasWriteFault(c, v)
        \/ MCServerReadFault(c, v)

MCConnGoesSilent(c) == Below("silent", MaxSilent) /\ ConnGoesSilent(c) /\ Bump("silent")
MCConnResumes(c)    == Below("resume", MaxResume) /\ ConnResumes(c) /\ Bump("resume")
MCConnLost(c)       == Below("lost", MaxLost) /\ ConnLost(c) /\ Bump("lost")
MCFencedCallerDrop(a) == Below("cdrop", MaxCallerDrop) /\ FencedCallerDrop(a) /\ Bump("cdrop")
MCConnectTokenStall  == Below("cstall", MaxCredsStall) /\ ConnectTokenStall /\ Bump("cstall")
MCConnectTokenResume == Below("cresume", MaxCredsResume) /\ ConnectTokenResume /\ Bump("cresume")
MCConnectTokenFail   == Below("cfail", MaxCredsFail) /\ ConnectTokenFail /\ Bump("cfail")
MCConnectStartupStall == Below("tstall", MaxTlsStall) /\ ConnectStartupStall /\ Bump("tstall")
MCConnectStartupRefused ==
    \E e \in RefuseKinds :
        Below("trefuse", MaxStartupRefuse) /\ ConnectStartupRefused(e) /\ Bump("trefuse")
MCTakeOver(k) == Below("takeover", MaxTakeover) /\ TakeOver(k) /\ Bump("takeover")

\* Workload.
MCReaderStart(r) == Below("reads", MaxReads) /\ ReaderStart(r) /\ Bump("reads")
MCFencedStart(a) == FencedStart(a) /\ UNCHANGED fc

-----------------------------------------------------------------------------
(* Unbounded reactive steps (base!Urgent, one wrapper per action so that  *)
(* counterexamples name the step) and time                               *)
-----------------------------------------------------------------------------
MCSlotCheckHeldOff(a) == SlotCheckHeldOff(a) /\ UNCHANGED fc
MCSlotCheckSpawn(a) == SlotCheckSpawn(a) /\ UNCHANGED fc
MCSlotCheckConnecting(a) == SlotCheckConnecting(a) /\ UNCHANGED fc
MCSlotCheckReady(a) == SlotCheckReady(a) /\ UNCHANGED fc
MCConnectHandleOk(a) == ConnectHandleOk(a) /\ UNCHANGED fc
MCConnectHandleErr(a) == ConnectHandleErr(a) /\ UNCHANGED fc
MCFencedWaitTimeout(a) == FencedWaitTimeout(a) /\ UNCHANGED fc
MCFencedBeginAnswered(a) == FencedBeginAnswered(a) /\ UNCHANGED fc
MCFencedLockRowAnswered(a) == FencedLockRowAnswered(a) /\ UNCHANGED fc
MCFencedRollbackAnswered(a) == FencedRollbackAnswered(a) /\ UNCHANGED fc
MCFencedStatementAnswered(a) == FencedStatementAnswered(a) /\ UNCHANGED fc
MCFencedCommitAnswered(a) == FencedCommitAnswered(a) /\ UNCHANGED fc
MCFencedTimeout(a) == FencedTimeout(a) /\ UNCHANGED fc
MCHolderRenew(h) == HolderRenew(h) /\ UNCHANGED fc
MCHolderPerform(h) == HolderPerform(h) /\ UNCHANGED fc
MCHolderCasWriteAnswered(h) == HolderCasWriteAnswered(h) /\ UNCHANGED fc
MCHolderCasRereadAnswered(h) == HolderCasRereadAnswered(h) /\ UNCHANGED fc
MCHolderReadAnswered(h) == HolderReadAnswered(h) /\ UNCHANGED fc
MCHolderRpcTimeout(h) == HolderRpcTimeout(h) /\ UNCHANGED fc
MCHolderBackoffDone(h) == HolderBackoffDone(h) /\ UNCHANGED fc
MCReaderWake(r) == ReaderWake(r) /\ UNCHANGED fc
MCReaderReadAnswered(r) == ReaderReadAnswered(r) /\ UNCHANGED fc
MCReaderRpcTimeout(r) == ReaderRpcTimeout(r) /\ UNCHANGED fc
MCServerBeginOk(c) == ServerBegin(c, "ok") /\ UNCHANGED fc
MCServerLockRowOk(c) == ServerLockRow(c, "ok") /\ UNCHANGED fc
MCServerStatementOk(c) == ServerStatement(c, "ok") /\ UNCHANGED fc
MCServerCommitOk(c) == ServerCommit(c, "ok") /\ UNCHANGED fc
MCServerRollbackOk(c) == ServerRollback(c, "ok") /\ UNCHANGED fc
MCServerCasWriteOk(c) == ServerCasWrite(c, "ok") /\ UNCHANGED fc
MCServerReadOk(c) == ServerRead(c, "ok") /\ UNCHANGED fc
MCConnTerminate(c) == ConnTerminate(c) /\ UNCHANGED fc
MCConnectToken == ConnectToken /\ UNCHANGED fc
MCConnectTcpOk == ConnectTcpOk /\ UNCHANGED fc
MCConnectTcpRefused == ConnectTcpRefused /\ UNCHANGED fc
MCConnectTcpTimeout == ConnectTcpTimeout /\ UNCHANGED fc
MCConnectStartupOk == ConnectStartupOk /\ UNCHANGED fc
MCConnectTimeout == ConnectTimeout /\ UNCHANGED fc

MCTick == (~TimeBound \/ clock < MaxClock) /\ Tick /\ UNCHANGED fc

\* At the time horizon of a safety cfg, once nothing is due, the run may
\* stop (a stuttering step, so TLC does not report the horizon as deadlock).
MCDone == TimeBound /\ clock = MaxClock /\ ~ENABLED Urgent /\ UNCHANGED mcvars

MCNext ==
    \/ MCTick
    \/ \E a \in Actor :
          MCSlotCheckHeldOff(a) \/ MCSlotCheckSpawn(a) \/ MCSlotCheckConnecting(a)
          \/ MCSlotCheckReady(a) \/ MCConnectHandleOk(a) \/ MCConnectHandleErr(a)
    \/ \E a \in FActors :
          \/ MCFencedStart(a) \/ MCFencedCallerDrop(a)
          \/ MCFencedWaitTimeout(a) \/ MCFencedBeginAnswered(a) \/ MCFencedLockRowAnswered(a)
          \/ MCFencedRollbackAnswered(a) \/ MCFencedStatementAnswered(a) \/ MCFencedCommitAnswered(a)
          \/ MCFencedTimeout(a)
    \/ \E h \in Holders :
          \/ MCHolderRenew(h) \/ MCHolderPerform(h)
          \/ MCHolderCasWriteAnswered(h) \/ MCHolderCasRereadAnswered(h)
          \/ MCHolderReadAnswered(h) \/ MCHolderRpcTimeout(h) \/ MCHolderBackoffDone(h)
    \/ \E r \in RActors :
          \/ MCReaderStart(r) \/ MCReaderWake(r) \/ MCReaderReadAnswered(r) \/ MCReaderRpcTimeout(r)
    \/ \E c \in Conns :
          \/ MCServerBeginOk(c) \/ MCServerLockRowOk(c) \/ MCServerStatementOk(c)
          \/ MCServerCommitOk(c) \/ MCServerRollbackOk(c) \/ MCServerCasWriteOk(c)
          \/ MCServerReadOk(c)
          \/ MCConnTerminate(c)
          \/ MCServerFault(c) \/ MCConnGoesSilent(c) \/ MCConnResumes(c) \/ MCConnLost(c)
    \/ \E k \in Keys : MCTakeOver(k)
    \/ MCConnectToken \/ MCConnectTcpOk \/ MCConnectTcpRefused
    \/ MCConnectTcpTimeout \/ MCConnectStartupOk \/ MCConnectTimeout
    \/ MCConnectTokenStall \/ MCConnectTokenResume \/ MCConnectTokenFail
    \/ MCConnectStartupStall \/ MCConnectStartupRefused
    \/ MCDone

MCSpec == MCInit /\ [][MCNext]_mcvars

-----------------------------------------------------------------------------
(* Liveness: fairness on what the implementation keeps running             *)
(* (references/liveness-pattern.md). tokio polls every woken task: the     *)
(* callers and renewal tasks (client.rs:949-955 spawns holder_task), the   *)
(* spawned connect task (conn_slot.rs:194; rt.rs:23-29) and each           *)
(* connection task (dsql.rs:187); its timers fire (rt.rs:21). A server     *)
(* that answers keeps answering its queue (the cfg's premise). No fairness *)
(* on any fault or on the application's spontaneous calls; the "poll"      *)
(* reader re-issues its read itself (ReaderWake, urgent once its sleep is  *)
(* over).                                                                  *)
-----------------------------------------------------------------------------
ActorStep(a) ==
    \/ SlotCheckHeldOff(a) \/ SlotCheckSpawn(a) \/ SlotCheckConnecting(a)
    \/ SlotCheckReady(a) \/ ConnectHandleOk(a) \/ ConnectHandleErr(a)
    \/ (a \in FActors /\ ( FencedWaitTimeout(a) \/ FencedBeginAnswered(a)
                           \/ FencedLockRowAnswered(a) \/ FencedRollbackAnswered(a)
                           \/ FencedStatementAnswered(a) \/ FencedCommitAnswered(a)
                           \/ FencedTimeout(a) ))
    \/ (a \in Holders /\ ( HolderRenew(a) \/ HolderPerform(a) \/ HolderCasWriteAnswered(a)
                           \/ HolderCasRereadAnswered(a) \/ HolderReadAnswered(a)
                           \/ HolderRpcTimeout(a) \/ HolderBackoffDone(a) ))
    \/ (a \in RActors /\ ( ReaderWake(a) \/ ReaderReadAnswered(a) \/ ReaderRpcTimeout(a) ))

ServerOk(c) ==
    \/ ServerBegin(c, "ok") \/ ServerLockRow(c, "ok") \/ ServerStatement(c, "ok")
    \/ ServerCommit(c, "ok") \/ ServerRollback(c, "ok") \/ ServerCasWrite(c, "ok")
    \/ ServerRead(c, "ok") \/ ConnTerminate(c)

ConnectTaskStep ==
    \/ ConnectToken \/ ConnectTcpOk \/ ConnectTcpRefused \/ ConnectTcpTimeout
    \/ ConnectStartupOk \/ ConnectTimeout

Fairness ==
    /\ \A a \in Actor : WF_mcvars(ActorStep(a) /\ UNCHANGED fc)
    /\ \A c \in Conns : WF_mcvars(ServerOk(c) /\ UNCHANGED fc)
    /\ WF_mcvars(ConnectTaskStep /\ UNCHANGED fc)
    /\ WF_mcvars(MCTick)

LiveSpec == MCSpec /\ Fairness

-----------------------------------------------------------------------------
(* Symmetry and premise checks                                             *)
-----------------------------------------------------------------------------
\* Connection ids are interchangeable (ConnectStartupOk picks any free one).
ConnSymmetry == Permutations(Conns)

\* Premise / vacuity checks: run with INVARIANT instead of PROPERTY; TLC
\* must report them violated for the matching liveness result to count.
NeverConnectedInv == ~gh.everOk
NoConnectAttemptInv == ct.stage = "none"
\* Reachability checks for hunts: a fenced call reached COMMIT, a lease
\* ended, a heartbeat was resolved by reading.
NoCommitSentInv == \A a \in FActors : ~fd[a].committing
NoLeaseEndInv == \A h \in Holders : hd[h].st = "Held"
NoResolveInv == \A h \in Holders : hd[h].cs # "RenewResolving"
\* Scenario 3 reachability: an abandoned (Unknown) transaction commits late;
\* a fenced call is Rejected after a takeover; a heartbeat finds the lock
\* lost; a retry after Retry/Unknown is Applied; a heartbeat's cas reports
\* Conflict and the lease goes on.
ProbeLateCommitAfterUnknown ==
    ~\E a \in FActors, n \in 1..MaxFencedCalls : fout[a][n] = "Unknown" /\ fcomm[a][n]
ProbeRejected == ~\E a \in FActors, n \in 1..MaxFencedCalls : fout[a][n] = "Rejected"
ProbeLost == ~\E h \in Holders : hd[h].st = "Lost"
ProbeAppliedAfterRetry ==
    ~\E a \in FActors : MaxFencedCalls >= 2 /\ fout[a][1] \in {"Retry", "Unknown"}
                                         /\ fout[a][2] = "Applied"
ProbeHeldAfterLateHeartbeat == ~\E h \in Holders : hd[h].st = "Held" /\ row[h].wr = "pend"
\* A fenced call ended by its fenced_timeout while its lease-holding
\* neighbour was resolving a heartbeat (the D-3 situation reached).
NoFencedTimeoutWhileResolvingInv ==
    ~(\E a \in FActors, n \in 1..MaxFencedCalls : fout[a][n] \in {"Retry", "Unknown"}
      /\ \E h \in Holders : hd[h].cs = "RenewResolving" /\ ~\E c \in Conns : cdisc[c] = FALSE /\ cmode[c] = "silent")
=============================================================================
