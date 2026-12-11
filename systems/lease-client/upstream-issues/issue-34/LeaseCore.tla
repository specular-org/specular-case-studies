------------------------------ MODULE LeaseCore ------------------------------
(***************************************************************************)
(* Pure transcription of the sans-IO decision core                         *)
(*   crates/lock-core/src/lib.rs   (marcbrooker/lease-client @ e45b920)    *)
(* No variables: every operator is a function of its arguments, as         *)
(* lock_core::step, settle, cas_outcome, condition_holds and is_valid are. *)
(* base.tla EXTENDS this module and calls Step exactly where the driver    *)
(* calls Driver::step (client.rs:490-501).                                 *)
(*                                                                         *)
(* Encodings (Rust Option -> TLA+):                                        *)
(*   Option<u64> version   : 0 = None (versions are >= 1: next_version     *)
(*                            starts at 1, lib.rs:274-285)                 *)
(*   Option<Record>        : NoRec (version 0) = None / absent record      *)
(*   Option<Sent>          : NoSent (nonce 0) = None (nonces are drawn in  *)
(*                            1..=i64::MAX, client.rs:239-249)             *)
(*   Option<Observation>   : NoObs (some = FALSE)                          *)
(*   Option<Millis>        : -1 = None                                     *)
(* Owner ids are the integers in Client (1..=i64::MAX, client.rs:693-696); *)
(* owner 0 never names a client.                                           *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    LEASE,   \* lock_core::Config.lease (lib.rs:41): how long a waiter waits
    HOLD,    \* lock_core::Config.hold  (lib.rs:44): the holder's validity window
    POLL,    \* lock_core::Config.poll  (lib.rs:47) = heartbeat period (lib.rs:854-862)
    U64MAX   \* stand-in for u64::MAX (lib.rs:278, 381, 410, 484); never reached in a run

-----------------------------------------------------------------------------
(* Record (lib.rs:51-59) *)
MkRec(o, f, v, rel, w) ==
    [owner |-> o, fence |-> f, version |-> v, released |-> rel, writer |-> w]
NoRec == MkRec(0, 0, 0, FALSE, 0)
IsAbsent(r) == r.version = 0

(* Sent (lib.rs:61-68) *)
MkSent(n, t) == [nonce |-> n, at |-> t]
NoSent == MkSent(0, 0)
IsSome(s) == s.nonce # 0

(* Observation (lib.rs:70-79) *)
MkObs(v, rel, t) == [some |-> TRUE, version |-> v, released |-> rel, at |-> t]
NoObs == [some |-> FALSE, version |-> 0, released |-> FALSE, at |-> 0]

(* State (lib.rs:81-146): one uniform record, unused fields at defaults.   *)
(* `ls` is lease_start.                                                    *)
MkSt(tag, dl, prev, obs, pend, fe, ve, ls, cur, rel) ==
    [tag |-> tag, deadline |-> dl, prev |-> prev, obs |-> obs, pending |-> pend,
     fence |-> fe, version |-> ve, ls |-> ls, cur |-> cur, release |-> rel]
Idle                 == MkSt("Idle", 0, NoObs, NoObs, NoSent, 0, 0, 0, NoSent, FALSE)
Reading(dl, pr, pe)  == MkSt("Reading", dl, pr, NoObs, pe, 0, 0, 0, NoSent, FALSE)
Waiting(dl, ob, pe)  == MkSt("Waiting", dl, NoObs, ob, pe, 0, 0, 0, NoSent, FALSE)
Writing(dl, fe, cu, pe)   == MkSt("Writing", dl, NoObs, NoObs, pe, fe, 0, 0, cu, FALSE)
Resolving(dl, fe, cu, pe) == MkSt("Resolving", dl, NoObs, NoObs, pe, fe, 0, 0, cu, FALSE)
Holding(fe, ve, ls, pe)   == MkSt("Holding", 0, NoObs, NoObs, pe, fe, ve, ls, NoSent, FALSE)
Renewing(fe, ve, ls, cu, pe, rel) ==
    MkSt("Renewing", 0, NoObs, NoObs, pe, fe, ve, ls, cu, rel)
RenewResolving(fe, ve, ls, cu, pe, rel) ==
    MkSt("RenewResolving", 0, NoObs, NoObs, pe, fe, ve, ls, cu, rel)
Releasing            == MkSt("Releasing", 0, NoObs, NoObs, NoSent, 0, 0, 0, NoSent, FALSE)

HolderTags == {"Holding", "Renewing", "RenewResolving"}

(* Event (lib.rs:148-171). `rec` carries ReadDone / CasConflict's          *)
(* Option<Record>; `deadline` carries Acquire's deadline.                 *)
MkEv(tag, dl, r) == [tag |-> tag, deadline |-> dl, rec |-> r]
EvAcquire(dl)     == MkEv("Acquire", dl, NoRec)
EvReadDone(r)     == MkEv("ReadDone", 0, r)
EvReadFailed      == MkEv("ReadFailed", 0, NoRec)
EvCasOk           == MkEv("CasOk", 0, NoRec)
EvCasConflict(r)  == MkEv("CasConflict", 0, r)
EvCasUnknown      == MkEv("CasUnknown", 0, NoRec)
EvWake            == MkEv("Wake", 0, NoRec)
EvRenew           == MkEv("Renew", 0, NoRec)
EvRelease         == MkEv("Release", 0, NoRec)

(* Command (lib.rs:173-199) *)
MkCmd(tag, ex, new, t, fe) == [tag |-> tag, expect |-> ex, new |-> new, t |-> t, fence |-> fe]
CmdNothing        == MkCmd("Nothing", 0, NoRec, 0, 0)
CmdRead           == MkCmd("Read", 0, NoRec, 0, 0)
CmdCas(ex, new)   == MkCmd("Cas", ex, new, 0, 0)
CmdSleepUntil(t)  == MkCmd("SleepUntil", 0, NoRec, t, 0)
CmdAcquired(fe)   == MkCmd("Acquired", 0, NoRec, 0, fe)
CmdNotAcquired    == MkCmd("NotAcquired", 0, NoRec, 0, 0)
CmdLost           == MkCmd("Lost", 0, NoRec, 0, 0)
CmdReleased       == MkCmd("Released", 0, NoRec, 0, 0)
CmdNotReleased    == MkCmd("NotReleased", 0, NoRec, 0, 0)
CmdExpired        == MkCmd("Expired", 0, NoRec, 0, 0)

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b

-----------------------------------------------------------------------------
(* lib.rs:201-204 written_by *)
WrittenBy(me, r, s) == r.owner = me /\ ~r.released /\ r.writer = s.nonce

(* lib.rs:206-222 own_write: the send time of cur or pending if it wrote r *)
OwnWrite(me, r, cur, pending) ==
    IF WrittenBy(me, r, cur) THEN cur.at                               \* :209-211
    ELSE IF IsSome(pending)                                            \* :212-221
         THEN IF WrittenBy(me, r, pending) THEN pending.at ELSE -1
         ELSE -1

(* lib.rs:224-238 landed *)
Landed(me, r, pending) ==
    IF IsSome(pending)
    THEN IF WrittenBy(me, r, pending) THEN pending.at ELSE -1
    ELSE -1

(* lib.rs:240-248 same_version; with 0 = None, plain equality is exact *)
SameVersion(a, b) == a = b

(* lib.rs:250-271 observe *)
Observe(r, prev, now) ==
    LET version  == IF IsAbsent(r) THEN 0 ELSE r.version              \* :251-254
        released == IF IsAbsent(r) THEN TRUE ELSE r.released
        at == IF prev.some                                              \* :256-265
              THEN IF SameVersion(prev.version, version) THEN prev.at ELSE now
              ELSE now
    IN MkObs(version, released, at)

(* lib.rs:273-285 next_version (0 = None) *)
NextVersion(v) == IF v = 0 THEN 1 ELSE IF v < U64MAX THEN v + 1 ELSE 0

(* lib.rs:287-291 may_write *)
MayWrite(obs, now) == obs.released \/ (now >= obs.at /\ now - obs.at >= LEASE)

(* lib.rs:293-312 wake_at *)
WakeAt(obs, deadline, now) ==
    LET leaseEnd == IF obs.at <= deadline /\ deadline - obs.at >= LEASE  \* :302-306
                    THEN obs.at + LEASE ELSE deadline
    IN IF now <= leaseEnd /\ leaseEnd - now > POLL                       \* :307-311
       THEN now + POLL ELSE leaseEnd

(* lib.rs:314-364 decide *)
Decide(me, deadline, obs, pending, now, nonce) ==
    IF now > deadline THEN <<Idle, CmdNotAcquired>>                      \* :324-326
    ELSE IF MayWrite(obs, now)                                           \* :327
         THEN LET v == NextVersion(obs.version) IN                       \* :328
              IF v # 0
              THEN <<Writing(deadline, v, MkSent(nonce, now), pending),  \* :329-349
                     CmdCas(obs.version, MkRec(me, v, v, FALSE, nonce))>>
              ELSE <<Idle, CmdNotAcquired>>                              \* :351
         ELSE <<Waiting(deadline, obs, pending),                         \* :353-362
                CmdSleepUntil(WakeAt(obs, deadline, now))>>

(* lib.rs:366-376 hold *)
Hold(r, at) == <<Holding(r.fence, r.version, at, NoSent), CmdAcquired(r.fence)>>

(* lib.rs:378-386 bump *)
Bump(v) == IF v < U64MAX THEN v + 1 ELSE v

(* lib.rs:388-398 session_write *)
SessionWrite(me, fe, ve, rel, nonce) == MkRec(me, fe, ve, rel, nonce)

(* lib.rs:400-429 release_held *)
ReleaseHeld(me, fe, ve, ls, pending, nonce) ==
    IF ve < U64MAX
    THEN <<Releasing, CmdCas(ve, SessionWrite(me, fe, ve + 1, TRUE, nonce))>>  \* :410-417
    ELSE <<Holding(fe, ve, ls, pending), CmdNothing>>                         \* :418-427

(* lib.rs:431-455 held *)
Held(me, fe, ve, ls, pending, rel, nonce) ==
    IF rel THEN ReleaseHeld(me, fe, ve, ls, pending, nonce)
    ELSE <<Holding(fe, ve, ls, pending), CmdNothing>>

(* lib.rs:457-465 abandon *)
Abandon(rel) == IF rel THEN <<Idle, CmdNotReleased>> ELSE <<Idle, CmdExpired>>

(* lib.rs:1022-1030 lease_start (-1 = None) *)
LeaseStart(s) == IF s.tag \in HolderTags THEN s.ls ELSE -1

(* lib.rs:1014-1020 is_valid *)
IsValid(s, now) ==
    LET st == LeaseStart(s) IN st # -1 /\ now >= st /\ now - st <= HOLD

(* lib.rs:1032-1043 fence (-1 = None) *)
FenceOf(s) == IF s.tag \in HolderTags THEN s.fence ELSE -1

-----------------------------------------------------------------------------
(* lib.rs:467-654 step_holder *)
StepHolder(me, s, ev, now, nonce) ==
  CASE s.tag = "Holding" ->                                              \* :477-506
         CASE ev.tag = "Renew" ->                                        \* :483-503
                IF s.version < U64MAX
                THEN <<Renewing(s.fence, s.version, s.ls, MkSent(nonce, now), s.pending, FALSE),
                       CmdCas(s.version, SessionWrite(me, s.fence, s.version + 1, FALSE, nonce))>>
                ELSE <<s, CmdNothing>>
           [] ev.tag = "Release" ->                                      \* :504
                ReleaseHeld(me, s.fence, s.version, s.ls, s.pending, nonce)
           [] OTHER -> <<s, CmdNothing>>                                 \* :505
    [] s.tag = "Renewing" ->                                             \* :507-583
         CASE ev.tag = "CasOk" ->                                        \* :515
                Held(me, s.fence, Bump(s.version), s.cur.at, s.pending, s.release, nonce)
           [] ev.tag = "CasConflict" ->                                  \* :516-550
                IF ~IsAbsent(ev.rec)
                THEN IF ev.rec.fence = s.fence                           \* :518
                     THEN LET at == OwnWrite(me, ev.rec, s.cur, s.pending) IN
                          IF at # -1                                     \* :521 own heartbeat landed
                          THEN Held(me, s.fence, ev.rec.version, at, NoSent, s.release, nonce)
                          ELSE IF ev.rec.owner = me /\ ~ev.rec.released  \* :523-539 untracked own write
                               THEN Held(me, s.fence, ev.rec.version, s.ls, s.pending, s.release, nonce)
                               ELSE <<Idle, CmdLost>>                    \* :541
                     ELSE <<Idle, CmdLost>>                              \* :546
                ELSE <<Idle, CmdLost>>                                   \* :549
           [] ev.tag = "CasUnknown" ->                                   \* :551-569
                IF ~IsValid(s, now)
                THEN Abandon(s.release)                                  \* :552-555
                ELSE <<RenewResolving(s.fence, s.version, s.ls, s.cur, s.pending, s.release),
                       CmdRead>>                                         \* :557-567
           [] ev.tag = "Release" ->                                      \* :571-581
                <<Renewing(s.fence, s.version, s.ls, s.cur, s.pending, TRUE), CmdNothing>>
           [] OTHER -> <<s, CmdNothing>>                                 \* :582
    [] s.tag = "RenewResolving" ->                                       \* :584-645
         CASE ev.tag = "ReadDone" ->                                     \* :592-623
                IF ~IsAbsent(ev.rec)
                THEN IF ev.rec.owner = me /\ ev.rec.fence = s.fence /\ ~ev.rec.released  \* :594
                     THEN IF ev.rec.version = s.version                  \* :595-597 not landed yet
                          THEN Held(me, s.fence, s.version, s.ls, s.cur, s.release, nonce)
                          ELSE LET at == OwnWrite(me, ev.rec, s.cur, s.pending) IN   \* :599-616
                               IF at # -1
                               THEN Held(me, s.fence, ev.rec.version, at, NoSent, s.release, nonce)
                               ELSE Held(me, s.fence, ev.rec.version, s.ls, s.pending, s.release, nonce)
                     ELSE <<Idle, CmdLost>>                              \* :619
                ELSE <<Idle, CmdLost>>                                   \* :622
           [] ev.tag = "ReadFailed" ->                                   \* :624-632
                IF ~IsValid(s, now) THEN Abandon(s.release) ELSE <<s, CmdRead>>
           [] ev.tag = "Release" ->                                      \* :633-643
                <<RenewResolving(s.fence, s.version, s.ls, s.cur, s.pending, TRUE), CmdNothing>>
           [] OTHER -> <<s, CmdNothing>>                                 \* :644
    [] s.tag = "Releasing" ->                                            \* :646-651
         IF ev.tag \in {"CasOk", "CasConflict", "CasUnknown"}
         THEN <<Idle, CmdReleased>>
         ELSE <<s, CmdNothing>>
    [] OTHER -> <<s, CmdNothing>>                                        \* :652

(* lib.rs:656-675 read *)
ReadCmd(deadline, prev, pending, now) ==
    IF now > deadline THEN <<Idle, CmdNotAcquired>>
    ELSE <<Reading(deadline, prev, pending), CmdRead>>

(* lib.rs:677-810 step: one transition; `now` the local time, `nonce` fresh *)
Step(me, s, ev, now, nonce) ==
  CASE s.tag = "Idle" ->                                                 \* :688-691
         IF ev.tag = "Acquire" THEN ReadCmd(ev.deadline, NoObs, NoSent, now)
         ELSE <<s, CmdNothing>>
    [] s.tag = "Reading" ->                                              \* :692-714
         CASE ev.tag = "ReadDone" ->
                IF ~IsAbsent(ev.rec)
                THEN LET at == Landed(me, ev.rec, s.pending) IN          \* :698
                     IF at # -1 THEN Hold(ev.rec, at)                    \* :701 pending landed late
                     ELSE Decide(me, s.deadline, Observe(ev.rec, s.prev, now),
                                 s.pending, now, nonce)                  \* :702-705
                ELSE Decide(me, s.deadline, Observe(NoRec, s.prev, now),
                            s.pending, now, nonce)                       \* :707-710
           [] ev.tag = "ReadFailed" -> ReadCmd(s.deadline, s.prev, s.pending, now)  \* :712
           [] OTHER -> <<s, CmdNothing>>                                 \* :713
    [] s.tag = "Waiting" ->                                              \* :715-729
         IF ev.tag = "Wake"
         THEN IF MayWrite(s.obs, now) \/ now > s.deadline                \* :721
              THEN Decide(me, s.deadline, s.obs, s.pending, now, nonce)  \* :722
              ELSE ReadCmd(s.deadline, s.obs, s.pending, now)            \* :725 poll
         ELSE <<s, CmdNothing>>
    [] s.tag = "Writing" ->                                              \* :730-774
         CASE ev.tag = "CasOk" ->                                        \* :736-744
                <<Holding(s.fence, s.fence, s.cur.at, NoSent), CmdAcquired(s.fence)>>
           [] ev.tag = "CasConflict" ->                                  \* :745-757
                IF ~IsAbsent(ev.rec)
                THEN LET at == OwnWrite(me, ev.rec, s.cur, s.pending) IN
                     IF at # -1 THEN Hold(ev.rec, at)                    \* :747
                     ELSE Decide(me, s.deadline, Observe(ev.rec, NoObs, now),
                                 s.pending, now, nonce)                  \* :749-750 (#6: timer restarts)
                ELSE Decide(me, s.deadline, Observe(NoRec, NoObs, now),
                            s.pending, now, nonce)                       \* :754-755
           [] ev.tag = "CasUnknown" ->                                   \* :758-772
                IF now > s.deadline THEN <<Idle, CmdNotAcquired>>
                ELSE <<Resolving(s.deadline, s.fence, s.cur, s.pending), CmdRead>>
           [] OTHER -> <<s, CmdNothing>>                                 \* :773
    [] s.tag = "Resolving" ->                                            \* :775-804
         CASE ev.tag = "ReadDone" ->                                     \* :781-795
                IF ~IsAbsent(ev.rec)
                THEN LET at == OwnWrite(me, ev.rec, s.cur, s.pending) IN
                     IF at # -1 THEN Hold(ev.rec, at)                    \* :783
                     ELSE Decide(me, s.deadline, Observe(ev.rec, NoObs, now),
                                 s.cur, now, nonce)                      \* :787-788 cur becomes pending
                ELSE Decide(me, s.deadline, Observe(NoRec, NoObs, now),
                            s.cur, now, nonce)                           \* :792-793
           [] ev.tag = "ReadFailed" ->                                   \* :796-802
                IF now > s.deadline THEN <<Idle, CmdNotAcquired>> ELSE <<s, CmdRead>>
           [] OTHER -> <<s, CmdNothing>>                                 \* :803
    [] s.tag \in {"Holding", "Renewing", "RenewResolving", "Releasing"} ->
         StepHolder(me, s, ev, now, nonce)                               \* :805-808

-----------------------------------------------------------------------------
(* lib.rs:895-907 condition_holds; expect 0 = None, cur NoRec = absent *)
ConditionHolds(expect, cur) ==
    \/ (expect = 0 /\ IsAbsent(cur))
    \/ (expect # 0 /\ ~IsAbsent(cur) /\ cur.version = expect)

(* lib.rs:909-939 settle: Attempt in {"Applied","NotApplied","Unknown"} *)
Settle(attempts, last) ==
    CASE last = "Applied"    -> "Applied"
      [] last = "NotApplied" -> IF attempts = 1 THEN "NotApplied" ELSE "Unknown"
      [] last = "Unknown"    -> "Unknown"

(* lib.rs:941-1012 cas_outcome.                                            *)
(*   write: [t \in {"Applied","NotApplied","Unknown","Fatal"}, certain]    *)
(*   read : [t \in {"Record","Transient","Fatal"}, rec]                   *)
(* Result: CasVerdict in {"Ok","Conflict","Unknown","Fatal"}.             *)
CasOutcomeV(expect, write, read) ==
    CASE write.t = "Applied" -> "Ok"                                      \* :989
      [] write.t = "Unknown" -> "Unknown"                                 \* :990
      [] write.t = "Fatal"   -> "Fatal"                                   \* :991
      [] write.t = "NotApplied" ->                                        \* :992-1010
           CASE read.t = "Record" ->
                  IF ConditionHolds(expect, read.rec) THEN "Unknown" ELSE "Conflict"
             [] read.t = "Transient" -> "Unknown"
             [] read.t = "Fatal" -> IF write.certain THEN "Fatal" ELSE "Unknown"
=============================================================================
