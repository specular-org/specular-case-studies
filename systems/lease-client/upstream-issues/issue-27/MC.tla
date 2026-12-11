--------------------------------- MODULE MC ---------------------------------
(***************************************************************************)
(* Model checking wrapper for base (lease-client, DSQL backend).          *)
(*                                                                         *)
(* Counter-bounded (they introduce non-determinism):                      *)
(*   environment faults  ConnSilence, ConnDrop, ServerError,               *)
(*                       ServerErrAfterCommit, ServerApplyDrop,            *)
(*                       ConnectFail, ConnectStall, ConnectPanic           *)
(*   another client      Takeover, TakeoverFenced                          *)
(*   application         AppCall (MaxCalls per slot), AppPark, AppDrop     *)
(*   lease owner         LeaseDrop                                         *)
(*   workload            heartbeats per lease (MaxHb), through the         *)
(*                       HbAllowed hook, because the timer is urgent       *)
(* Unbounded (reactive): every request poll (ReqStart, ReqProceed,        *)
(*   ReqObserve, ReqRecv), driver/app timeouts (ReqTimeout: a consequence  *)
(*   of time, not a choice), holder steps, ServerStep, ServerStepSilent,   *)
(*   ConnectOk, AppUnpark, Tick.                                           *)
(*                                                                         *)
(* No action of base is overridden in the cfg files, so no INSTANCE of    *)
(* base is needed; the cfgs override only the HbAllowed hook and the      *)
(* function-valued constants (with the definitions at the end).           *)
(***************************************************************************)
EXTENDS base

CONSTANTS
    MaxHb,             \* heartbeats per lease
    MaxCalls,          \* calls per application slot
    MaxSilence,        \* connections that go silent
    MaxConnDrop,       \* connections lost before the server processed
    MaxSrvErr,         \* ErrorResponses injected (any class)
    MaxAfterCommit,    \* errors reported after a durable commit (D-8)
    MaxApplyDrop,      \* connections lost after the server processed
    MaxConnFail,       \* connect tasks that return Err
    MaxStall,          \* connect tasks that never finish (D-4)
    MaxPanic,          \* connect tasks that panic or are cancelled (D-6)
    MaxTakeover,       \* takeovers by another client
    MaxTakeoverFenced, \* fenced writes committed by the new holder
    MaxPark,           \* application futures left unpolled (D-1)
    MaxAppDrop,        \* application futures dropped mid-request
    MaxLeaseDrop       \* Leases dropped (holder task aborted)

VARIABLE fc
mcVars == <<vars, fc>>

FcInit == [silence |-> 0, drop |-> 0, srvErr |-> 0, afterCommit |-> 0,
           applyDrop |-> 0, connFail |-> 0, stall |-> 0, panic |-> 0,
           takeover |-> 0, tfenced |-> 0, park |-> 0, appDrop |-> 0,
           leaseDrop |-> 0]

MCInit == Init /\ fc = FcInit

\* cfg: HbAllowed <- MCHbAllowed
MCHbAllowed(k) == hs[k].hb < MaxHb

-----------------------------------------------------------------------------
(* Counter-bounded wrappers *)

MCConnSilence(c) ==
    /\ fc.silence < MaxSilence /\ ConnSilence(c)
    /\ fc' = [fc EXCEPT !.silence = @ + 1]
MCConnDrop(c) ==
    /\ fc.drop < MaxConnDrop /\ ConnDrop(c)
    /\ fc' = [fc EXCEPT !.drop = @ + 1]
MCServerError(c, e) ==
    /\ fc.srvErr < MaxSrvErr /\ ServerError(c, e)
    /\ fc' = [fc EXCEPT !.srvErr = @ + 1]
MCServerErrAfterCommit(c) ==
    /\ fc.afterCommit < MaxAfterCommit /\ ServerErrAfterCommit(c)
    /\ fc' = [fc EXCEPT !.afterCommit = @ + 1]
MCServerApplyDrop(c) ==
    /\ fc.applyDrop < MaxApplyDrop /\ ServerApplyDrop(c)
    /\ fc' = [fc EXCEPT !.applyDrop = @ + 1]
MCConnectFail(e) ==
    /\ fc.connFail < MaxConnFail /\ ConnectFail(e)
    /\ fc' = [fc EXCEPT !.connFail = @ + 1]
MCConnectStall ==
    /\ fc.stall < MaxStall /\ ConnectStall
    /\ fc' = [fc EXCEPT !.stall = @ + 1]
MCConnectPanic ==
    /\ fc.panic < MaxPanic /\ ConnectPanic
    /\ fc' = [fc EXCEPT !.panic = @ + 1]
MCTakeover(k) ==
    /\ fc.takeover < MaxTakeover /\ Takeover(k)
    /\ fc' = [fc EXCEPT !.takeover = @ + 1]
MCTakeoverFenced(k) ==
    /\ fc.tfenced < MaxTakeoverFenced /\ TakeoverFenced(k)
    /\ fc' = [fc EXCEPT !.tfenced = @ + 1]
MCAppCall(a) ==
    /\ calls[a] < MaxCalls /\ AppCall(a)
    /\ UNCHANGED fc
MCAppPark(a) ==
    /\ fc.park < MaxPark /\ AppPark(a)
    /\ fc' = [fc EXCEPT !.park = @ + 1]
MCAppDrop(a) ==
    /\ fc.appDrop < MaxAppDrop /\ AppDrop(a)
    /\ fc' = [fc EXCEPT !.appDrop = @ + 1]
MCLeaseDrop(k) ==
    /\ fc.leaseDrop < MaxLeaseDrop /\ LeaseDrop(k)
    /\ fc' = [fc EXCEPT !.leaseDrop = @ + 1]

(* Unbounded (reactive) steps, grouped per process for fairness *)

\* One store future's polls (polled futures only; see base).
ActorStep(a) ==
    \/ \E j \in JitterChoices :
          ReqStart(a, j) \/ ReqProceed(a, j) \/ ReqObserve(a, j)
    \/ ReqRecv(a)
    \/ ReqTimeout(a)

\* One holder task's own steps (client.rs:1043-1169).
HolderStep(k) ==
    \/ HolderRenew(k)
    \/ HolderWake(k)
    \/ \E b \in 1..BackoffMax : HolderOutcome(k, b)

\* The healthy server answering on c (a discarded client's connection task
\* terminates in the same step once nothing is outstanding, see AfterPop).
ConnStep(c) == ServerStep(c)

\* (ConnectOk's own guard comes first, so NewConnId is only evaluated when a
\* free id exists.)
ConnectOkStep == \E c \in ConnIds : ConnectOk(c) /\ c = NewConnId

MCNext ==
    \/ \E a \in Actors : ActorStep(a) /\ UNCHANGED fc
    \/ \E k \in Keys : HolderStep(k) /\ UNCHANGED fc
    \/ \E c \in ConnIds : (ConnStep(c) \/ ServerStepSilent(c)) /\ UNCHANGED fc
    \/ ConnectOkStep /\ UNCHANGED fc
    \/ \E a \in Apps : (AppUnpark(a) /\ UNCHANGED fc)
                       \/ MCAppCall(a) \/ MCAppPark(a) \/ MCAppDrop(a)
    \/ \E k \in Keys : MCLeaseDrop(k) \/ MCTakeover(k) \/ MCTakeoverFenced(k)
    \/ \E c \in ConnIds : \/ MCConnSilence(c) \/ MCConnDrop(c)
                          \/ MCServerErrAfterCommit(c) \/ MCServerApplyDrop(c)
                          \/ \E e \in ErrCodes : MCServerError(c, e)
    \/ \E e \in {"err_t", "err_f"} : MCConnectFail(e)
    \/ MCConnectStall
    \/ MCConnectPanic
    \/ Tick /\ UNCHANGED fc

MCSpec == MCInit /\ [][MCNext]_mcVars

-----------------------------------------------------------------------------
(* Structural sanity of the MC layer *)

\* There is always a connection id to connect with (otherwise a running
\* connect at its bound could neither finish nor let time pass).
ConnPoolOK == ctask.st = "running" => \E c \in ConnIds : Reusable(c)

FcTypeOK == fc \in [DOMAIN FcInit -> Nat]

-----------------------------------------------------------------------------
(***************************************************************************)
(* Liveness (brief §5), each checked by its own MC_hunt_*_live.cfg         *)
(***************************************************************************)

\* Weak fairness per process on its non-fault steps.
\*  - A store future is polled by its task whenever it can progress: the
\*    holder task polls its request on every loop (client.rs:1101-1121); an
\*    application future only while the application polls it (rq.polled),
\*    and AppUnpark has no fairness.
\*  - A holder task runs its timer and its core steps (client.rs:1072-1131).
\*  - A healthy server answers (a dropped client's connection task drains
\*    and terminates with it, tp/connection.rs:211-226).
\*  - A connect started while the endpoint is healthy finishes (it is not
\*    stalled: ConnectStall is a fault).
\*  - Time passes.
\* Faults, takeovers, AppCall/AppPark/AppUnpark/AppDrop and LeaseDrop get no
\* fairness.
Fairness ==
    /\ \A a \in Actors : WF_mcVars(ActorStep(a) /\ UNCHANGED fc)
    /\ \A k \in Keys : WF_mcVars(HolderStep(k) /\ UNCHANGED fc)
    /\ \A c \in ConnIds : WF_mcVars(ConnStep(c) /\ UNCHANGED fc)
    /\ WF_mcVars(ConnectOkStep /\ UNCHANGED fc)
    /\ WF_mcVars(Tick /\ UNCHANGED fc)

LiveSpec == MCSpec /\ Fairness

FencedActive(a) == rq[a].kind = "fenced" /\ rq[a].pc \in {"start"} \cup PendingPcs

\* RenewalProgress: once a heartbeat of a held lease goes out, some
\* heartbeat of that lease eventually succeeds (the lease start advances),
\* unless the session ends for a reason other than expiry, or the
\* heartbeat budget of the model is used up.
RenewalProgress ==
    \A k \in Keys :
       (hs[k].st = "Renewing") ~>
          (\/ hs[k].ok
           \/ hs[k].st \in {"Lost", "Failed", "Dropped"}
           \/ (hs[k].st = "Holding" /\ hs[k].hb >= MaxHb))

\* FencedTermination: every fenced call that is polled infinitely often
\* eventually returns.
FencedTermination ==
    \A a \in Apps :
       ([]<>(rq[a].polled)) => (FencedActive(a) ~> ~FencedActive(a))

\* SlotLeavesConnecting: the slot does not stay Connecting on a connect
\* that never finishes.
SlotLeavesConnecting ==
    []<>(slot # "Connecting" \/ ctask.st \in Finished)

\* Premise checks: run the same _live cfg with one of these as INVARIANT
\* (and no PROPERTY); TLC must report it violated.
PremiseRenewing == \A k \in Keys : hs[k].st # "Renewing"
PremiseFenced   == \A a \in Apps : ~FencedActive(a)
PremiseConnecting == slot # "Connecting"
\* Non-vacuity of NoSpuriousLossDsql: Lost must be reachable (violated).
PremiseLost == \A k \in Keys : hs[k].st # "Lost"

-----------------------------------------------------------------------------
(***************************************************************************)
(* Configuration values the cfg files cannot write directly               *)
(***************************************************************************)

KindFenced == [a \in Apps |-> "fenced"]
KindDread  == [a \in Apps |-> "dread"]
KindSread  == [a \in Apps |-> "sread"]
\* "a1" fenced, every other slot a driver-style read
KindFencedDread == [a \in Apps |-> IF a = "a1" THEN "fenced" ELSE "dread"]
KeyFirst == [a \in Apps |-> DefKey]
StmtsW   == <<"w">>
StmtsNone == <<>>
\* D-13: the caller's own COMMIT between two writes
StmtsWCW == <<"w", "c", "w">>
\* D-13: the caller's own ROLLBACK after a write
StmtsWR  == <<"w", "r">>
=============================================================================
