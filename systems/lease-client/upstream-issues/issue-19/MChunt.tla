------------------------------ MODULE MChunt ------------------------------
(***************************************************************************)
(* Filter invariants for bug hunting (validation-workflow: "filter the     *)
(* known counterexample").  Each one is a scenario invariant of base.tla  *)
(* restricted to one variant of its counterexample, so that TLC reports   *)
(* that variant instead of the shortest one.  Nothing here changes the     *)
(* behaviour: the cfgs that use this module run MC's MCSpec unchanged.     *)
(***************************************************************************)
EXTENDS MC

\* D-1 as the brief states it: an application store future that queued on
\* the connection mutex and is no longer polled was handed the permit by
\* tokio's FIFO hand-off (ReleaseMutex; tk/sync/batch_semaphore.rs:334-364)
\* and still holds it (Acquire::drop returns it only when the future is
\* dropped, :758-780).
HandOffToParked ==
    \E a \in Apps : rq[a].pc = "queued" /\ ~rq[a].polled /\ mtxOwner = a

\* HeartbeatSentInTime, reported only when the heartbeat timed out while the
\* permit sat with such a parked waiter (not a future parked mid-transaction).
HeartbeatSentInTimeHandOff == HeartbeatSentInTime \/ ~HandOffToParked

=============================================================================
