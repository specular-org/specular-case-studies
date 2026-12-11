------------------------------ MODULE LockCore ------------------------------
(***************************************************************************)
(* Supporting module of base.tla: the sans-IO decision core.               *)
(*                                                                         *)
(* A line-by-line transcription of `lock_core::step` and its helpers       *)
(* (crates/lock-core/src/lib.rs, pinned 8cdb94a0) as pure operators.  The  *)
(* driver model (base.tla) calls Step exactly where client.rs:487 calls    *)
(* lock_core::step.  Nothing here is simplified: every branch of the Rust  *)
(* match is a branch below, cited by line.                                 *)
(*                                                                         *)
(* Encoding of Rust Options (uniformly typed, so TLC never compares        *)
(* values of different kinds):                                             *)
(*   Option<Record>      -> NoRec  (version 0; codec rejects version 0)    *)
(*   Option<u64> version -> 0                                              *)
(*   Option<Sent>        -> NoSent (nonce 0; client.rs:238-242 never draws *)
(*                          nonce 0)                                       *)
(*   Option<Observation> -> NoObs  (has = FALSE)                           *)
(* u64::MAX corners (lib.rs:278-282, 380-386, 410, 484) are unreachable    *)
(* within any model bound and are not represented.                         *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Lease,      \* cfg.lease, lib.rs:41: a waiter waits this long
    Hold,       \* cfg.hold,  lib.rs:44: the holder's validity window
    Poll,       \* cfg.poll,  lib.rs:47: a waiter re-reads this often
    Nobody      \* the owner field of an absent record

\* lib.rs:826-844 hold_window (hold < lease: holdSafe_lt_lease) and
\* lib.rs:854-863 config (poll >= 1).
ASSUME CoreConfigOK ==
    /\ Lease \in Nat /\ Hold \in Nat /\ Poll \in Nat
    /\ Poll >= 1 /\ Hold < Lease

----------------------------------------------------------------------------
\* Data (lib.rs:50-199)

\* lib.rs:53-59 Record; NoRec is `None` (absent).  released = TRUE matches
\* observe's reading of an absent record (lib.rs:253).
NoRec  == [owner |-> Nobody, fence |-> 0, version |-> 0, released |-> TRUE, writer |-> 0]
Present(r) == r.version > 0

\* lib.rs:64-68 Sent; lib.rs:73-79 Observation
NoSent == [nonce |-> 0, at |-> 0]
NoObs  == [has |-> FALSE, version |-> 0, released |-> FALSE, at |-> 0]

\* lib.rs:83-146 State.  One record shape; fields a variant does not carry
\* stay at their IdleState value.
IdleState ==
    [st |-> "Idle", deadline |-> 0, obs |-> NoObs, pending |-> NoSent,
     cur |-> NoSent, fence |-> 0, version |-> 0, lease_start |-> 0,
     release |-> FALSE]

Reading(d, prev, pend) ==                                   \* lib.rs:87-91
    [IdleState EXCEPT !.st = "Reading", !.deadline = d, !.obs = prev, !.pending = pend]
Waiting(d, o, pend) ==                                      \* lib.rs:93-97
    [IdleState EXCEPT !.st = "Waiting", !.deadline = d, !.obs = o, !.pending = pend]
Writing(d, f, c, pend) ==                                   \* lib.rs:100-106
    [IdleState EXCEPT !.st = "Writing", !.deadline = d, !.fence = f, !.cur = c, !.pending = pend]
Resolving(d, f, c, pend) ==                                 \* lib.rs:108-113
    [IdleState EXCEPT !.st = "Resolving", !.deadline = d, !.fence = f, !.cur = c, !.pending = pend]
Holding(f, v, ls, pend) ==                                  \* lib.rs:116-121
    [IdleState EXCEPT !.st = "Holding", !.fence = f, !.version = v,
                      !.lease_start = ls, !.pending = pend]
Renewing(f, v, ls, c, pend, rel) ==                         \* lib.rs:125-132
    [IdleState EXCEPT !.st = "Renewing", !.fence = f, !.version = v, !.lease_start = ls,
                      !.cur = c, !.pending = pend, !.release = rel]
RenewResolving(f, v, ls, c, pend, rel) ==                   \* lib.rs:135-142
    [IdleState EXCEPT !.st = "RenewResolving", !.fence = f, !.version = v, !.lease_start = ls,
                      !.cur = c, !.pending = pend, !.release = rel]
ReleasingState == [IdleState EXCEPT !.st = "Releasing"]     \* lib.rs:145

CoreStates == {"Idle", "Reading", "Waiting", "Writing", "Resolving",
               "Holding", "Renewing", "RenewResolving", "Releasing"}
HolderStates == {"Holding", "Renewing", "RenewResolving"}

\* lib.rs:150-171 Event
Ev(t)         == [type |-> t, rec |-> NoRec, deadline |-> 0]
EvAcquire(d)  == [Ev("Acquire") EXCEPT !.deadline = d]
EvRec(t, r)   == [Ev(t) EXCEPT !.rec = r]      \* ReadDone / CasConflict

\* lib.rs:175-199 Command
Cmd(t)         == [type |-> t, expect |-> 0, new |-> NoRec, until |-> 0, fence |-> 0]
CmdCas(e, n)   == [Cmd("Cas") EXCEPT !.expect = e, !.new = n]
CmdSleep(t)    == [Cmd("SleepUntil") EXCEPT !.until = t]
CmdAcquired(f) == [Cmd("Acquired") EXCEPT !.fence = f]

Out(s, c) == [s |-> s, c |-> c]

----------------------------------------------------------------------------
\* Helpers (lib.rs:201-465)

\* lib.rs:202-204
WrittenBy(me, r, s) ==
    s.nonce # 0 /\ r.owner = me /\ ~r.released /\ r.writer = s.nonce

\* lib.rs:208-222 own_write: [ok, at]
OwnWrite(me, r, c, pend) ==
    IF WrittenBy(me, r, c) THEN [ok |-> TRUE, at |-> c.at]             \* :209-211
    ELSE IF WrittenBy(me, r, pend) THEN [ok |-> TRUE, at |-> pend.at]  \* :212-219
    ELSE [ok |-> FALSE, at |-> 0]                                      \* :216-220

\* lib.rs:227-238 landed
Landed(me, r, pend) ==
    IF WrittenBy(me, r, pend) THEN [ok |-> TRUE, at |-> pend.at]
    ELSE [ok |-> FALSE, at |-> 0]

\* lib.rs:250-271 observe.  `r` absent: version None (0), released true.
Observe(r, prev, now) ==
    LET version  == r.version                                  \* :251-254
        released == IF Present(r) THEN r.released ELSE TRUE
        \* :256-265 keep the old timer only if the version is unchanged
        \* (same_version, :242-248)
        at == IF prev.has /\ prev.version = version THEN prev.at ELSE now
    IN [has |-> TRUE, version |-> version, released |-> released, at |-> at]

\* lib.rs:289-291 may_write
MayWrite(o, now) == o.released \/ (now >= o.at /\ now - o.at >= Lease)

\* lib.rs:299-312 wake_at
WakeAt(o, deadline, now) ==
    LET leaseEnd == IF o.at <= deadline /\ deadline - o.at >= Lease     \* :302
                    THEN o.at + Lease ELSE deadline                     \* :303-306
    IN IF now <= leaseEnd /\ leaseEnd - now > Poll                      \* :307
       THEN now + Poll ELSE leaseEnd                                    \* :308-311

\* lib.rs:315-364 decide
Decide(me, deadline, o, pend, now, nonce) ==
    IF now > deadline THEN Out(IdleState, Cmd("NotAcquired"))            \* :324-326
    ELSE IF MayWrite(o, now)                                            \* :327
    THEN LET v   == o.version + 1                                       \* :328 next_version (:274-285)
             new == [owner |-> me, fence |-> v, version |-> v,          \* :330-336
                     released |-> FALSE, writer |-> nonce]
             c   == [nonce |-> nonce, at |-> now]                       \* :337
         IN Out(Writing(deadline, v, c, pend), CmdCas(o.version, new))  \* :338-349
    ELSE Out(Waiting(deadline, o, pend),                                \* :353-363
             CmdSleep(WakeAt(o, deadline, now)))

\* lib.rs:366-376 hold
HoldRec(r, at) == Out(Holding(r.fence, r.version, at, NoSent), CmdAcquired(r.fence))

\* lib.rs:390-398 session_write
SessionWrite(me, fence, version, released, nonce) ==
    [owner |-> me, fence |-> fence, version |-> version,
     released |-> released, writer |-> nonce]

\* lib.rs:402-429 release_held (the version == u64::MAX arm, :418-427, is unreachable)
ReleaseHeld(me, fence, version, nonce) ==
    Out(ReleasingState, CmdCas(version, SessionWrite(me, fence, version + 1, TRUE, nonce)))

\* lib.rs:433-455 held
Held(me, fence, version, ls, pend, release, nonce) ==
    IF release THEN ReleaseHeld(me, fence, version, nonce)              \* :442-443
    ELSE Out(Holding(fence, version, ls, pend), Cmd("Nothing"))         \* :444-453

\* lib.rs:459-465 abandon
Abandon(release) ==
    IF release THEN Out(IdleState, Cmd("NotReleased"))
    ELSE Out(IdleState, Cmd("Expired"))

\* lib.rs:918-925 lease_start / lib.rs:910-915 is_valid
IsValid(s, now) ==
    /\ s.st \in HolderStates
    /\ now >= s.lease_start /\ now - s.lease_start <= Hold

\* lib.rs:931-938 fence
HasFence(s) == s.st \in HolderStates

\* lib.rs:901-907 condition_holds
ConditionHolds(expect, current) == current.version = expect

\* lib.rs:657-675 read
ReadCmd(deadline, prev, pend, now) ==
    IF now > deadline THEN Out(IdleState, Cmd("NotAcquired"))            \* :663-664
    ELSE Out(Reading(deadline, prev, pend), Cmd("Read"))                \* :665-673

----------------------------------------------------------------------------
\* lib.rs:468-654 step_holder

StepHolder(me, s, ev, now, nonce) ==
    CASE s.st = "Holding" ->                                            \* :477-506
           CASE ev.type = "Renew" ->                                    \* :483-503
                  LET c == [nonce |-> nonce, at |-> now] IN             \* :485
                  Out(Renewing(s.fence, s.version, s.lease_start, c, s.pending, FALSE),
                      CmdCas(s.version,                                 \* :495-498
                             SessionWrite(me, s.fence, s.version + 1, FALSE, nonce)))
             [] ev.type = "Release" ->                                  \* :504
                  ReleaseHeld(me, s.fence, s.version, nonce)
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :505
      [] s.st = "Renewing" ->                                           \* :507-583
           CASE ev.type = "CasOk" ->                                    \* :515 (bump, :380-386)
                  Held(me, s.fence, s.version + 1, s.cur.at, s.pending, s.release, nonce)
             [] ev.type = "CasConflict" ->                              \* :516-550
                  LET r == ev.rec  ow == OwnWrite(me, r, s.cur, s.pending) IN
                  IF Present(r) /\ r.fence = s.fence                    \* :517-518
                  THEN IF ow.ok                                         \* :519-521
                       THEN Held(me, s.fence, r.version, ow.at, NoSent, s.release, nonce)
                       ELSE IF r.owner = me /\ ~r.released              \* :523-539
                            THEN Held(me, s.fence, r.version, s.lease_start,
                                      s.pending, s.release, nonce)
                            ELSE Out(IdleState, Cmd("Lost"))            \* :540-542
                  ELSE Out(IdleState, Cmd("Lost"))                      \* :545-549
             [] ev.type = "CasUnknown" ->                               \* :551-569
                  IF ~IsValid(s, now) THEN Abandon(s.release)           \* :552-555
                  ELSE Out(RenewResolving(s.fence, s.version, s.lease_start,
                                          s.cur, s.pending, s.release),
                           Cmd("Read"))                                 \* :557-567
             [] ev.type = "Release" ->                                  \* :571-581
                  Out([s EXCEPT !.release = TRUE], Cmd("Nothing"))
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :582
      [] s.st = "RenewResolving" ->                                     \* :584-645
           CASE ev.type = "ReadDone" ->                                 \* :592-623
                  LET r == ev.rec  ow == OwnWrite(me, r, s.cur, s.pending) IN
                  IF Present(r) /\ r.owner = me /\ r.fence = s.fence /\ ~r.released  \* :594
                  THEN IF r.version = s.version                         \* :595-597 not landed yet
                       THEN Held(me, s.fence, s.version, s.lease_start, s.cur, s.release, nonce)
                       ELSE IF ow.ok                                    \* :599-602
                            THEN Held(me, s.fence, r.version, ow.at, NoSent, s.release, nonce)
                            ELSE Held(me, s.fence, r.version, s.lease_start,   \* :607-615
                                      s.pending, s.release, nonce)
                  ELSE Out(IdleState, Cmd("Lost"))                      \* :618-622
             [] ev.type = "ReadFailed" ->                               \* :624-632
                  IF ~IsValid(s, now) THEN Abandon(s.release)
                  ELSE Out(s, Cmd("Read"))
             [] ev.type = "Release" ->                                  \* :633-643
                  Out([s EXCEPT !.release = TRUE], Cmd("Nothing"))
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :644
      [] s.st = "Releasing" ->                                          \* :646-651
           IF ev.type \in {"CasOk", "CasConflict", "CasUnknown"}
           THEN Out(IdleState, Cmd("Released"))                         \* :647-649
           ELSE Out(s, Cmd("Nothing"))                                  \* :650
      [] OTHER -> Out(s, Cmd("Nothing"))                                \* :652

----------------------------------------------------------------------------
\* lib.rs:679-810 step

Step(me, s, ev, now, nonce) ==
    CASE s.st = "Idle" ->                                               \* :688-691
           IF ev.type = "Acquire"
           THEN ReadCmd(ev.deadline, NoObs, NoSent, now)                \* :689
           ELSE Out(s, Cmd("Nothing"))                                  \* :690
      [] s.st = "Reading" ->                                            \* :692-714
           CASE ev.type = "ReadDone" ->                                 \* :697-711
                  LET r == ev.rec  ld == Landed(me, r, s.pending) IN
                  IF Present(r) /\ ld.ok THEN HoldRec(r, ld.at)         \* :698-701
                  ELSE Decide(me, s.deadline, Observe(r, s.obs, now),   \* :702-710
                              s.pending, now, nonce)
             [] ev.type = "ReadFailed" ->                               \* :712
                  ReadCmd(s.deadline, s.obs, s.pending, now)
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :713
      [] s.st = "Waiting" ->                                            \* :715-729
           IF ev.type = "Wake"                                          \* :720-727
           THEN IF MayWrite(s.obs, now) \/ now > s.deadline             \* :721
                THEN Decide(me, s.deadline, s.obs, s.pending, now, nonce)  \* :722
                ELSE ReadCmd(s.deadline, s.obs, s.pending, now)         \* :725 poll
           ELSE Out(s, Cmd("Nothing"))                                  \* :728
      [] s.st = "Writing" ->                                            \* :730-774
           CASE ev.type = "CasOk" ->                                    \* :736-744
                  Out(Holding(s.fence, s.fence, s.cur.at, NoSent), CmdAcquired(s.fence))
             [] ev.type = "CasConflict" ->                              \* :745-757
                  LET r == ev.rec  ow == OwnWrite(me, r, s.cur, s.pending) IN
                  IF Present(r) /\ ow.ok THEN HoldRec(r, ow.at)         \* :746-747
                  ELSE Decide(me, s.deadline, Observe(r, NoObs, now),   \* :748-756
                              s.pending, now, nonce)
             [] ev.type = "CasUnknown" ->                               \* :758-772
                  IF now > s.deadline THEN Out(IdleState, Cmd("NotAcquired"))  \* :759-760
                  ELSE Out(Resolving(s.deadline, s.fence, s.cur, s.pending), Cmd("Read"))
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :773
      [] s.st = "Resolving" ->                                          \* :775-804
           CASE ev.type = "ReadDone" ->                                 \* :781-795
                  LET r == ev.rec  ow == OwnWrite(me, r, s.cur, s.pending) IN
                  IF Present(r) /\ ow.ok THEN HoldRec(r, ow.at)         \* :782-783
                  \* :784-794 not (yet) ours: `cur` becomes the pending
                  \* write; the older pending write is forgotten.
                  ELSE Decide(me, s.deadline, Observe(r, NoObs, now), s.cur, now, nonce)
             [] ev.type = "ReadFailed" ->                               \* :796-802
                  IF now > s.deadline THEN Out(IdleState, Cmd("NotAcquired"))
                  ELSE Out(s, Cmd("Read"))
             [] OTHER -> Out(s, Cmd("Nothing"))                         \* :803
      [] OTHER -> StepHolder(me, s, ev, now, nonce)                     \* :805-808

=============================================================================
