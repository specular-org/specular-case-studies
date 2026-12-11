------------------------------- MODULE base -------------------------------
(***************************************************************************)
(* lease-client at 08ebed8: the Aurora DSQL backend (DsqlStore) and its    *)
(* caller, the driver (client.rs).                                        *)
(*                                                                         *)
(* Category B (concurrent runtime): one connection held in a slot behind  *)
(* a FIFO tokio::sync::Mutex, shared by every key's holder task and by the *)
(* application's calls; a spawned connect task; cancellation clean-up     *)
(* (Discard, Transaction::drop); a reconnect pacer.  The DSQL server and   *)
(* the network are the environment.                                       *)
(*                                                                         *)
(* Source paths are relative to the repository root:                      *)
(*   dsql.rs   = crates/lock-client/src/dsql.rs                           *)
(*   client.rs = crates/lock-client/src/client.rs                         *)
(*   lib.rs    = crates/lock-core/src/lib.rs                              *)
(*   tp/ = tokio-postgres 0.7.18, tk/ = tokio 1.54.1 (locked sources)     *)
(*                                                                         *)
(* GRANULARITY.  Each request action is one poll of the store future,     *)
(* from one pending .await to the next pending .await (or to its return): *)
(* that is the unit that is atomic with respect to the future being       *)
(* dropped, timed out or left unpolled.  Pending points are               *)
(*   "queued"   self.conn.lock().await              (dsql.rs:388)         *)
(*   "connwait" h.await on the connect JoinHandle   (dsql.rs:406)         *)
(*   "fwait"    a statement's response inside f     (dsql.rs:435)         *)
(* The mutex hand-off on release (ReleaseMutex, tk/sync/batch_semaphore.rs *)
(* :334-364) is a separate step from the waiter's next poll (ReqProceed). *)
(* Each statement is one request/response round trip (tokio-postgres's    *)
(* named prepare round trip is folded into it; Q bounds the pair).        *)
(*                                                                         *)
(* TIME is relative: every deadline is a countdown and every age a         *)
(* saturating counter, so the state space is finite without a time       *)
(* horizon.  Tick advances all of them by one.  Polled futures, healthy   *)
(* servers and running connects are urgent: time cannot pass while one of *)
(* them can (or must) take a step (Urgent).  Unpolled application futures *)
(* and silent connections are never urgent.                               *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Keys,          \* keys whose lease this LockClient holds (one holder task each)
    Apps,          \* application call slots (each one store future at a time)
    AppKind,       \* [Apps -> {"fenced", "dread", "sread"}]
                   \*   fenced: DsqlStore::fenced (dsql.rs:501-507), no deadline
                   \*   dread : a driver-style read polled by the application:
                   \*           LockClient::read (client.rs:813-815) or a read of
                   \*           LockClient::acquire (client.rs:566), rpc_timeout
                   \*   sread : client.store().read() (client.rs:762-764), no deadline
    AppKey,        \* [Apps -> Keys]: the lease whose guard (or key) the call uses
    ConnIds,       \* connection identities, a set of positive integers (an
                   \*   id is reused once its connection is gone)
    Stmts,         \* the caller's statements in a fenced call: sequence over
                   \*   "w" (a write to another table), "c" (COMMIT), "r" (ROLLBACK)
    R,             \* Config::rpc_timeout, in ticks (client.rs:60)
    Q,             \* longest time a healthy server takes to answer one message
    C,             \* longest time a connect takes while the endpoint is healthy
    P,             \* Config::heartbeat_period (client.rs:57)
    H,             \* the hold window, Config::hold (client.rs:111-124)
    BackoffMax,    \* longest retry backoff before a failed read is retried
    RcBase,        \* Reconnect::BASE (dsql.rs:78), in ticks
    RcMax,         \* Reconnect::MAX (dsql.rs:79), in ticks
    ErrAfterCommit,\* BOOLEAN: the server may report a SQLSTATE after a durable
                   \*   commit (dsql.rs:292-298 asserts this for COMMIT)
    InitReady      \* BOOLEAN: the store starts with a live connection in its slot

ASSUME /\ Keys # {} /\ Keys \cap Apps = {}
       /\ AppKind \in [Apps -> {"fenced", "dread", "sread"}]
       /\ AppKey \in [Apps -> Keys]
       /\ ConnIds \subseteq Nat \ {0} /\ ConnIds # {}
       /\ Stmts \in Seq({"w", "c", "r"})
       /\ \A x \in {R, Q, C, P, H, BackoffMax, RcBase, RcMax} : x \in Nat
       /\ R >= 1 /\ P >= 1 /\ BackoffMax >= 1 /\ RcBase >= 1 /\ RcMax >= RcBase
       \* client.rs:178-190 (lock_core::heartbeat_fits): max(P, R) + R < H
       /\ (IF P > R THEN P ELSE R) + R < H
       /\ ErrAfterCommit \in BOOLEAN /\ InitReady \in BOOLEAN

-----------------------------------------------------------------------------
(* Helpers *)

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
Range(s) == {s[i] : i \in DOMAIN s}

RECURSIVE Pow2(_)
Pow2(n) == IF n = 0 THEN 1 ELSE 2 * Pow2(n - 1)

Actors   == Keys \cup Apps
NoActor  == "none"
NoConn   == 0
DefKey   == CHOOSE k \in Keys : TRUE

\* Request kinds.  hb = a heartbeat cas, rd = a resolving read (holder task).
ReadKinds   == {"rd", "dread", "sread"}
TimedKinds  == {"hb", "rd", "dread"}          \* wrapped in timeout(rpc_timeout)
PendingPcs  == {"queued", "connwait", "fwait"}
Finished    == {"ok", "err_t", "err_f", "panic"}
ErrCodes    == {"e40001", "eOther", "eFatal"} \* 40001 / any other SQLSTATE /
                                               \* classify's fatal set (dsql.rs:263-267)

\* Reconnect delay (dsql.rs:95-103): BASE doubled per consecutive failure,
\* capped at MAX; the jittered value lies in [d/2, d].
D(k) == IF k = 0 THEN 0 ELSE Min(RcBase * Pow2(k - 1), RcMax)
FailCap == CHOOSE k \in 1..32 : D(k) >= RcMax /\ \A i \in 1..(k - 1) : D(i) < RcMax
JitterSet(d) == (d \div 2)..d

NoNonce == <<"none", 0>>
NoRec   == [owner |-> "none", fence |-> 0, version |-> 0, released |-> FALSE,
            writer |-> NoNonce]
InitRec(k) == [owner |-> "M", fence |-> 1, version |-> 1, released |-> FALSE,
               writer |-> <<k, 0>>]

\* Answers delivered to a waiting request (one record shape for all).
NoResp     == [k |-> "none", n |-> 0, e |-> "none", row |-> NoRec]
RespN(x)   == [NoResp EXCEPT !.k = "n", !.n = x]
RespOk     == [NoResp EXCEPT !.k = "ok"]
RespErr(e) == [NoResp EXCEPT !.k = "err", !.e = e]
RespClosed == [NoResp EXCEPT !.k = "closed"]
RespRow(r) == IF r.owner = "none" THEN [NoResp EXCEPT !.k = "absent"]
              ELSE [NoResp EXCEPT !.k = "row", !.row = r]

\* Server-side transaction state of one session.
NoTx == [open |-> FALSE, aborted |-> FALSE, owner |-> NoActor, call |-> 0,
         key |-> DefKey, snap |-> -1, lock |-> FALSE, writes |-> 0, fence |-> 0]

FreeConn == [st |-> "free", net |-> "up", orphan |-> FALSE, removed |-> FALSE,
             inbox |-> <<>>, tx |-> NoTx]
OpenConn == [FreeConn EXCEPT !.st = "open"]

\* A closed session: nothing queued, no transaction (the server rolls back an
\* open one).  Only `removed` still matters (DiscardedNeverReinstalled).
ClosedConn(cc) == [FreeConn EXCEPT !.st = "closed", !.removed = cc.removed]

\* A discarded client's connection task sends Terminate as soon as nothing
\* is outstanding (tp/connection.rs:211-226).  A silent connection's answers
\* never arrive, so it never terminates.
AfterPop(cc) == IF cc.orphan /\ cc.st = "open" /\ cc.net = "up" /\ cc.inbox = <<>>
                THEN ClosedConn(cc) ELSE cc

NoTask    == [st |-> "none", conn |-> NoConn, left |-> 0, age |-> 0]
RcInit    == [fails |-> 0, hold |-> 0, last |-> "none", failAge |-> 0, fullD |-> 0]
PaceInit  == [k |-> 0, age |-> 0]
NoSent    == [n |-> 0, age |-> 0]

KeyOf(a) == IF a \in Keys THEN a ELSE AppKey[a]

IdleReq(a) ==
    [kind |-> "none", pc |-> "idle", ttl |-> -1, polled |-> TRUE,
     conn |-> NoConn, step |-> "none", si |-> 0, resp |-> NoResp,
     tx |-> "none", out |-> "none", orec |-> NoRec, key |-> KeyOf(a),
     expect |-> -1, nonce |-> NoNonce, call |-> 0, sent |-> FALSE,
     clean |-> TRUE, src |-> "none", errAge |-> 0, errD |-> 0]

\* lease_start = 0 at the acquire's send time; the first heartbeat is due
\* one period later (client.rs:1056-1063).
HolderInit(k) ==
    [st |-> "Holding", fence |-> 1, version |-> 1, la |-> 0, cur |-> NoSent,
     pend |-> NoSent, beat |-> P, mode |-> "timer", wake |-> 0, hb |-> 0,
     ok |-> FALSE]

-----------------------------------------------------------------------------
VARIABLES
    \* tokio::sync::Mutex<Slot> (dsql.rs:45): the permit holder and the FIFO
    \* wait list (tk/sync/mutex.rs:20 "guaranteed FIFO")
    mtxOwner, mtxQueue,
    \* Slot::{Empty, Connecting(h), Ready(c)} (dsql.rs:110-116); slotLive is
    \* a ghost: the connection was open when it was installed (D-7)
    slot, slotConn, slotLive,
    \* the connect task spawned by spawn_connect (dsql.rs:349-361); liveTasks
    \* (ghost) counts spawned tasks whose result has not been taken
    ctask, liveTasks,
    \* Reconnect {failures, not_before, last} (dsql.rs:71-75), with ghosts
    \* failAge/fullD: the age of the failed connect it was set from, and the
    \* full delay README "Retries and load" promises for it
    rc,
    \* connections: tokio-postgres Client + Connection task + server session
    conn,
    \* the store future in flight for each actor (one per actor)
    rq,
    \* each key's holder task (client.rs:1043-1169) running lib.rs step_holder
    hs,
    \* number of calls each application slot has made
    calls,
    \* the database: lock records, per-row commit counter (OCC), applied
    \* heartbeat writes, committed fenced transactions, P3 bookkeeping
    rec, rowSeq, appliedW, committed, maxFence, p3bad,
    \* ghosts: pacing as README promises it, and violation flags
    pace, pacingBad, dstreak, leak

mtxVars   == <<mtxOwner, mtxQueue>>
slotVars  == <<slot, slotConn, slotLive, ctask, liveTasks, rc>>
dbVars    == <<rec, rowSeq, appliedW, committed, maxFence, p3bad>>
ghostVars == <<pace, pacingBad, dstreak, leak>>
vars == <<mtxVars, slotVars, conn, rq, hs, calls, dbVars, ghostVars>>

-----------------------------------------------------------------------------
TypeOK ==
    /\ mtxOwner \in Actors \cup {NoActor}
    /\ mtxQueue \in Seq(Actors)
    /\ slot \in {"Empty", "Connecting", "Ready"}
    /\ slotConn \in ConnIds \cup {NoConn}
    /\ slotLive \in BOOLEAN
    /\ ctask.st \in {"none", "running", "stalled"} \cup Finished
    /\ liveTasks \in Nat
    /\ rc.last \in {"none", "T", "F"} /\ rc.hold \in Nat /\ rc.fails \in Nat
    /\ \A c \in ConnIds :
         /\ conn[c].st \in {"free", "open", "closed"}
         /\ conn[c].net \in {"up", "silent"}
         /\ conn[c].orphan \in BOOLEAN /\ conn[c].removed \in BOOLEAN
    /\ \A a \in Actors :
         /\ rq[a].kind \in {"none", "hb", "rd", "fenced", "dread", "sread"}
         /\ rq[a].pc \in {"idle", "start", "done"} \cup PendingPcs
         /\ rq[a].tx \in {"none", "begun", "open", "done"}
         /\ rq[a].polled \in BOOLEAN
    /\ \A k \in Keys :
         /\ hs[k].st \in {"Holding", "Renewing", "RenewResolving", "Expired",
                          "Lost", "Failed", "Dropped"}
         /\ hs[k].mode \in {"timer", "req", "backoff", "end"}
         /\ hs[k].la \in 0..(H + 1)
    /\ calls \in [Apps -> Nat]
    /\ p3bad \in BOOLEAN /\ leak \in BOOLEAN /\ pacingBad \in BOOLEAN
    /\ dstreak \in 0..2

LowestOf(S) == CHOOSE c \in S : \A d \in S : c <= d
FirstConn == LowestOf(ConnIds)

\* The store as the lease's acquire left it: either with a live connection in
\* its slot (ready) or with an empty slot.  Each key's record names this
\* client's session at fence 1, version 1.
InitWith(ready) ==
    /\ mtxOwner = NoActor
    /\ mtxQueue = <<>>
    /\ slot = IF ready THEN "Ready" ELSE "Empty"
    /\ slotConn = IF ready THEN FirstConn ELSE NoConn
    /\ slotLive = TRUE
    /\ ctask = NoTask
    /\ liveTasks = 0
    /\ rc = RcInit
    /\ conn = [c \in ConnIds |->
                 IF ready /\ c = FirstConn THEN OpenConn ELSE FreeConn]
    /\ rq = [a \in Actors |-> IdleReq(a)]
    /\ hs = [k \in Keys |-> HolderInit(k)]
    /\ calls = [a \in Apps |-> 0]
    /\ rec = [k \in Keys |-> InitRec(k)]
    /\ rowSeq = [k \in Keys |-> 0]
    /\ appliedW = {}
    /\ committed = {}
    /\ maxFence = [k \in Keys |-> 0]
    /\ p3bad = FALSE
    /\ pace = PaceInit
    /\ pacingBad = FALSE
    /\ dstreak = 0
    /\ leak = FALSE

Init == InitWith(InitReady)

-----------------------------------------------------------------------------
(***************************************************************************)
(* The connection mutex                                                   *)
(***************************************************************************)

\* Dropping the guard (or an Acquire future that was already handed the
\* permit): tokio's batch semaphore assigns the permit to the oldest waiter,
\* dequeues it and wakes it (tk/sync/batch_semaphore.rs:334-364).  Nothing
\* checks that the waiter will ever be polled again.
ReleaseMutex ==
    IF mtxQueue = <<>>
    THEN /\ mtxOwner' = NoActor
         /\ mtxQueue' = <<>>
    ELSE /\ mtxOwner' = Head(mtxQueue)
         /\ mtxQueue' = Tail(mtxQueue)

KeepMutex(a) == /\ mtxOwner' = a
                /\ mtxQueue' = mtxQueue

(***************************************************************************)
(* Messages and sending                                                   *)
(***************************************************************************)

\* One request/response round trip sent by actor a.  fire = fire-and-forget
\* (a ROLLBACK queued by Transaction::drop or RollbackIfNotDone), whose
\* answer nobody reads.  due counts down the healthy server's answer bound.
Msg(a, step, si, fire) ==
    [from |-> a, call |-> rq[a].call, step |-> step, si |-> si, fire |-> fire,
     key |-> rq[a].key, expect |-> rq[a].expect, nonce |-> rq[a].nonce,
     fence |-> hs[rq[a].key].fence, due |-> Q]

\* tokio-postgres Client::send: an unbounded channel to the connection task.
\* It fails at once, without sending, if the connection task has ended.
Push(cn, c, m) == IF cn[c].st = "open"
                  THEN [cn EXCEPT ![c].inbox = Append(@, m)]
                  ELSE cn
RespAfterSend(cn, c) == IF cn[c].st = "open" THEN NoResp ELSE RespClosed

\* The request now waits (pending) for the answer to `step` on c.
Await(req, cn, c, step, si) ==
    [req EXCEPT !.pc = "fwait", !.conn = c, !.step = step, !.si = si,
                !.resp = RespAfterSend(cn, c)]

\* A Transaction (or the BEGIN guard) dropped before it was done queues a
\* fire-and-forget ROLLBACK (tp/transaction.rs:33-42,
\* tp/transaction_builder.rs:109-136, tp/client.rs:775-787).
CleanupRollback(a, c, cn) == Push(cn, c, Msg(a, "rollback", 0, TRUE))

FirstStep(kind) == CASE kind = "hb"        -> "write"
                     [] kind \in ReadKinds -> "select"
                     [] kind = "fenced"    -> "begin"

\* dsql.rs:428-435: arm Discard and run f(client) until its first await.
\*   cas    -> c.execute(UPDATE ...)              (dsql.rs:717-727)
\*   read   -> read_on: client.query(SELECT ...)  (dsql.rs:448-449)
\*   fenced -> c.transaction(): START TRANSACTION (dsql.rs:556)
StartF(a, c, cn) ==
    LET s  == FirstStep(rq[a].kind)
        w0 == Await(rq[a], cn, c, s, 0)
        w1 == [w0 EXCEPT
                 !.tx   = IF rq[a].kind = "fenced" THEN "begun" ELSE @,
                 !.sent = @ \/ (rq[a].kind = "hb" /\ cn[c].st = "open")]
    IN [nrq |-> [rq EXCEPT ![a] = w1], ncn |-> Push(cn, c, Msg(a, s, 0, FALSE))]

(***************************************************************************)
(* Outcomes                                                               *)
(***************************************************************************)

DoneReq(req, out, orec) ==
    [req EXCEPT !.pc = "done", !.out = out, !.orec = orec, !.conn = NoConn,
                !.step = "none", !.si = 0, !.resp = NoResp, !.ttl = -1,
                !.tx = "none"]

\* with_conn returned Err(e) before running f (nothing was sent):
\*   cas   : Transient -> Unknown, Fatal -> Fatal       (dsql.rs:747-751)
\*   read  : the StoreError is passed through            (dsql.rs:687-691)
\*   fenced: Transient -> Retry, Fatal -> Fatal          (dsql.rs:578-579)
ConnErrOut(kind, e) ==
    CASE kind = "hb"        -> IF e = "F" THEN "Fatal" ELSE "Unknown"
      [] kind \in ReadKinds -> IF e = "F" THEN "Fatal" ELSE "Transient"
      [] kind = "fenced"    -> IF e = "F" THEN "Fatal" ELSE "Retry"

\* src (ghost) says where the error came from, for HoldOffDatedFromFailure:
\* errAge is the age of the failed connect it reports, errD the full delay.
ConnErrDone(req, e, src, age, d) ==
    [DoneReq(req, ConnErrOut(req.kind, e), NoRec) EXCEPT
        !.src = src, !.errAge = age, !.errD = d]

\* classify (dsql.rs:258-276) of an error answer.  "closed" has no SQLSTATE
\* (tp/error/mod.rs:435-437): the connection failed, possibly after sending.
Classify(r) ==
    IF r.k = "closed" THEN "Unknown"                 \* dsql.rs:273-274
    ELSE CASE r.e = "e40001" -> "NotApplied"         \* dsql.rs:262
           [] r.e = "eFatal" -> "Fatal"              \* dsql.rs:263-270
           [] OTHER          -> "NotApplied"         \* dsql.rs:271-272

\* lock_core::condition_holds (lib.rs:901-907); expect = -1 means None.
ConditionHolds(expect, cur) ==
    IF expect = -1 THEN cur.owner = "none"
    ELSE cur.owner # "none" /\ cur.version = expect

\* fenced_inner's BeforeCommit mapping (dsql.rs:582-586)
BeforeCommitOut(r) ==
    CASE Classify(r) = "NotApplied" -> "Retry"
      [] Classify(r) = "Unknown"    -> "Unknown"
      [] OTHER                      -> "Fatal"

\* commit_failure (dsql.rs:299-307)
CommitFailOut(r) ==
    IF r.k = "err" /\ r.e = "e40001" THEN "Retry"                \* 301-303
    ELSE IF Classify(r) = "Fatal" THEN "Fatal"                   \* 305
    ELSE "Unknown"                                               \* 304

-----------------------------------------------------------------------------
(***************************************************************************)
(* with_conn: the slot, the connect task and the reconnect pacer          *)
(* (dsql.rs:387-438)                                                       *)
(***************************************************************************)

\* The handle of a finished connect task is polled (dsql.rs:406) and its
\* result installed or reported (dsql.rs:409-427).  j is the jitter drawn by
\* Reconnect::failed when the result is an error.
Observe(a, j) ==
    \/ \* dsql.rs:410-413: Ok(Ok(c)) -> succeeded(); Slot::Ready(c).  No
       \* is_closed() check here (D-7b).  Then 428-435: run f on c.
       /\ ctask.st = "ok"
       /\ LET c   == ctask.conn
              out == StartF(a, c, conn)
          IN /\ rc' = RcInit
             /\ slot' = "Ready"
             /\ slotConn' = c
             /\ slotLive' = (conn[c].st = "open")
             /\ ctask' = NoTask
             /\ liveTasks' = liveTasks - 1
             /\ rq' = out.nrq
             /\ conn' = out.ncn
       /\ KeepMutex(a)
       /\ UNCHANGED <<pace, pacingBad, dstreak>>
    \/ \* dsql.rs:414-421: Ok(Err(e)) -> Slot::Empty; failed(now, e) dated at
       \* this observation, not at the failure (D-7a); return Err(e).
       /\ ctask.st \in {"err_t", "err_f"}
       /\ LET e  == IF ctask.st = "err_t" THEN "T" ELSE "F"
              nk == Min(rc.fails + 1, FailCap)
          IN /\ j \in JitterSet(D(nk))
             /\ rc' = [fails |-> nk, hold |-> j, last |-> e,
                       failAge |-> ctask.age, fullD |-> D(nk)]
             /\ rq' = [rq EXCEPT ![a] =
                         ConnErrDone(rq[a], e, "connect", ctask.age, D(nk))]
       /\ slot' = "Empty"
       /\ slotConn' = NoConn
       /\ ctask' = NoTask
       /\ liveTasks' = liveTasks - 1
       /\ ReleaseMutex
       /\ UNCHANGED <<slotLive, conn, pace, pacingBad, dstreak>>
    \/ \* dsql.rs:422-425: Err(JoinError) (panic or cancellation) ->
       \* Slot::Empty, Transient; Reconnect::failed is NOT called (D-6).
       /\ ctask.st = "panic"
       /\ slot' = "Empty"
       /\ slotConn' = NoConn
       /\ ctask' = NoTask
       /\ liveTasks' = liveTasks - 1
       /\ rq' = [rq EXCEPT ![a] = ConnErrDone(rq[a], "T", "none", 0, 0)]
       /\ ReleaseMutex
       /\ UNCHANGED <<slotLive, rc, conn, pace, pacingBad, dstreak>>

\* Request a has just obtained the mutex (dsql.rs:388) and runs on under the
\* guard, without an await, until its first pending await or its return.
AfterLock(a, j) ==
    LET \* dsql.rs:389-391: a Ready client whose connection task has ended
        closedReady == slot = "Ready" /\ conn[slotConn].st = "closed"
        s0  == IF closedReady THEN "Empty" ELSE slot
        cn0 == IF closedReady THEN [conn EXCEPT ![slotConn].removed = TRUE]
               ELSE conn
        \* dsql.rs:82-93 Reconnect::holding_off(now)
        holding == rc.hold > 0 /\ rc.last # "none"
    IN
    \/ \* dsql.rs:392-400: Empty and holding off: fail at once with the
       \* stored error, without connecting.
       /\ s0 = "Empty" /\ holding
       /\ rq' = [rq EXCEPT ![a] =
                   ConnErrDone(rq[a], rc.last, "holdoff", rc.failAge, rc.fullD)]
       /\ ReleaseMutex
       /\ slot' = "Empty"
       /\ slotConn' = NoConn
       /\ conn' = cn0
       /\ UNCHANGED <<slotLive, ctask, liveTasks, rc, pace, pacingBad, dstreak>>
    \/ \* dsql.rs:401: Empty: spawn a connect (spawn_connect, 349-361); then
       \* 403-406: await its handle by reference (pending).
       /\ s0 = "Empty" /\ ~holding
       /\ slot' = "Connecting"
       /\ slotConn' = NoConn
       /\ conn' = cn0
       /\ ctask' = [st |-> "running", conn |-> NoConn, left |-> C, age |-> 0]
       /\ liveTasks' = liveTasks + 1
       \* ghost: README "Retries and load": after a failed connect, no new
       \* connect for at least the lower jitter bound of its delay
       /\ pacingBad' = (pacingBad \/ (pace.k > 0 /\ pace.age < D(pace.k) \div 2))
       /\ rq' = [rq EXCEPT ![a].pc = "connwait"]
       /\ KeepMutex(a)
       /\ UNCHANGED <<slotLive, rc, pace, dstreak>>
    \/ \* dsql.rs:403-406: Connecting, the task has not finished: pending
       /\ s0 = "Connecting" /\ ctask.st \notin Finished
       /\ rq' = [rq EXCEPT ![a].pc = "connwait"]
       /\ KeepMutex(a)
       /\ UNCHANGED <<slot, slotConn, slotLive, ctask, liveTasks, rc, conn,
                      pace, pacingBad, dstreak>>
    \/ \* dsql.rs:403-427: Connecting and finished: the handle is ready in
       \* this same poll
       /\ s0 = "Connecting" /\ ctask.st \in Finished
       /\ Observe(a, j)
    \/ \* dsql.rs:403-408 (Ready, live or silent) and 428-435: run f
       /\ s0 = "Ready"
       /\ LET out == StartF(a, slotConn, conn)
          IN /\ rq' = out.nrq
             /\ conn' = out.ncn
       /\ KeepMutex(a)
       /\ UNCHANGED <<slot, slotConn, slotLive, ctask, liveTasks, rc, pace,
                      pacingBad, dstreak>>

\* The choices of Reconnect::failed's jitter for the next failure.
JitterChoices == JitterSet(D(Min(rc.fails + 1, FailCap)))

-----------------------------------------------------------------------------
(***************************************************************************)
(* Request actions (one poll of a store future each)                      *)
(***************************************************************************)

\* First poll of a store future: with_conn's self.conn.lock().await
\* (dsql.rs:388).  A free mutex with no waiters is taken at once; otherwise
\* the future joins the FIFO wait list and is pending.
ReqStart(a, j) ==
    /\ rq[a].pc = "start"
    /\ \/ /\ mtxOwner = NoActor /\ mtxQueue = <<>>
          /\ AfterLock(a, j)
       \/ /\ ~(mtxOwner = NoActor /\ mtxQueue = <<>>)
          /\ mtxQueue' = Append(mtxQueue, a)
          /\ mtxOwner' = mtxOwner
          /\ rq' = [rq EXCEPT ![a].pc = "queued"]
          /\ UNCHANGED <<slot, slotConn, slotLive, ctask, liveTasks, rc, conn,
                         pace, pacingBad, dstreak>>
    /\ UNCHANGED <<hs, calls, dbVars, leak>>

\* The next poll of a waiter that was handed the permit (dsql.rs:388
\* returns).  Only a polled future can take it.
ReqProceed(a, j) ==
    /\ rq[a].pc = "queued" /\ mtxOwner = a /\ rq[a].polled
    /\ AfterLock(a, j)
    /\ UNCHANGED <<hs, calls, dbVars, leak>>

\* The connect handle resolved and the waiter is polled (dsql.rs:406-427).
ReqObserve(a, j) ==
    /\ rq[a].pc = "connwait" /\ rq[a].polled /\ ctask.st \in Finished
    /\ Observe(a, j)
    /\ UNCHANGED <<hs, calls, dbVars, leak>>

\* f returned: Discard.done = true (dsql.rs:436), with_conn returns Ok
\* (437) and the guard is dropped: the mutex is handed on.
FinishF(a, req2, cn) ==
    /\ rq' = [rq EXCEPT ![a] = req2]
    /\ conn' = cn
    /\ ReleaseMutex
    /\ dstreak' = 0

\* f sends its next statement and is pending again, still under the guard.
ContinueF(a, req2, cn) ==
    /\ rq' = [rq EXCEPT ![a] = req2]
    /\ conn' = cn
    /\ UNCHANGED <<mtxOwner, mtxQueue, dstreak>>

\* DsqlStore::cas, inside with_conn (dsql.rs:706-746)
RecvCas(a) ==
    LET req == rq[a]
        r   == req.resp
        c   == req.conn
    IN
    CASE req.step = "write" /\ r.k = "n" /\ r.n = 1 ->
           \* dsql.rs:730: Ok(1) -> CasOutcome::Ok (execute returned at
           \* ReadyForQuery, after the implicit commit, tp/query.rs:229-241)
           FinishF(a, DoneReq(req, "Ok", NoRec), conn)
      [] req.step = "write" /\
         (r.k = "n" \/ (r.k \in {"err", "closed"} /\ Classify(r) = "NotApplied")) ->
           \* dsql.rs:731 (0 rows) and 733 (NotApplied): re-read on the same
           \* connection (dsql.rs:738)
           ContinueF(a, Await(req, conn, c, "reread", 0),
                     Push(conn, c, Msg(a, "reread", 0, FALSE)))
      [] req.step = "write" /\ r.k \in {"err", "closed"} /\ Classify(r) = "Unknown" ->
           FinishF(a, DoneReq(req, "Unknown", NoRec), conn)          \* 734
      [] req.step = "write" /\ r.k \in {"err", "closed"} /\ Classify(r) = "Fatal" ->
           FinishF(a, DoneReq(req, "Fatal", NoRec), conn)            \* 735
      [] req.step = "reread" /\ r.k \in {"row", "absent"} ->
           \* dsql.rs:739 not_applied (174-180)
           IF ConditionHolds(req.expect, r.row)
           THEN FinishF(a, DoneReq(req, "Unknown", NoRec), conn)     \* 176
           ELSE FinishF(a, DoneReq(req, "Conflict", r.row), conn)    \* 178
      [] req.step = "reread" /\ r.k \in {"err", "closed"} ->
           \* read_on's mapping (451-453), then 742-743
           IF Classify(r) = "Fatal"
           THEN FinishF(a, DoneReq(req, "Fatal", NoRec), conn)       \* 743
           ELSE FinishF(a, DoneReq(req, "Unknown", NoRec), conn)     \* 742

\* Store::read -> read_on (dsql.rs:440-478)
RecvRead(a) ==
    LET req == rq[a]
        r   == req.resp
    IN
    CASE r.k = "row"    -> FinishF(a, DoneReq(req, "Rec", r.row), conn) \* 455-477
      [] r.k = "absent" -> FinishF(a, DoneReq(req, "Rec", NoRec), conn) \* 455-457
      [] r.k \in {"err", "closed"} ->
           IF Classify(r) = "Fatal"
           THEN FinishF(a, DoneReq(req, "Fatal", NoRec), conn)          \* 452
           ELSE FinishF(a, DoneReq(req, "Transient", NoRec), conn)      \* 453

\* After the lock row (i = 0) or caller statement i succeeded: the next
\* caller statement (dsql.rs:570-572), or tx.commit() (573), which marks the
\* transaction done before sending COMMIT (tp/transaction.rs:54-61).
SendNext(a, req, c, i) ==
    IF i < Len(Stmts)
    THEN ContinueF(a, Await(req, conn, c, "stmt", i + 1),
                   Push(conn, c, Msg(a, "stmt", i + 1, FALSE)))
    ELSE ContinueF(a, [Await(req, conn, c, "commit", 0) EXCEPT !.tx = "done"],
                   Push(conn, c, Msg(a, "commit", 0, FALSE)))

\* DsqlStore::fenced_inner, inside with_conn (dsql.rs:554-576), and its
\* outcome mapping (577-588)
RecvFenced(a) ==
    LET req == rq[a]
        r   == req.resp
        c   == req.conn
        bad == r.k \in {"err", "closed"}
    IN
    CASE req.step = "begin" /\ r.k = "ok" ->
           \* dsql.rs:556 transaction() returned a Transaction; 559-565 send
           \* the no-op lock-row UPDATE (A6)
           ContinueF(a, [Await(req, conn, c, "lockrow", 0) EXCEPT !.tx = "open"],
                     Push(conn, c, Msg(a, "lockrow", 0, FALSE)))
      [] req.step = "begin" /\ bad ->
           \* dsql.rs:556 `?` -> BeforeCommit; the BEGIN guard
           \* (RollbackIfNotDone) is dropped not done: ROLLBACK queued
           FinishF(a, DoneReq(req, BeforeCommitOut(r), NoRec),
                   CleanupRollback(a, c, conn))
      [] req.step = "lockrow" /\ r.k = "n" /\ r.n = 1 ->
           \* dsql.rs:565 == 1; 569 pause (a no-op in production builds)
           SendNext(a, req, c, 0)
      [] req.step = "lockrow" /\ r.k = "n" /\ r.n # 1 ->
           \* dsql.rs:565-566: tx.rollback().await? (done before sending)
           ContinueF(a, [Await(req, conn, c, "rollback", 0) EXCEPT !.tx = "done"],
                     Push(conn, c, Msg(a, "rollback", 0, FALSE)))
      [] req.step \in {"lockrow", "stmt"} /\ bad ->
           \* dsql.rs:565 / 571 `?` -> BeforeCommit (286-290); the
           \* Transaction is dropped not done: ROLLBACK queued
           FinishF(a, DoneReq(req, BeforeCommitOut(r), NoRec),
                   CleanupRollback(a, c, conn))
      [] req.step = "stmt" /\ r.k \in {"n", "ok"} ->
           SendNext(a, req, c, req.si)                       \* 570-572
      [] req.step = "commit" /\ r.k = "ok" ->
           FinishF(a, DoneReq(req, "Applied", NoRec), conn)  \* 573-574, 580
      [] req.step = "commit" /\ bad ->
           FinishF(a, DoneReq(req, CommitFailOut(r), NoRec), conn) \* 573, 587
      [] req.step = "rollback" /\ r.k = "ok" ->
           FinishF(a, DoneReq(req, "Rejected", NoRec), conn) \* 567, 581
      [] req.step = "rollback" /\ bad ->
           \* dsql.rs:566 `?` -> From<Error> -> BeforeCommit (D-12)
           FinishF(a, DoneReq(req, BeforeCommitOut(r), NoRec), conn)

\* The answer to the awaited statement arrived and the future is polled.
ReqRecv(a) ==
    /\ rq[a].pc = "fwait" /\ rq[a].resp # NoResp /\ rq[a].polled
    /\ CASE rq[a].kind = "hb"        -> RecvCas(a)
         [] rq[a].kind \in ReadKinds -> RecvRead(a)
         [] rq[a].kind = "fenced"    -> RecvFenced(a)
    /\ UNCHANGED <<slot, slotConn, slotLive, ctask, liveTasks, rc, hs, calls,
                   dbVars, pace, pacingBad, leak>>

\* The store future is dropped at its current pending point.
\*   queued  : Acquire::drop leaves the wait list; if the permit had
\*             already been assigned it is handed on (batch_semaphore.rs
\*             :758-780)
\*   connwait: the guard is dropped; the JoinHandle stays in the slot,
\*             awaited by reference (dsql.rs:404-406)
\*   fwait   : drop order is f's future (a Transaction or BEGIN guard not
\*             done queues ROLLBACK), then Discard (dsql.rs:124-130:
\*             Slot::Empty; the Client is dropped and its connection task
\*             keeps draining, tp/connection.rs:211-226), then the guard.
DropAt(a) ==
    CASE rq[a].pc = "queued" ->
           /\ IF mtxOwner = a
              THEN ReleaseMutex
              ELSE /\ mtxQueue' = SelectSeq(mtxQueue, LAMBDA x : x # a)
                   /\ mtxOwner' = mtxOwner
           /\ UNCHANGED <<slot, slotConn, conn, dstreak>>
      [] rq[a].pc = "connwait" ->
           /\ ReleaseMutex
           /\ UNCHANGED <<slot, slotConn, conn, dstreak>>
      [] rq[a].pc = "fwait" ->
           LET c   == rq[a].conn
               cn1 == IF rq[a].kind = "fenced" /\ rq[a].tx \in {"begun", "open"}
                      THEN CleanupRollback(a, c, conn) ELSE conn
               healthy == conn[c].st = "open" /\ conn[c].net = "up"
           IN /\ conn' = [cn1 EXCEPT ![c] = AfterPop([@ EXCEPT
                                         !.orphan = (conn[c].st = "open"),
                                         !.removed = TRUE])]
              /\ slot' = "Empty"
              /\ slotConn' = NoConn
              \* ghost (D-5): a healthy connection thrown away unused
              /\ dstreak' = IF healthy THEN Min(dstreak + 1, 2) ELSE dstreak
              /\ ReleaseMutex

\* tokio::time::timeout(rpc_timeout, ..) of the driver (client.rs:566, 585)
\* or of LockClient::read (client.rs:815) fires.  It is checked only when the
\* future is polled, after the inner future was polled first
\* (tk/time/timeout.rs:210-224): a waiter handed the permit, a finished
\* connect, or an arrived answer wins over the deadline.
ReqTimeout(a) ==
    /\ rq[a].kind \in TimedKinds /\ rq[a].polled /\ rq[a].ttl = 0
    /\ \/ rq[a].pc = "queued" /\ mtxOwner # a
       \/ rq[a].pc = "connwait" /\ ctask.st \notin Finished
       \/ rq[a].pc = "fwait" /\ rq[a].resp = NoResp
    /\ DropAt(a)
    \* client.rs:595-598 Err(_) -> CasUnknown; 572-576 Err(_) -> ReadFailed;
    \* 818-821 Err(_) -> Err(Store("read timed out"))
    /\ rq' = [rq EXCEPT ![a] = DoneReq(rq[a], "Timeout", NoRec)]
    /\ UNCHANGED <<slotLive, ctask, liveTasks, rc, hs, calls, dbVars, pace,
                   pacingBad, leak>>

(***************************************************************************)
(* The application (arbitrary async code)                                 *)
(***************************************************************************)

\* The application creates a store future and polls it for the first time.
AppCall(a) ==
    /\ rq[a].pc \in {"idle", "done"}
    /\ rq' = [rq EXCEPT ![a] =
                [IdleReq(a) EXCEPT !.kind = AppKind[a], !.pc = "start",
                   !.ttl = IF AppKind[a] = "dread" THEN R ELSE -1,
                   !.call = calls[a] + 1]]
    /\ calls' = [calls EXCEPT ![a] = @ + 1]
    /\ UNCHANGED <<mtxVars, slotVars, conn, hs, dbVars, ghostVars>>

\* The application keeps the future alive but stops polling it (a pinned
\* select! arm, an unpolled FuturesUnordered) ...
AppPark(a) ==
    /\ rq[a].pc \in PendingPcs /\ rq[a].polled
    /\ rq' = [rq EXCEPT ![a].polled = FALSE]
    /\ UNCHANGED <<mtxVars, slotVars, conn, hs, calls, dbVars, ghostVars>>

\* ... and later polls it again.
AppUnpark(a) ==
    /\ rq[a].pc \in PendingPcs /\ ~rq[a].polled
    /\ rq' = [rq EXCEPT ![a].polled = TRUE]
    /\ UNCHANGED <<mtxVars, slotVars, conn, hs, calls, dbVars, ghostVars>>

\* The application drops the future at a pending point (its own timeout, a
\* select! that took another branch, a cancelled task).  No outcome.
AppDrop(a) ==
    /\ rq[a].pc \in PendingPcs
    /\ DropAt(a)
    /\ rq' = [rq EXCEPT ![a] = IdleReq(a)]
    /\ UNCHANGED <<slotLive, ctask, liveTasks, rc, hs, calls, dbVars, pace,
                   pacingBad, leak>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The holder task of each key (client.rs:1043-1169, lib.rs:468-654)      *)
(***************************************************************************)

\* Hook: MC bounds the number of heartbeats per lease.
HbAllowed(k) == TRUE

\* perform() creates timeout(rpc_timeout, store.cas/read(..)) (client.rs:566,
\* 584-585); its first poll is ReqStart.
NewReq(a, kind, expect, nonce) ==
    [IdleReq(a) EXCEPT !.kind = kind, !.pc = "start", !.ttl = R,
                       !.expect = expect, !.nonce = nonce]

\* lib.rs:433-455 held(): back in Holding (no release is ever requested in
\* this model).  la is the lease age now - lease_start.
Held(h, version, la, pend) ==
    [h EXCEPT !.st = "Holding", !.version = version, !.la = la,
              !.pend = pend, !.cur = NoSent, !.mode = "timer"]

Ended(h, st) ==
    [h EXCEPT !.st = st, !.mode = "end", !.cur = NoSent, !.pend = NoSent,
              !.la = 0, !.wake = 0, !.beat = 0]

\* lib.rs:202-204 written_by(me, r, s)
WrittenBy(r, k, s) ==
    s.n > 0 /\ r.owner = "M" /\ ~r.released /\ r.writer = <<k, s.n>>

\* client.rs:1074-1084: the heartbeat timer fires: next_beat += period, or
\* now + period if that is already past (no burst); Event::Renew.
\* lib.rs:483-499: Holding + Renew -> Renewing, Cas{expect: version,
\* new: session_write(.., version + 1, false, nonce)}.
HolderRenew(k) ==
    /\ hs[k].st = "Holding" /\ hs[k].mode = "timer" /\ hs[k].beat <= 0
    /\ HbAllowed(k)
    /\ LET h == hs[k]
           i == h.hb + 1
       IN /\ hs' = [hs EXCEPT ![k] =
                      [h EXCEPT !.st = "Renewing", !.cur = [n |-> i, age |-> 0],
                         !.beat = IF h.beat + P <= 0 THEN P ELSE h.beat + P,
                         !.mode = "req", !.hb = i, !.ok = FALSE]]
          /\ rq' = [rq EXCEPT ![k] = NewReq(k, "hb", h.version, <<k, i>>)]
    /\ UNCHANGED <<mtxVars, slotVars, conn, calls, dbVars, ghostVars>>

\* Renewing: the heartbeat's perform() returned (client.rs:585-600).
\*   Ok -> CasOk; Conflict(r) -> CasConflict(r); Unknown or timeout ->
\*   CasUnknown; Fatal -> Err(Error::Store) -> the task fails (1123, 1167)
OnCasDone(k) ==
    LET h == hs[k]
        o == rq[k].out
        r == rq[k].orec
    IN
    CASE o = "Ok" ->
           \* lib.rs:515 held(bump(version), cur.at, pending)
           /\ hs' = [hs EXCEPT ![k] = [Held(h, h.version + 1, h.cur.age, h.pend)
                                         EXCEPT !.ok = TRUE]]
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
      [] o = "Conflict" ->
           /\ hs' = [hs EXCEPT ![k] =
                 IF r.owner # "none" /\ r.fence = h.fence THEN
                    IF WrittenBy(r, k, h.cur)
                    THEN [Held(h, r.version, h.cur.age, NoSent) EXCEPT !.ok = TRUE] \* 519-521
                    ELSE IF WrittenBy(r, k, h.pend)
                    THEN [Held(h, r.version, h.pend.age, NoSent) EXCEPT !.ok = TRUE] \* 208-222
                    ELSE IF r.owner = "M" /\ ~r.released
                    THEN Held(h, r.version, h.la, h.pend)                       \* 523-539
                    ELSE Ended(h, "Lost")                                        \* 541
                 ELSE Ended(h, "Lost")]                                          \* 546, 549
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
      [] o \in {"Unknown", "Timeout"} ->
           \* lib.rs:551-569: if the lease is no longer valid (910-915),
           \* abandon -> Expired (459-465); else RenewResolving + Read
           IF h.la > H
           THEN /\ hs' = [hs EXCEPT ![k] = Ended(h, "Expired")]
                /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
           ELSE /\ hs' = [hs EXCEPT ![k] = [h EXCEPT !.st = "RenewResolving"]]
                /\ rq' = [rq EXCEPT ![k] = NewReq(k, "rd", -1, NoNonce)]
      [] o = "Fatal" ->
           /\ hs' = [hs EXCEPT ![k] = Ended(h, "Failed")]
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]

\* RenewResolving: the resolving read's perform() returned (client.rs:565-577).
\*   Ok(r) -> ReadDone(r); Transient or timeout -> backoff, then ReadFailed
\*   (HolderWake); Fatal -> Err(Error::Store) -> the task fails.
OnReadDone(k, b) ==
    LET h == hs[k]
        o == rq[k].out
        r == rq[k].orec
    IN
    CASE o = "Rec" ->
           /\ hs' = [hs EXCEPT ![k] =
                 IF r.owner = "M" /\ r.fence = h.fence /\ ~r.released THEN
                    IF r.version = h.version
                    THEN Held(h, h.version, h.la, h.cur)                         \* 595-597
                    ELSE IF WrittenBy(r, k, h.cur)
                    THEN [Held(h, r.version, h.cur.age, NoSent) EXCEPT !.ok = TRUE] \* 599-602
                    ELSE IF WrittenBy(r, k, h.pend)
                    THEN [Held(h, r.version, h.pend.age, NoSent) EXCEPT !.ok = TRUE]
                    ELSE Held(h, r.version, h.la, h.pend)                       \* 607-615
                 ELSE Ended(h, "Lost")]                                          \* 618-622
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
      [] o \in {"Transient", "Timeout"} ->
           \* client.rs:572-576 note(false); backoff(deadline).await (535-556):
           \* sleep until min(now + backoff, lease_start + hold + 1); no sleep
           \* once past lease_start + hold
           /\ hs' = [hs EXCEPT ![k] =
                       [h EXCEPT !.mode = "backoff",
                          !.wake = IF h.la > H THEN 0 ELSE Min(b, H + 1 - h.la)]]
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
      [] o = "Fatal" ->
           /\ hs' = [hs EXCEPT ![k] = Ended(h, "Failed")]
           /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]

\* The holder task's perform() future completed (client.rs:1103-1124) and
\* the core is stepped on the resulting event.  b is the backoff drawn.
HolderOutcome(k, b) ==
    /\ hs[k].mode = "req" /\ rq[k].pc = "done"
    /\ IF rq[k].kind = "hb" THEN OnCasDone(k) ELSE OnReadDone(k, b)
    /\ UNCHANGED <<mtxVars, slotVars, conn, calls, dbVars, ghostVars>>

\* The backoff sleep ended: perform returns ReadFailed (client.rs:575);
\* lib.rs:624-632: abandon (Expired) once the lease is not valid, else Read.
HolderWake(k) ==
    /\ hs[k].mode = "backoff" /\ hs[k].wake = 0
    /\ IF hs[k].la > H
       THEN /\ hs' = [hs EXCEPT ![k] = Ended(hs[k], "Expired")]
            /\ UNCHANGED rq
       ELSE /\ hs' = [hs EXCEPT ![k].mode = "req"]
            /\ rq' = [rq EXCEPT ![k] = NewReq(k, "rd", -1, NoNonce)]
    /\ UNCHANGED <<mtxVars, slotVars, conn, calls, dbVars, ghostVars>>

\* Dropping the Lease aborts the holder task (client.rs:1026-1030): its
\* store future is dropped at its pending point.
LeaseDrop(k) ==
    /\ hs[k].mode \in {"timer", "req", "backoff"}
    /\ rq[k].pc \in PendingPcs \cup {"idle", "done"}
    /\ IF rq[k].pc \in PendingPcs
       THEN DropAt(k)
       ELSE UNCHANGED <<mtxOwner, mtxQueue, slot, slotConn, conn, dstreak>>
    /\ rq' = [rq EXCEPT ![k] = IdleReq(k)]
    /\ hs' = [hs EXCEPT ![k] = Ended(hs[k], "Dropped")]
    /\ UNCHANGED <<slotLive, ctask, liveTasks, rc, calls, dbVars, pace,
                   pacingBad, leak>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The DSQL server (environment).  Trusted semantics: A5 (linearizable    *)
(* single-row autocommit statements) and A6 (OCC, first committer wins on *)
(* a write-write conflict, including the no-op lock-row UPDATE).  One     *)
(* session per connection; messages are processed in order.              *)
(***************************************************************************)

Names(r, owner, f) == r.owner = owner /\ r.fence = f /\ ~r.released

\* session_write(me, fence, version + 1, false, nonce) (lib.rs:390-398)
CasRec(m) == [owner |-> "M", fence |-> m.fence, version |-> m.expect + 1,
              released |-> FALSE, writer |-> m.nonce]

\* A message processed inside another request's transaction (or a BEGIN
\* inside an open one): the cross-request leak of Q3.
LeakNow(t, m) ==
    ~m.fire /\ t.open /\ (m.from # t.owner \/ m.call # t.call \/ m.step = "begin")

\* COMMIT (tx.commit(), or a caller's COMMIT statement) of session t.
CommitEff(base) ==
    LET t == base.tx
        k == t.key
    IN
    IF ~t.open THEN [base EXCEPT !.resp = RespOk]            \* WARNING only
    ELSE IF t.aborted                                        \* COMMIT of a failed
    THEN [base EXCEPT !.tx = NoTx, !.resp = RespOk]          \* tx = ROLLBACK, no error
    ELSE IF t.lock /\ rowSeq[k] # t.snap                     \* A6: OCC abort
    THEN [base EXCEPT !.tx = NoTx, !.resp = RespErr("e40001")]
    ELSE [base EXCEPT
            !.tx = NoTx, !.resp = RespOk,
            !.nseq = IF t.lock THEN [rowSeq EXCEPT ![k] = @ + 1] ELSE rowSeq,
            !.ncom = @ \cup {[a |-> t.owner, call |-> t.call, lock |-> t.lock]},
            \* P3: fenced effects commit while the lock row names the guard's
            \* session, in non-decreasing fence order
            !.np3 = @ \/ (t.writes > 0 /\
                          (~t.lock \/ ~Names(rec[k], "M", t.fence)
                                   \/ t.fence < maxFence[k])),
            !.nmax = IF t.writes > 0
                     THEN [maxFence EXCEPT ![k] = Max(@, t.fence)]
                     ELSE maxFence]

\* A caller statement (dsql.rs:570-572).  "w" writes another table; "c" and
\* "r" are transaction control the API accepts as SQL text (D-13).
StmtEff(m, base) ==
    LET t    == base.tx
        kind == Stmts[m.si]
    IN
    CASE kind = "w" /\ t.open /\ ~t.aborted ->
           [base EXCEPT !.tx = [t EXCEPT !.writes = @ + 1], !.resp = RespN(1)]
      [] kind = "w" /\ t.open /\ t.aborted ->             \* 25P02
           [base EXCEPT !.resp = RespErr("eOther")]
      [] kind = "w" /\ ~t.open ->
           \* autocommit: applied at once, with no lock check (D-13)
           [base EXCEPT
              !.ncom = @ \cup {[a |-> m.from, call |-> m.call, lock |-> FALSE]},
              !.np3 = @ \/ ~Names(rec[m.key], "M", m.fence)
                        \/ m.fence < maxFence[m.key],
              !.nmax = [maxFence EXCEPT ![m.key] = Max(@, m.fence)],
              !.resp = RespN(1)]
      [] kind = "c" ->
           LET ce == CommitEff(base)
           IN [ce EXCEPT !.resp = IF ce.resp.k = "ok" THEN RespN(0) ELSE ce.resp]
      [] kind = "r" -> [base EXCEPT !.tx = NoTx, !.resp = RespN(0)]

\* The server's processing of message m on connection c: the database
\* effects and the answer.
Proc(c, m) ==
    LET t    == conn[c].tx
        k    == m.key
        cur  == rec[k]
        base == [nrec |-> rec, nseq |-> rowSeq, napp |-> appliedW,
                 ncom |-> committed, nmax |-> maxFence, np3 |-> p3bad,
                 tx |-> t, resp |-> RespOk, nleak |-> (leak \/ LeakNow(t, m))]
    IN
    CASE m.step \in {"select", "reread"} ->
           [base EXCEPT !.resp = RespRow(cur)]
      [] m.step = "write" ->
           \* UPDATE .. WHERE key = $1 AND version = $8, autocommit (A5)
           IF cur.owner # "none" /\ cur.version = m.expect
           THEN [base EXCEPT !.nrec = [rec EXCEPT ![k] = CasRec(m)],
                             !.nseq = [rowSeq EXCEPT ![k] = @ + 1],
                             !.napp = appliedW \cup {m.nonce},
                             !.resp = RespN(1)]
           ELSE [base EXCEPT !.resp = RespN(0)]
      [] m.step = "begin" ->
           [base EXCEPT !.tx = [NoTx EXCEPT !.open = TRUE, !.owner = m.from,
                                            !.call = m.call, !.key = k],
                        !.resp = RespOk]
      [] m.step = "lockrow" /\ t.open /\ ~t.aborted ->
           \* the snapshot is taken at the first statement; the WHERE is
           \* evaluated on it; a match puts the lock row in the write set
           LET match == Names(cur, "M", m.fence)
           IN [base EXCEPT !.tx = [t EXCEPT !.snap = IF @ = -1 THEN rowSeq[k] ELSE @,
                                            !.lock = match, !.fence = m.fence,
                                            !.key = k],
                           !.resp = RespN(IF match THEN 1 ELSE 0)]
      [] m.step = "lockrow" /\ t.open /\ t.aborted ->
           [base EXCEPT !.resp = RespErr("eOther")]           \* 25P02
      [] m.step = "lockrow" /\ ~t.open ->
           \* not reachable from fenced_inner; an autocommit no-op update
           [base EXCEPT !.resp = RespN(IF Names(cur, "M", m.fence) THEN 1 ELSE 0)]
      [] m.step = "stmt"     -> StmtEff(m, base)
      [] m.step = "commit"   -> CommitEff(base)
      [] m.step = "rollback" -> [base EXCEPT !.tx = NoTx, !.resp = RespOk]

ApplyDB(e) ==
    /\ rec' = e.nrec
    /\ rowSeq' = e.nseq
    /\ appliedW' = e.napp
    /\ committed' = e.ncom
    /\ maxFence' = e.nmax
    /\ p3bad' = e.np3
    /\ leak' = e.nleak

\* tokio-postgres routes each answer to the request that sent the message
\* (tp/connection.rs:138-158), and pages through answers whose receiver is
\* gone.  A fire-and-forget message's answer is read by nobody.
Deliver(rqIn, c, m, resp) ==
    IF /\ ~m.fire
       /\ rqIn[m.from].pc = "fwait" /\ rqIn[m.from].conn = c
       /\ rqIn[m.from].step = m.step /\ rqIn[m.from].si = m.si
       /\ rqIn[m.from].resp = NoResp
    THEN [rqIn EXCEPT ![m.from].resp = resp]
    ELSE rqIn

\* Every request waiting on c gets "connection closed" (no SQLSTATE).
CloseWaiters(rqIn, c) ==
    [a \in Actors |->
        IF rqIn[a].pc = "fwait" /\ rqIn[a].conn = c /\ rqIn[a].resp = NoResp
        THEN [rqIn[a] EXCEPT !.resp = RespClosed] ELSE rqIn[a]]

\* Ghost: a fault was injected while this heartbeat was in flight (only a
\* heartbeat's flag is read, by HeartbeatSentInTime).
Dirty(rqIn) == [a \in Actors |->
                  IF rqIn[a].kind = "hb" /\ rqIn[a].pc # "idle"
                  THEN [rqIn[a] EXCEPT !.clean = FALSE] ELSE rqIn[a]]

\* A healthy server answers the next message (within Q, see Urgent).
ServerStep(c) ==
    /\ conn[c].st = "open" /\ conn[c].net = "up" /\ conn[c].inbox # <<>>
    /\ LET m == Head(conn[c].inbox)
           e == Proc(c, m)
       IN /\ ApplyDB(e)
          /\ conn' = [conn EXCEPT ![c] = AfterPop([@ EXCEPT !.inbox = Tail(@),
                                                             !.tx = e.tx])]
          /\ rq' = Deliver(rq, c, m, e.resp)
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, pace, pacingBad, dstreak>>

\* A silent connection: the server may still process a message, but its
\* answer never arrives (and keepalive does not fire while data is
\* unacknowledged, dsql.rs:216-222).
ServerStepSilent(c) ==
    /\ conn[c].st = "open" /\ conn[c].net = "silent" /\ conn[c].inbox # <<>>
    /\ LET m == Head(conn[c].inbox)
           e == Proc(c, m)
       IN /\ ApplyDB(e)
          /\ conn' = [conn EXCEPT ![c].inbox = Tail(@), ![c].tx = e.tx]
    /\ UNCHANGED <<mtxVars, slotVars, rq, hs, calls, pace, pacingBad, dstreak>>

\* An ErrorResponse instead of the answer; nothing is applied.  Inside a
\* transaction the session is aborted; COMMIT and ROLLBACK end it.
ErrTx(t, m) ==
    CASE m.step \in {"lockrow", "stmt"} /\ t.open -> [t EXCEPT !.aborted = TRUE]
      [] m.step \in {"commit", "rollback"}        -> NoTx
      [] OTHER                                     -> t

ServerError(c, err) ==
    /\ conn[c].st = "open" /\ conn[c].net = "up" /\ conn[c].inbox # <<>>
    /\ err \in ErrCodes
    /\ LET m == Head(conn[c].inbox)
       IN /\ conn' = [conn EXCEPT ![c] = AfterPop([@ EXCEPT !.inbox = Tail(@),
                                                             !.tx = ErrTx(@, m)])]
          /\ rq' = Dirty(Deliver(rq, c, m, RespErr(err)))
          /\ leak' = (leak \/ LeakNow(conn[c].tx, m))
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, rec, rowSeq, appliedW,
                   committed, maxFence, p3bad, pace, pacingBad, dstreak>>

\* D-8: an autocommit write, or a COMMIT, becomes durable and the server
\* then reports a SQLSTATE (40003 "statement completion unknown") at its
\* end, with the connection kept.
ServerErrAfterCommit(c) ==
    /\ ErrAfterCommit
    /\ conn[c].st = "open" /\ conn[c].net = "up" /\ conn[c].inbox # <<>>
    /\ LET m == Head(conn[c].inbox)
           e == Proc(c, m)
       IN /\ \/ m.step = "write" /\ e.resp = RespN(1)
             \/ m.step = "commit" /\ conn[c].tx.open /\ ~conn[c].tx.aborted
                /\ e.resp = RespOk
          /\ ApplyDB(e)
          /\ conn' = [conn EXCEPT ![c] = AfterPop([@ EXCEPT !.inbox = Tail(@),
                                                             !.tx = e.tx])]
          /\ rq' = Dirty(Deliver(rq, c, m, RespErr("eOther")))
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, pace, pacingBad, dstreak>>

\* The server processes the message, then the connection is lost before
\* its answer arrives (an open transaction is rolled back by the server).
ServerApplyDrop(c) ==
    /\ conn[c].st = "open" /\ conn[c].inbox # <<>>
    /\ LET m == Head(conn[c].inbox)
           e == Proc(c, m)
       IN /\ ApplyDB(e)
          /\ conn' = [conn EXCEPT ![c] = ClosedConn(@)]
          /\ rq' = Dirty(CloseWaiters(rq, c))
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, pace, pacingBad, dstreak>>

\* The connection is lost (EOF/RST) before the server processed what is
\* queued, or while idle (in the slot, or in a connect task's result).
ConnDrop(c) ==
    /\ conn[c].st = "open"
    /\ conn' = [conn EXCEPT ![c] = ClosedConn(@)]
    /\ rq' = Dirty(CloseWaiters(rq, c))
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, dbVars, ghostVars>>

\* The server stays up and acknowledges TCP, but never answers on c again.
ConnSilence(c) ==
    /\ conn[c].st = "open" /\ conn[c].net = "up"
    /\ conn' = [conn EXCEPT ![c].net = "silent"]
    /\ rq' = Dirty(rq)
    /\ UNCHANGED <<mtxVars, slotVars, hs, calls, dbVars, ghostVars>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The connect task (spawn_connect, dsql.rs:349-361; connect, 190-239)    *)
(***************************************************************************)

\* Model bookkeeping: a connection id is reused once its connection is
\* closed and nothing refers to it.
Reusable(c) ==
    \/ conn[c].st = "free"
    \/ /\ conn[c].st = "closed" /\ c # slotConn /\ ctask.conn # c
       /\ \A a \in Actors : rq[a].conn # c

NewConnId == LowestOf({c \in ConnIds : Reusable(c)})

\* Ok(client): token, TCP, TLS, startup and auth done; tokio::spawn(conn)
\* (dsql.rs:233-238).
ConnectOk(c) ==
    /\ ctask.st = "running" /\ Reusable(c)
    /\ ctask' = [ctask EXCEPT !.st = "ok", !.conn = c, !.left = 0, !.age = 0]
    /\ conn' = [conn EXCEPT ![c] = OpenConn]
    /\ pace' = PaceInit
    /\ UNCHANGED <<mtxVars, slot, slotConn, slotLive, liveTasks, rc, rq, hs,
                   calls, dbVars, pacingBad, dstreak, leak>>

\* Err(e): startup_failure or no SQLSTATE (dsql.rs:233-236, 249-256), a
\* token error (207), a TLS configuration error (229).
ConnectFail(e) ==
    /\ ctask.st = "running" /\ e \in {"err_t", "err_f"}
    /\ ctask' = [ctask EXCEPT !.st = e, !.left = 0, !.age = 0]
    /\ pace' = [k |-> Min(pace.k + 1, FailCap), age |-> 0]
    /\ rq' = Dirty(rq)
    /\ UNCHANGED <<mtxVars, slot, slotConn, slotLive, liveTasks, rc, conn, hs,
                   calls, dbVars, pacingBad, dstreak, leak>>

\* TCP completes (bounded by connect_timeout), then the SSLRequest, TLS,
\* startup or auth exchange is never answered: unbounded
\* (tp/connect_socket.rs:24-25, tp/connect_raw.rs:92-114) (D-4).
ConnectStall ==
    /\ ctask.st = "running"
    /\ ctask' = [ctask EXCEPT !.st = "stalled", !.left = 0]
    /\ rq' = Dirty(rq)
    /\ UNCHANGED <<mtxVars, slot, slotConn, slotLive, liveTasks, rc, conn, hs,
                   calls, dbVars, pace, pacingBad, dstreak, leak>>

\* The task panics (sdk/src/auth_token.rs:113, 117 on a malformed endpoint)
\* or is cancelled: the handle yields a JoinError (D-6).
ConnectPanic ==
    /\ ctask.st = "running"
    /\ ctask' = [ctask EXCEPT !.st = "panic", !.left = 0, !.age = 0]
    /\ pace' = [k |-> Min(pace.k + 1, FailCap), age |-> 0]
    /\ rq' = Dirty(rq)
    /\ UNCHANGED <<mtxVars, slot, slotConn, slotLive, liveTasks, rc, conn, hs,
                   calls, dbVars, pacingBad, dstreak, leak>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* Another client (on its own store and connection)                       *)
(***************************************************************************)

\* Its autocommit cas takes the lock with a larger fence (A5).
Takeover(k) ==
    /\ rec[k].owner # "none"
    /\ rec' = [rec EXCEPT ![k] =
                 [owner |-> "X", fence |-> rec[k].fence + 1,
                  version |-> rec[k].version + 1, released |-> FALSE,
                  writer |-> <<"X", rec[k].version + 1>>]]
    /\ rowSeq' = [rowSeq EXCEPT ![k] = @ + 1]
    /\ UNCHANGED <<mtxVars, slotVars, conn, rq, hs, calls, appliedW, committed,
                   maxFence, p3bad, ghostVars>>

\* The new holder commits a fenced write: its transaction writes the lock
\* row (so it is a commit to that row) while the row names it.
TakeoverFenced(k) ==
    /\ rec[k].owner = "X" /\ ~rec[k].released
    /\ rowSeq' = [rowSeq EXCEPT ![k] = @ + 1]
    /\ p3bad' = (p3bad \/ rec[k].fence < maxFence[k])
    /\ maxFence' = [maxFence EXCEPT ![k] = Max(@, rec[k].fence)]
    /\ UNCHANGED <<mtxVars, slotVars, conn, rq, hs, calls, rec, appliedW,
                   committed, ghostVars>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* Time                                                                   *)
(***************************************************************************)

\* Something that happens without time passing: a polled future that can
\* take a step, a due timer of a task that is always polled, a healthy
\* server's answer at its bound, a running connect at its bound.
Urgent ==
    \/ \E a \in Actors : rq[a].pc = "start"
    \/ \E a \in Actors : rq[a].polled /\ rq[a].pc = "queued" /\ mtxOwner = a
    \/ \E a \in Actors : rq[a].polled /\ rq[a].pc = "connwait"
                         /\ ctask.st \in Finished
    \/ \E a \in Actors : rq[a].polled /\ rq[a].pc = "fwait"
                         /\ rq[a].resp # NoResp
    \/ \E a \in Actors : rq[a].polled /\ rq[a].ttl = 0 /\ rq[a].pc \in PendingPcs
    \/ \E k \in Keys : hs[k].mode = "req" /\ rq[k].pc = "done"
    \/ \E k \in Keys : hs[k].st = "Holding" /\ hs[k].mode = "timer"
                       /\ hs[k].beat <= 0 /\ HbAllowed(k)
    \/ \E k \in Keys : hs[k].mode = "backoff" /\ hs[k].wake = 0
    \/ \E c \in ConnIds : /\ conn[c].st = "open" /\ conn[c].net = "up"
                          /\ \E i \in DOMAIN conn[c].inbox : conn[c].inbox[i].due = 0
    \/ ctask.st = "running" /\ ctask.left = 0

AgeSent(s, d) == IF s.n = 0 THEN s ELSE [s EXCEPT !.age = Min(H + 1, s.age + d)]

\* d time units pass: countdowns decrease and ages grow, saturating.
\* Used by Tick (d = 1) and, with real elapsed time, by the trace spec.
TimePassesBy(d) ==
    /\ rq' = [a \in Actors |->
                IF rq[a].ttl > 0 THEN [rq[a] EXCEPT !.ttl = Max(0, @ - d)]
                ELSE rq[a]]
    /\ conn' = [c \in ConnIds |->
                  IF conn[c].inbox = <<>> THEN conn[c]
                  ELSE [conn[c] EXCEPT !.inbox =
                          [i \in DOMAIN conn[c].inbox |->
                             [conn[c].inbox[i] EXCEPT
                                !.due = Max(0, conn[c].inbox[i].due - d)]]]]
    \* (only a failed result's age is ever read, by Observe)
    /\ ctask' = CASE ctask.st = "running" -> [ctask EXCEPT !.left = Max(0, @ - d)]
                  [] ctask.st \in {"err_t", "err_f"} ->
                        [ctask EXCEPT !.age = Min(RcMax, @ + d)]
                  [] OTHER -> ctask
    /\ rc' = IF rc.last = "none" THEN rc
             ELSE [rc EXCEPT !.hold = Max(0, @ - d),
                             !.failAge = Min(RcMax, @ + d)]
    /\ pace' = IF pace.k = 0 THEN pace
               ELSE [pace EXCEPT !.age = Min(RcMax, @ + d)]
    /\ hs' = [k \in Keys |->
                IF hs[k].mode = "end" THEN hs[k]
                ELSE [hs[k] EXCEPT !.la = Min(H + 1, @ + d),
                                   !.cur = AgeSent(hs[k].cur, d),
                                   !.pend = AgeSent(hs[k].pend, d),
                                   !.beat = Max(-P, @ - d),
                                   !.wake = Max(0, @ - d)]]

Tick ==
    /\ ~Urgent
    /\ TimePassesBy(1)
    /\ UNCHANGED <<mtxVars, slot, slotConn, slotLive, liveTasks, calls, dbVars,
                   pacingBad, dstreak, leak>>

-----------------------------------------------------------------------------
Next ==
    \/ \E a \in Actors, j \in JitterChoices :
          ReqStart(a, j) \/ ReqProceed(a, j) \/ ReqObserve(a, j)
    \/ \E a \in Actors : ReqRecv(a) \/ ReqTimeout(a)
    \/ \E a \in Apps : AppCall(a) \/ AppPark(a) \/ AppUnpark(a) \/ AppDrop(a)
    \/ \E k \in Keys : \/ HolderRenew(k) \/ HolderWake(k) \/ LeaseDrop(k)
                       \/ \E b \in 1..BackoffMax : HolderOutcome(k, b)
    \/ \E c \in ConnIds : \/ ServerStep(c) \/ ServerStepSilent(c)
                          \/ ServerErrAfterCommit(c) \/ ServerApplyDrop(c)
                          \/ ConnSilence(c) \/ ConnDrop(c)
                          \/ \E e \in ErrCodes : ServerError(c, e)
    \/ \E c \in ConnIds : ConnectOk(c)
    \/ \E e \in {"err_t", "err_f"} : ConnectFail(e)
    \/ ConnectStall
    \/ ConnectPanic
    \/ \E k \in Keys : Takeover(k) \/ TakeoverFenced(k)
    \/ Tick

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(***************************************************************************)
(* Structural invariants                                                  *)
(***************************************************************************)

\* The FIFO wait list and the permit: a request past the lock holds it.
MutexStructure ==
    /\ mtxOwner \notin Range(mtxQueue)
    /\ \A i, j \in DOMAIN mtxQueue : i # j => mtxQueue[i] # mtxQueue[j]
    /\ \A a \in Range(mtxQueue) : rq[a].pc = "queued"
    /\ \A a \in Actors : rq[a].pc \in {"connwait", "fwait"} => mtxOwner = a
    /\ mtxOwner # NoActor => rq[mtxOwner].pc \in PendingPcs

\* A request inside f runs on the connection in the slot.
SlotStructure ==
    /\ (slot = "Ready") <=> (slotConn # NoConn)
    /\ slot = "Ready" => conn[slotConn].st \in {"open", "closed"}
    /\ \A a \in Actors : rq[a].pc = "fwait" =>
          /\ slot = "Ready" /\ slotConn = rq[a].conn
    /\ \A a \in Actors : rq[a].pc = "connwait" => slot = "Connecting"

\* Brief §5 AtMostOneConnectTask: at most one connect task exists, and the
\* slot is Connecting exactly while one exists.
AtMostOneConnectTask ==
    /\ liveTasks <= 1
    /\ (slot = "Connecting") <=> (ctask.st # "none")

\* Brief §5 DiscardedNeverReinstalled: a connection removed from the slot
\* is never installed again.
DiscardedNeverReinstalled ==
    slot = "Ready" => ~conn[slotConn].removed

\* Brief §5 NoCrossRequestLeak: no statement runs inside a transaction opened
\* by another request, and every answer still expected on a live,
\* non-discarded connection belongs to the request waiting for it.
NoCrossRequestLeak ==
    /\ ~leak
    /\ \A c \in ConnIds : \A i \in DOMAIN conn[c].inbox :
          LET m == conn[c].inbox[i] IN
          (~m.fire /\ conn[c].st = "open" /\ ~conn[c].orphan) =>
             /\ rq[m.from].pc = "fwait" /\ rq[m.from].conn = c
             /\ rq[m.from].step = m.step /\ rq[m.from].si = m.si

(***************************************************************************)
(* Outcome soundness (spec 1.3; README "Reporting Unknown is always safe")*)
(***************************************************************************)

WriteInFlight(n) ==
    \E c \in ConnIds : \E i \in DOMAIN conn[c].inbox :
        conn[c].inbox[i].step = "write" /\ conn[c].inbox[i].nonce = n

CommitInFlight(a, call) ==
    \E c \in ConnIds : \E i \in DOMAIN conn[c].inbox :
        LET m == conn[c].inbox[i] IN
        m.from = a /\ m.call = call /\ m.step \in {"commit", "stmt"}

CallCommitted(a, call) == \E e \in committed : e.a = a /\ e.call = call

\* cas Ok => the write committed.  fenced Applied => the caller's writes
\* committed in the transaction that wrote the lock row.
OkImpliesApplied ==
    \A a \in Actors :
       /\ (rq[a].pc = "done" /\ rq[a].kind = "hb" /\ rq[a].out = "Ok")
             => rq[a].nonce \in appliedW
       /\ (rq[a].pc = "done" /\ rq[a].kind = "fenced" /\ rq[a].out = "Applied")
             => [a |-> a, call |-> rq[a].call, lock |-> TRUE] \in committed
                /\ ~\E e \in committed : e.a = a /\ e.call = rq[a].call /\ ~e.lock

\* cas Conflict => not applied, and never will be (docs/spec.md:86-88).
ConflictImpliesNotApplied ==
    \A a \in Actors :
       (rq[a].pc = "done" /\ rq[a].kind = "hb" /\ rq[a].out = "Conflict")
          => /\ rq[a].nonce \notin appliedW
             /\ ~WriteInFlight(rq[a].nonce)

\* fenced Retry or Rejected => nothing of the call was or will be applied
\* (docs/spec.md:79-80 "Transient and Retry mean nothing was applied";
\* store.rs:47-51).  (Rejected also means the lock row did not name the
\* session at the snapshot; in the model that holds by construction of the
\* lock-row UPDATE's answer.)
RetryImpliesNothingApplied ==
    \A a \in Actors :
       (rq[a].pc = "done" /\ rq[a].kind = "fenced"
          /\ rq[a].out \in {"Retry", "Rejected"})
          => ~CallCommitted(a, rq[a].call) /\ ~CommitInFlight(a, rq[a].call)

\* Fatal => not applied: CasOutcome::Fatal "The write was not applied and
\* retrying will not help" (store.rs:38-39); a fenced call reported Fatal
\* applied nothing either (commit_failure, dsql.rs:292-298).
FatalImpliesNotApplied ==
    \A a \in Actors :
       /\ (rq[a].pc = "done" /\ rq[a].kind = "hb" /\ rq[a].out = "Fatal")
             => rq[a].nonce \notin appliedW /\ ~WriteInFlight(rq[a].nonce)
       /\ (rq[a].pc = "done" /\ rq[a].kind = "fenced" /\ rq[a].out = "Fatal")
             => ~CallCommitted(a, rq[a].call) /\ ~CommitInFlight(a, rq[a].call)

NamesSession(r, k) == r.owner = "M" /\ r.fence = hs[k].fence /\ ~r.released

\* P5 restricted to this adapter: a holder never concludes Lost while the
\* lock row still names its session.
NoSpuriousLossDsql ==
    \A k \in Keys : hs[k].st = "Lost" => ~NamesSession(rec[k], k)

\* P3: committed fenced effects were applied while the lock row named their
\* session, in non-decreasing fence order.
FencedOrdered == ~p3bad

(***************************************************************************)
(* Scenario invariants (brief §5)                                         *)
(***************************************************************************)

\* D-7b: a connection installed in the slot was open when installed.
ReadyImpliesLive == slot = "Ready" => slotLive

\* D-7a: a request fails with a stored connect error only within the
\* delay README "Retries and load" promises, measured from the failed
\* connect.
HoldOffDatedFromFailure ==
    \A a \in Actors :
       (rq[a].pc = "done" /\ rq[a].src \in {"connect", "holdoff"})
          => rq[a].errAge < rq[a].errD

\* D-5, D-6: no connect inside the paced window after a failed connect (of
\* any kind), and no second healthy connection thrown away before any
\* request completed on one.
ConnectsPaced == ~pacingBad /\ dstreak < 2

\* The longest a fenced call holds the connection on a healthy server: BEGIN,
\* the lock-row UPDATE, the caller's statements and COMMIT, Q each.
FencedTime == (3 + Len(Stmts)) * Q

\* D-1..D-4: if every connect takes at most C and every statement at most Q
\* with C + Q <= R, and callers keep fenced transactions under rpc_timeout
\* (README "Relying on the lock": "Keep the transaction short, well under
\* rpc_timeout"; dsql.rs:494-500), then a heartbeat created after the last
\* injected fault reaches the server before its rpc_timeout.
HeartbeatSentInTime ==
    (C + Q <= R /\ FencedTime < R) =>
       \A k \in Keys :
          ~(/\ rq[k].kind = "hb" /\ rq[k].pc = "done" /\ rq[k].out = "Timeout"
            /\ ~rq[k].sent /\ rq[k].clean)

\* Values for running base.cfg on its own (the cfg cannot write functions).
BaseAppKind == [a \in Apps |-> "fenced"]
BaseAppKey  == [a \in Apps |-> DefKey]
BaseStmts   == <<"w">>

\* Sanity bound for running base.cfg on its own (base bounds no fault).
BaseConstraint ==
    /\ \A k \in Keys : rec[k].fence <= 2 /\ hs[k].hb <= 2
    /\ \A a \in Apps : calls[a] <= 1
=============================================================================
