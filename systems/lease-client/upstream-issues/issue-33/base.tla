------------------------------- MODULE base -------------------------------
(***************************************************************************)
(* lease-client at e45b920: the DSQL backend changed after 8cdb94a and the *)
(* code around it, as one client process (Category B, modeling-brief §1). *)
(*                                                                         *)
(* Modelled, with source references on every block:                        *)
(*   - ConnSlot (crates/lock-client/src/conn_slot.rs): the FIFO tokio      *)
(*     mutex held for a whole request, Slot = Empty | Connecting | Ready,  *)
(*     the single-flight connect task awaited by reference, Discard on     *)
(*     drop/timeout, the Reconnect hold-off, `with_conn_limit` (800c323).  *)
(*   - DsqlStore::connect (dsql.rs:125-189, d0d2458): IAM token            *)
(*     (credentials) outside the 10 s bound, then cfg.connect under        *)
(*     tokio::time::timeout(CONNECT_TIMEOUT), with tokio-postgres trying   *)
(*     each resolved address in turn under its own connect_timeout.        *)
(*   - DsqlStore::fenced_inner (dsql.rs:463-524): BEGIN, lock-row UPDATE,  *)
(*     ROLLBACK on 0 rows, caller statement, `committing`, COMMIT, the     *)
(*     fenced_wait / fenced_timeout bounds and the outcome mapping.        *)
(*   - DsqlStore::cas / read (dsql.rs:621-702), settle_cas (store.rs:140-  *)
(*     170) and lock_core::cas_outcome (lock-core lib.rs:987-1012).        *)
(*   - The driver's renewal task per held lease (client.rs:1109-1240,      *)
(*     perform 566-614, backoff 543-564) with lock_core's holder           *)
(*     transitions (lib.rs:467-654), abstracted to versions and writer     *)
(*     tags (lock_core::step itself is verified and out of scope).         *)
(*   - Application tasks: fenced callers, LockClient::read callers and     *)
(*     direct Store::read callers (D-5).                                   *)
(*   - The environment: per-connection server queues (tokio-postgres keeps *)
(*     a dropped client's socket until its answers arrive, connection.rs   *)
(*     195-230), DSQL snapshot isolation with write-write OCC on the lock  *)
(*     row (spec 5, A6), silence, lost connections, SQLSTATE answers,      *)
(*     answers after a timeout, stalled credentials and startup,           *)
(*     black-holed addresses, takeovers by other clients.                  *)
(*                                                                         *)
(* Time is discrete. One tick is a constant number of milliseconds chosen  *)
(* per cfg; every timer is a countdown, every age saturates, so the state  *)
(* space is finite (needed for the liveness cfg). Work that takes no time  *)
(* (a task's synchronous code, a server answering an answering            *)
(* connection, a timer that is due) is *urgent*: Tick is enabled only when *)
(* no urgent action is (maximal progress). This is how tokio behaves:      *)
(* woken tasks are polled before time moves on; the server answers within  *)
(* a tick unless a fault makes the connection silent.                      *)
(***************************************************************************)
EXTENDS Naturals, Integers, Sequences, FiniteSets, TLC

CONSTANTS
    \* ---- identities -----------------------------------------------------
    Holders,        \* keys this client holds a lease on; each has a renewal
                    \* task (client.rs:1109). The actor id is the key itself.
    FActors,        \* application tasks calling DsqlStore::fenced
    RActors,        \* application tasks reading through the store
    Keys,           \* every lock key with a row (Holders, FKey and RKey ranges)
    FKey,           \* [FActors -> Keys]: the key of the caller's FenceGuard
    RKey,           \* [RActors -> Keys]
    RKind,          \* [RActors -> {"client", "direct", "poll"}]:
                    \*   "client": LockClient::read, bounded by rpc_timeout
                    \*             (client.rs:849-859)
                    \*   "direct": Store::read on the DsqlStore, no bound
                    \*             (dsql.rs:621-626, lib.rs:55; D-5)
                    \*   "poll":   a client read retried forever after a
                    \*             sleep (the liveness cfg's workload)
    Conns,          \* connection ids: tokio_postgres::Client instances
    NoConn, NoActor, NoKey,   \* model values for "none"
    NAddr,          \* how many addresses the endpoint resolves to
    AddrMode,       \* [1..NAddr -> {"ok", "blackhole", "refuse"}], in
                    \* getaddrinfo order (tokio-postgres connect.rs:110-119)
    InitConnected,  \* the store starts with a connection in the slot
    NStmts,         \* caller statements per fenced call (0 or 1)
    MaxFencedCalls, \* fenced calls per fenced actor (workload)
    \* ---- timing, in ticks ------------------------------------------------
    RPC,            \* Config::rpc_timeout (client.rs:58-60, 77)
    HB,             \* Config::heartbeat_period (client.rs:54-57, 76)
    HOLD,           \* Config::hold() (client.rs:111-124; lock_core::hold_window)
    LEASE,          \* Config::lease: a waiter's wait before a takeover
    FW,             \* DsqlStore fenced_wait (dsql.rs:304, 392-395)
    FT,             \* DsqlStore fenced_timeout (dsql.rs:305, 405-408)
    CT_OUTER,       \* CONNECT_TIMEOUT around cfg.connect (dsql.rs:40-42, 176)
    CT_TCP,         \* tokio-postgres connect_timeout per address (dsql.rs:152)
    BO_MIN, BO_MAX, \* range of one retry backoff (client.rs:543-564)
    HO_BASE, HO_MAX,\* Reconnect BASE and MAX (conn_slot.rs:42-43)
    POLL_SLEEP,     \* a "poll" reader's pause between reads
    MaxClock        \* the saturating tick counter's cap (bounds runs only)

ASSUME /\ NAddr \in Nat \ {0}
       /\ NStmts \in {0, 1}
       /\ MaxFencedCalls \in Nat
       /\ \A x \in {RPC, HB, HOLD, LEASE, FW, FT, CT_OUTER, CT_TCP, HO_BASE, HO_MAX} : x \in Nat \ {0}
       /\ BO_MIN \in Nat /\ BO_MAX \in Nat /\ BO_MIN <= BO_MAX
       /\ POLL_SLEEP \in Nat \ {0}
       /\ HOLD < LEASE           \* lock_core holdSafe_lt_lease (spec 3.2)
       /\ Holders \subseteq Keys
       /\ \A a \in FActors : FKey[a] \in Keys
       /\ \A r \in RActors : RKey[r] \in Keys /\ RKind[r] \in {"client", "direct", "poll"}
       /\ Holders \cap FActors = {} /\ Holders \cap RActors = {} /\ FActors \cap RActors = {}

Actor == Holders \cup FActors \cup RActors

-----------------------------------------------------------------------------
(* Helpers                                                                 *)
-----------------------------------------------------------------------------
Min(x, y) == IF x < y THEN x ELSE y
Max(x, y) == IF x > y THEN x ELSE y
Dec(x) == IF x > 0 THEN x - 1 ELSE x
Range(s) == {s[i] : i \in DOMAIN s}

NoTimer == -1
\* The fence of this client's session on every key (the lease was acquired
\* before the model starts; takeovers give other clients larger fences, P2).
GFence == 1
C0 == CHOOSE c \in Conns : TRUE

\* Saturation caps of the ages kept for the timed invariants.
CtAgeCap  == CT_OUTER + 1
FAgeCap   == FW + CT_OUTER + FT + 1
MtxAgeCap == Max(RPC, CT_OUTER + FT) + 1
\* Reconnect.failed (conn_slot.rs:59-67): BASE doubled per consecutive
\* failure up to MAX; failures beyond the cap give MAX anyway.
HoFailCap == CHOOSE f \in 1..20 : HO_BASE * (2 ^ (f - 1)) >= HO_MAX \/ f = 20
HoDelay(f) == Min(HO_BASE * (2 ^ (Min(f, HoFailCap) - 1)), HO_MAX)

\* A lock row as the store holds it. `wr` is the writer nonce seen from the
\* holder's core: "cur" is the outstanding heartbeat, "pend" the one pending
\* Unknown heartbeat it still tracks (lib.rs:114-142), "stale" any earlier
\* write of this session, "other" another client's.
RowRec == [ver : Nat, owner : {"me", "other", "none"}, fence : Nat, rel : BOOLEAN,
           wr : {"cur", "pend", "stale", "other", "none"}]
NoRec == [ver |-> 0, owner |-> "none", fence |-> 0, rel |-> FALSE, wr |-> "none"]

\* Answers as the awaiting future sees them. `cls` is the SQLSTATE class that
\* dsql.rs classify (208-226) distinguishes: "occ" 40001, "fatal" 42P01,
\* 42501, 42601, 28P01, "other" any other SQLSTATE, "nostate" an error
\* without SQLSTATE (the connection failed).
Answer == [res : {"none", "ok", "err"}, rows : 0..1,
           cls : {"none", "occ", "fatal", "other", "nostate"}, rec : RowRec \cup {NoRec}]
NoAns == [res |-> "none", rows |-> 0, cls |-> "none", rec |-> NoRec]
OkAns(rows, rec) == [res |-> "ok", rows |-> rows, cls |-> "none", rec |-> rec]
ErrAns(cls) == [res |-> "err", rows |-> 0, cls |-> cls, rec |-> NoRec]

\* Messages sent on a connection and not yet processed by the server.
\* `who`: the actor awaiting the answer (NoActor once it gave up, or for a
\* fire-and-forget ROLLBACK); `src`: the sender (never scrubbed); `txo`, `n`:
\* the fenced call whose transaction this is; `exp`, `nver`, `tag`: a
\* heartbeat's expected version, new version and writer tag.
MsgKinds == {"BEGIN", "LOCK", "STMT", "COMMIT", "ROLLBACK", "CASW", "READ"}
Msg(kind, who, src, txo, n, key, exp, nver, tag) ==
    [kind |-> kind, who |-> who, src |-> src, txo |-> txo, n |-> n, key |-> key,
     exp |-> exp, nver |-> nver, tag |-> tag]

\* Server-side transaction state of one connection. `snap`: the snapshot was
\* taken (first statement after BEGIN, as in Postgres); `wrote`: the
\* lock-row UPDATE matched (the lock row is in the write set, A6); `dirty`:
\* a lock-row write by someone else committed after the snapshot; `failed`:
\* a statement failed (Postgres then rejects all but ROLLBACK, and answers a
\* COMMIT with the ROLLBACK tag).
NoTx == [open |-> FALSE, failed |-> FALSE, snap |-> FALSE, wrote |-> FALSE,
         dirty |-> FALSE, key |-> NoKey, txo |-> NoActor, n |-> 0]

\* The connect task (conn_slot.rs:194 spawns `(self.connector)()`, which is
\* dsql.rs:293-303 -> connect()). stage "none": no task; "done": finished,
\* its result waiting in the JoinHandle the slot keeps (conn_slot.rs:78).
NoCt == [stage |-> "none", addr |-> 0, outer |-> 0, tcp |-> 0, res |-> "none",
         conn |-> NoConn, age |-> 0, credsStuck |-> FALSE, tlsStuck |-> FALSE]
NewCt == [NoCt EXCEPT !.stage = "creds"]
Running(s) == s \in {"creds", "tcp", "tls"}

IdleReq(pc) == [pc |-> pc, conn |-> NoConn, tmr |-> NoTimer]

\* Program counters. "wait": queued for (or just handed) the slot mutex;
\* "conn": holds the mutex, awaiting the connect handle; the others are
\* inside `f` on the connection.
InFPcs == {"casw", "casr", "read", "begin", "lock", "rb", "stmt", "commit"}
FenPcs == {"begin", "lock", "rb", "stmt", "commit"}

-----------------------------------------------------------------------------
VARIABLES
    clock,      \* saturating tick counter (bounds runs; no logic reads it)
    mx,         \* the slot's tokio Mutex: [h: holder or NoActor, q: FIFO]
    mtxAge,     \* ticks the current mutex holder has held it
    slot,       \* [st: "Empty"|"Connecting"|"Ready", conn] (conn_slot.rs:74-80)
    ho,         \* Reconnect (conn_slot.rs:34-39): [left, err, fails]
    ct,         \* the connect task
    cmode,      \* per connection: "free" | "answering" | "silent" | "closed"
    cq,         \* per connection: messages sent, not yet processed (FIFO)
    stx,        \* per connection: server-side transaction
    cdisc,      \* per connection: discarded by the slot (Discard, conn_slot.rs:88-94)
    row,        \* per key: the lock row
    rowAge,     \* per key: ticks since its version last changed (saturates at LEASE)
    hd,         \* per held key: lock_core holder state + driver bookkeeping
    rq,         \* per actor: [pc, conn, tmr] of its current request
    ans,        \* per actor: the answer delivered to its awaited statement
    fd,         \* per fenced actor: [n, committing, age]
    fout,       \* per fenced actor and call: the reported FencedOutcome (ghost)
    fcomm,      \* per fenced actor and call: the server committed it (ghost)
    gh,         \* ghost: [p3, occ, cas, everOk]
    envf        \* ghost: faults seen, for LeaseSurvivesWhileStoreAnswers' premise

slotVars  == <<mx, mtxAge, slot, ho, ct>>
connVars  == <<cmode, cq, stx, cdisc>>
rowVars   == <<row, rowAge>>
actorVars == <<hd, rq, ans, fd>>
ghostVars == <<fout, fcomm, gh, envf>>
vars == <<clock, slotVars, connVars, rowVars, actorVars, ghostVars>>

-----------------------------------------------------------------------------
TypeOK ==
    /\ clock \in 0..MaxClock
    /\ mx \in [h : Actor \cup {NoActor}, q : Seq(Actor)]
    /\ mtxAge \in 0..MtxAgeCap
    /\ slot \in [st : {"Empty", "Connecting", "Ready"}, conn : Conns \cup {NoConn}]
    /\ ho \in [left : 0..HO_MAX, err : {"none", "transient", "fatal"}, fails : 0..HoFailCap]
    /\ ct.stage \in {"none", "creds", "tcp", "tls", "done"}
    /\ ct.res \in {"none", "ok", "transient", "fatal"}
    /\ ct.addr \in 0..NAddr /\ ct.outer \in 0..CT_OUTER /\ ct.tcp \in 0..CT_TCP
    /\ ct.age \in 0..CtAgeCap /\ ct.conn \in Conns \cup {NoConn}
    /\ cmode \in [Conns -> {"free", "answering", "silent", "closed"}]
    /\ \A c \in Conns : \A i \in DOMAIN cq[c] : cq[c][i].kind \in MsgKinds
    /\ cdisc \in [Conns -> BOOLEAN]
    /\ \A k \in Keys : row[k] \in RowRec /\ rowAge[k] \in 0..LEASE
    /\ \A a \in Actor : rq[a].pc \in {"idle", "wait", "conn", "backoff", "end", "sleep", "perform"} \cup InFPcs
    /\ \A a \in Actor : rq[a].tmr \in {NoTimer} \cup Nat
    /\ ans \in [Actor -> Answer]
    /\ \A h \in Holders : hd[h].cs \in {"Holding", "Renewing", "RenewResolving", "Idle"}
                          /\ hd[h].st \in {"Held", "Lost", "Expired", "Failed"}
                          /\ hd[h].la \in 0..(HOLD + 1)
    /\ \A a \in FActors : fd[a].n \in 0..MaxFencedCalls /\ fd[a].age \in 0..FAgeCap
    /\ gh \in [p3 : BOOLEAN, occ : BOOLEAN, cas : BOOLEAN, everOk : BOOLEAN]

-----------------------------------------------------------------------------
(* The slot's mutex: tokio::sync::Mutex (rt.rs:18), FIFO. A released permit *)
(* goes to the head waiter at once (tokio batch_semaphore assigns it in the *)
(* release), so a newcomer never barges past a waiter. A waiter dropped     *)
(* after being handed the permit gives it to the next one.                  *)
-----------------------------------------------------------------------------
MRelease(m) == IF m.q = <<>> THEN [h |-> NoActor, q |-> <<>>]
               ELSE [h |-> Head(m.q), q |-> Tail(m.q)]
MEnqueue(m, a) == IF m.h = NoActor /\ m.q = <<>> THEN [h |-> a, q |-> <<>>]
                  ELSE [h |-> m.h, q |-> Append(m.q, a)]
MLeave(m, a) == IF m.h = a THEN MRelease(m)
                ELSE [h |-> m.h, q |-> SelectSeq(m.q, LAMBDA x : x # a)]
\* `rel`: this step released the mutex (a holder that re-locks at once holds
\* a new guard).
MxSet(m, rel) == /\ mx' = m
                 /\ mtxAge' = IF rel \/ m.h # mx.h THEN 0 ELSE mtxAge

(* The rows and the server's view                                          *)
RowNamesSession(k) == row[k].owner = "me" /\ row[k].fence = GFence /\ ~row[k].rel
\* lock_core written_by (lib.rs:202-204): the record names this client,
\* unreleased, written by the request with writer tag t.
WrittenBy(r, t) == r.owner = "me" /\ ~r.rel /\ r.wr = t
\* lock_core::condition_holds (lib.rs:901-907); heartbeats always expect Some(v).
ConditionHolds(exp, r) == r.owner # "none" /\ r.ver = exp

\* Marks every other open transaction that took a snapshot on key k: a
\* lock-row write committed after its snapshot (DSQL OCC, spec 5).
MarkDirty(k, c0, s) ==
    [c \in Conns |-> IF c # c0 /\ s[c].open /\ s[c].snap /\ s[c].key = k
                     THEN [s[c] EXCEPT !.dirty = TRUE] ELSE s[c]]

AwaitingOn(c) == {cq[c][i].who : i \in DOMAIN cq[c]} \ {NoActor}
\* The connection ended: tokio-postgres's connection task ends and every
\* request still waiting gets Error::closed() (no SQLSTATE).
ClosedAns(c) == [a \in Actor |-> IF a \in AwaitingOn(c) THEN ErrAns("nostate") ELSE ans[a]]
Deliver(m, x) == IF m.who # NoActor THEN [ans EXCEPT ![m.who] = x] ELSE ans
\* A request that gave up on a connection no longer awaits its answers:
\* tokio-postgres drops answers whose receiver is gone.
Scrub(q, a) == [i \in DOMAIN q |-> IF q[i].who = a THEN [q[i] EXCEPT !.who = NoActor] ELSE q[i]]

\* Writer-tag relabelling when the holder's core moves on (see RowRec).
CurStale == ("cur" :> "stale")
AllStale == ("cur" :> "stale") @@ ("pend" :> "stale")
CurToPend == ("cur" :> "pend") @@ ("pend" :> "stale")
Relabel(t, map) == IF t \in DOMAIN map THEN map[t] ELSE t
RelabelQ(q0, h, map) ==
    [c \in Conns |-> [i \in DOMAIN q0[c] |->
        IF q0[c][i].kind = "CASW" /\ q0[c][i].src = h
        THEN [q0[c][i] EXCEPT !.tag = Relabel(@, map)] ELSE q0[c][i]]]

(* Classification (dsql.rs)                                                *)
\* dsql.rs:517-521: an error before COMMIT, through classify (208-226).
BeforeCommitOutcome(cls) ==
    CASE cls = "occ"     -> "Retry"
      [] cls = "other"   -> "Retry"
      [] cls = "nostate" -> "Unknown"
      [] cls = "fatal"   -> "Fatal"
\* dsql.rs:249-257 commit_failure.
CommitFailure(cls) ==
    CASE cls = "occ"                  -> "Retry"
      [] cls \in {"other", "nostate"} -> "Unknown"
      [] cls = "fatal"                -> "Fatal"
\* dsql.rs:669-685: the cas write's answer as a lock_core::WriteAnswer.
WriteAnswerOf(x) ==
    IF x.res = "ok"
    THEN IF x.rows = 1 THEN [k |-> "applied", cert |-> FALSE]
         ELSE [k |-> "notapplied", cert |-> TRUE]
    ELSE CASE x.cls = "occ"     -> [k |-> "notapplied", cert |-> TRUE]
           [] x.cls = "other"   -> [k |-> "notapplied", cert |-> FALSE]
           [] x.cls = "nostate" -> [k |-> "unknown", cert |-> FALSE]
           [] x.cls = "fatal"   -> [k |-> "fatal", cert |-> FALSE]
\* store.rs:147-151 with read_on's mapping (dsql.rs:339-345): ReadBack.
ReadBackOf(x) ==
    IF x.res = "ok" THEN [k |-> "record", rec |-> x.rec]
    ELSE IF x.cls = "fatal" THEN [k |-> "fatal", rec |-> NoRec]
    ELSE [k |-> "transient", rec |-> NoRec]
\* lock_core::cas_outcome (lib.rs:987-1012) for WriteAnswer::NotApplied.
CasOutcomeNotApplied(exp, cert, rb) ==
    CASE rb.k = "record"    -> IF ConditionHolds(exp, rb.rec) THEN "Unknown" ELSE "Conflict"
      [] rb.k = "transient" -> "Unknown"
      [] rb.k = "fatal"     -> IF cert THEN "Fatal" ELSE "Unknown"

\* Ghost check of spec 1.4's table at the moment `cas` reports (the write's
\* message was answered, or it is still queued if the outcome is Unknown).
CurQueued(h) == \E c \in Conns : \E i \in DOMAIN cq[c] :
                    cq[c][i].kind = "CASW" /\ cq[c][i].src = h /\ cq[c][i].tag = "cur"
CasPromiseBroken(h, verdict, r) ==
    \/ verdict = "Ok" /\ ~hd[h].wap
    \/ verdict = "Fatal" /\ (hd[h].wap \/ CurQueued(h))
    \/ verdict = "Conflict" /\ ( ConditionHolds(hd[h].ver, r)
                                \/ (hd[h].wap /\ r.ver < hd[h].ver + 1)
                                \/ CurQueued(h) )

\* Fault classes for the premise of LeaseSurvivesWhileStoreAnswers: at most
\* one stuck connection or connect attempt, and nothing else failing.
Stuck == [envf EXCEPT !.stuck = Min(@ + 1, 2)]
Other == [envf EXCEPT !.other = 1]

-----------------------------------------------------------------------------
(* Messages each actor sends                                               *)
-----------------------------------------------------------------------------
FMsg(kind, a) == Msg(kind, a, a, a, fd[a].n, FKey[a], 0, 0, "none")
FireForget(kind, a) == Msg(kind, NoActor, a, a, fd[a].n, FKey[a], 0, 0, "none")
CasMsg(h) == Msg("CASW", h, h, NoActor, 0, h, hd[h].ver, hd[h].ver + 1, "cur")
ReadMsg(a, k) == Msg("READ", a, a, NoActor, 0, k, 0, 0, "none")

\* The first statement `f` sends once it runs on the connection.
FirstMsg(a) ==
    IF a \in Holders THEN (IF hd[a].op = "cas" THEN CasMsg(a) ELSE ReadMsg(a, a))
    ELSE IF a \in FActors THEN FMsg("BEGIN", a)
    ELSE ReadMsg(a, RKey[a])
FirstPc(a) ==
    IF a \in Holders THEN (IF hd[a].op = "cas" THEN "casw" ELSE "read")
    ELSE IF a \in FActors THEN "begin" ELSE "read"
\* conn_slot.rs:226-228: `limit` (fenced_timeout) starts with f; a driver
\* request keeps its rpc_timeout (client.rs:573, 591); a direct read has none.
FirstTmr(a) == IF a \in FActors THEN FT ELSE rq[a].tmr
\* The wait for the connect handle (conn_slot.rs:196-202) has no bound of
\* its own: fenced_wait bounded only the mutex (conn_slot.rs:182), and
\* fenced_timeout only f. A driver request's rpc_timeout keeps running.
ConnTmr(a) == IF a \in FActors THEN NoTimer ELSE rq[a].tmr

\* conn_slot.rs:219-228: f(client) is polled; its first statement is sent in
\* that poll. tokio-postgres InnerClient::send (client.rs:96-107) fails at
\* once with Error::closed() if the connection task has ended.
StartF(a, c) ==
    /\ rq' = [rq EXCEPT ![a] = [pc |-> FirstPc(a), conn |-> c, tmr |-> FirstTmr(a)]]
    /\ IF cmode[c] = "closed"
       THEN /\ ans' = [ans EXCEPT ![a] = ErrAns("nostate")]
            /\ cq' = cq
       ELSE /\ cq' = [cq EXCEPT ![c] = Append(@, FirstMsg(a))]
            /\ ans' = [ans EXCEPT ![a] = NoAns]

\* The next statement of f after an answer: the answer is consumed.
SendNext(a, m, pc2) ==
    LET c == rq[a].conn IN
    /\ rq' = [rq EXCEPT ![a].pc = pc2]
    /\ IF cmode[c] = "closed"
       THEN /\ ans' = [ans EXCEPT ![a] = ErrAns("nostate")]
            /\ cq' = cq
       ELSE /\ cq' = [cq EXCEPT ![c] = Append(@, m)]
            /\ ans' = [ans EXCEPT ![a] = NoAns]

\* tokio-postgres Transaction::drop (transaction.rs:33-41) and
\* RollbackIfNotDone (transaction_builder.rs:109-122): ROLLBACK queued, no
\* one awaits it; a send on a closed connection is ignored.
WithRollback(q0, a) ==
    LET c == rq[a].conn IN
    IF cmode[c] = "closed" THEN q0
    ELSE [q0 EXCEPT ![c] = Append(@, FireForget("ROLLBACK", a))]

-----------------------------------------------------------------------------
(* Holder: lock_core holder transitions (lib.rs:467-654) and the driver    *)
(* around them (client.rs:1168-1240). Each operator assigns hd, rq, mx,     *)
(* mtxAge, row, cq; `m0` is the mutex after this step's release, `q0` the   *)
(* queues before relabelling.                                               *)
-----------------------------------------------------------------------------
\* held(...) -> Holding, Command::Nothing (lib.rs:431-455): back to the
\* heartbeat wait (client.rs:1196-1198).
HeldNext(h, ver, la, pend, pa, map, m0, rel, q0) ==
    /\ hd' = [hd EXCEPT ![h].cs = "Holding", ![h].ver = ver, ![h].la = la,
                        ![h].pend = pend, ![h].pa = IF pend THEN pa ELSE 0,
                        ![h].ca = 0, ![h].op = "none", ![h].wcert = FALSE]
    /\ rq' = [rq EXCEPT ![h] = IdleReq("idle")]
    /\ row' = [row EXCEPT ![h].wr = Relabel(@, map)]
    /\ cq' = RelabelQ(q0, h, map)
    /\ MxSet(m0, rel)

\* The session ends (client.rs:1204-1239): Lost, Expired or Failed.
EndNext(h, st, m0, rel, q0) ==
    /\ hd' = [hd EXCEPT ![h].cs = "Idle", ![h].st = st, ![h].op = "none"]
    /\ rq' = [rq EXCEPT ![h] = IdleReq("end")]
    /\ row' = row
    /\ cq' = q0
    /\ MxSet(m0, rel)

\* RenewResolving + Command::Read (lib.rs:557-567, 630). The renewal task
\* goes on to perform(Read) (client.rs:1172) in the same poll, but the
\* mutex was released when the last request returned (or never held), so
\* another task may lock it first: HolderPerform is a separate step.
ResolveNext(h, m0, rel, q0) ==
    /\ hd' = [hd EXCEPT ![h].cs = "RenewResolving", ![h].op = "read"]
    /\ rq' = [rq EXCEPT ![h] = IdleReq("perform")]
    /\ row' = row
    /\ cq' = q0
    /\ MxSet(m0, rel)

\* Renewing + CasOk (lib.rs:515): lease dated from the heartbeat's send.
OnCasOk(h, m0, q0) ==
    HeldNext(h, hd[h].ver + 1, hd[h].ca, hd[h].pend, hd[h].pa, CurStale, m0, TRUE, q0)

\* Renewing + CasConflict(r) (lib.rs:516-550).
OnCasConflict(h, r, m0, q0) ==
    IF r.fence = GFence
    THEN IF WrittenBy(r, "cur")
         THEN HeldNext(h, r.ver, hd[h].ca, FALSE, 0, AllStale, m0, TRUE, q0)
         ELSE IF hd[h].pend /\ WrittenBy(r, "pend")
         THEN HeldNext(h, r.ver, hd[h].pa, FALSE, 0, AllStale, m0, TRUE, q0)
         ELSE IF r.owner = "me" /\ ~r.rel
         THEN HeldNext(h, r.ver, hd[h].la, hd[h].pend, hd[h].pa, CurStale, m0, TRUE, q0)
         ELSE EndNext(h, "Lost", m0, TRUE, q0)
    ELSE EndNext(h, "Lost", m0, TRUE, q0)

\* Renewing + CasUnknown (lib.rs:551-569): abandon once the lease is not
\* valid (is_valid, lib.rs:1015-1020), else resolve by reading.
OnCasUnknown(h, m0, rel, q0) ==
    IF hd[h].la > HOLD THEN EndNext(h, "Expired", m0, rel, q0)
    ELSE ResolveNext(h, m0, rel, q0)

\* RenewResolving + ReadDone(r) (lib.rs:592-623).
OnReadDone(h, r, m0, q0) ==
    IF r.owner = "me" /\ r.fence = GFence /\ ~r.rel
    THEN IF r.ver = hd[h].ver
         THEN HeldNext(h, hd[h].ver, hd[h].la, TRUE, hd[h].ca, CurToPend, m0, TRUE, q0)
         ELSE IF WrittenBy(r, "cur")
         THEN HeldNext(h, r.ver, hd[h].ca, FALSE, 0, AllStale, m0, TRUE, q0)
         ELSE IF hd[h].pend /\ WrittenBy(r, "pend")
         THEN HeldNext(h, r.ver, hd[h].pa, FALSE, 0, AllStale, m0, TRUE, q0)
         ELSE HeldNext(h, r.ver, hd[h].la, hd[h].pend, hd[h].pa, CurStale, m0, TRUE, q0)
    ELSE EndNext(h, "Lost", m0, TRUE, q0)

\* RenewResolving + ReadFailed (lib.rs:624-632).
OnReadFailed(h, m0, q0) ==
    IF hd[h].la > HOLD THEN EndNext(h, "Expired", m0, FALSE, q0)
    ELSE ResolveNext(h, m0, FALSE, q0)

\* client.rs:579-582: a failed read waits out a backoff before ReadFailed is
\* delivered, never past give_up_at (lease_start + hold, 642-653) plus 1 ms.
BackoffSet(h) ==
    IF hd[h].la > HOLD THEN {0}
    ELSE {Min(b, HOLD - hd[h].la + 1) : b \in BO_MIN..BO_MAX}
BackoffNext(h, b, m0, rel) ==
    /\ hd' = hd
    /\ rq' = [rq EXCEPT ![h] = [pc |-> "backoff", conn |-> NoConn, tmr |-> b]]
    /\ row' = row
    /\ cq' = cq
    /\ MxSet(m0, rel)

\* A cas verdict reaches the core through perform (client.rs:591-606).
\* `m0`: the mutex after the request released it.
CasVerdict(h, verdict, r, m0, q0) ==
    /\ gh' = [gh EXCEPT !.cas = @ \/ CasPromiseBroken(h, verdict, r)]
    /\ CASE verdict = "Ok"       -> OnCasOk(h, m0, q0)
         [] verdict = "Conflict" -> OnCasConflict(h, r, m0, q0)
         [] verdict = "Unknown"  -> OnCasUnknown(h, m0, TRUE, q0)
         [] verdict = "Fatal"    -> EndNext(h, "Failed", m0, TRUE, q0)

-----------------------------------------------------------------------------
(* Leaving the request before f ran (conn_slot.rs:190-193, 208-216):        *)
(* a hold-off replay or a connect failure. Nothing was sent. Assigns        *)
(* hd, rq, ans, fd, mx, mtxAge, row, cq, fout, gh; `e` is the StoreError.  *)
-----------------------------------------------------------------------------
FailBeforeF(a, e) ==
    \/ /\ a \in FActors
       \* dsql.rs:504-505: Err(Fatal) -> Fatal, Err(Transient) -> Retry.
       /\ fout' = [fout EXCEPT ![a][fd[a].n] = IF e = "fatal" THEN "Fatal" ELSE "Retry"]
       /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
       /\ MxSet(MRelease(mx), TRUE)
       /\ UNCHANGED <<hd, ans, fd, row, cq, gh>>
    \/ /\ a \in Holders /\ hd[a].op = "cas"
       \* dsql.rs:696-701: Transient -> CasOutcome::Unknown ("the write was
       \* never sent"), Fatal -> Fatal; perform maps them (client.rs:601-605).
       /\ CasVerdict(a, IF e = "fatal" THEN "Fatal" ELSE "Unknown", NoRec, MRelease(mx), cq)
       /\ UNCHANGED <<ans, fd, fout>>
    \/ /\ a \in Holders /\ hd[a].op = "read"
       \* client.rs:578-582: Fatal -> Error::Store (the session fails),
       \* Transient -> backoff then ReadFailed.
       /\ IF e = "fatal"
          THEN EndNext(a, "Failed", MRelease(mx), TRUE, cq)
          ELSE \E b \in BackoffSet(a) : BackoffNext(a, b, MRelease(mx), TRUE)
       /\ UNCHANGED <<ans, fd, fout, gh>>
    \/ /\ a \in RActors
       /\ rq' = [rq EXCEPT ![a] = IF RKind[a] = "poll"
                                  THEN [pc |-> "sleep", conn |-> NoConn, tmr |-> POLL_SLEEP]
                                  ELSE IdleReq("idle")]
       /\ MxSet(MRelease(mx), TRUE)
       /\ UNCHANGED <<hd, ans, fd, row, cq, fout, gh>>

-----------------------------------------------------------------------------
(* ConnSlot::with_conn_limit after the mutex is acquired                   *)
(* (conn_slot.rs:186-202). One synchronous block: no await until the       *)
(* connect handle or f's first statement.                                   *)
-----------------------------------------------------------------------------
SlotFree == slot.st = "Empty" \/ (slot.st = "Ready" /\ cmode[slot.conn] = "closed")

\* conn_slot.rs:186-193: empty (or its client closed) and holding off: the
\* last connect error is returned without connecting.
SlotCheckHeldOff(a) ==
    /\ mx.h = a /\ rq[a].pc = "wait"
    /\ SlotFree
    /\ ho.left > 0 /\ ho.err # "none"
    /\ slot' = [st |-> "Empty", conn |-> NoConn]
    /\ FailBeforeF(a, ho.err)
    /\ UNCHANGED <<clock, ho, ct, cmode, stx, cdisc, rowAge, envf, fcomm>>

\* conn_slot.rs:186-195: empty and not holding off: spawn the connect.
SlotCheckSpawn(a) ==
    /\ mx.h = a /\ rq[a].pc = "wait"
    /\ SlotFree
    /\ ~(ho.left > 0 /\ ho.err # "none")
    /\ slot' = [st |-> "Connecting", conn |-> NoConn]
    /\ ct' = NewCt
    /\ rq' = [rq EXCEPT ![a] = [pc |-> "conn", conn |-> NoConn, tmr |-> ConnTmr(a)]]
    /\ UNCHANGED <<clock, mx, mtxAge, ho, connVars, rowVars, hd, ans, fd, ghostVars>>

\* conn_slot.rs:196-202: a connect is running (or finished, its result kept):
\* await its handle by reference.
SlotCheckConnecting(a) ==
    /\ mx.h = a /\ rq[a].pc = "wait"
    /\ slot.st = "Connecting"
    /\ rq' = [rq EXCEPT ![a] = [pc |-> "conn", conn |-> NoConn, tmr |-> ConnTmr(a)]]
    /\ UNCHANGED <<clock, slotVars, connVars, rowVars, hd, ans, fd, ghostVars>>

\* conn_slot.rs:186, 219-228: a live connection: run f on it.
SlotCheckReady(a) ==
    /\ mx.h = a /\ rq[a].pc = "wait"
    /\ slot.st = "Ready" /\ cmode[slot.conn] # "closed"
    /\ StartF(a, slot.conn)
    /\ UNCHANGED <<clock, slotVars, cmode, stx, cdisc, rowVars, hd, fd, ghostVars>>

\* conn_slot.rs:203-207, 219-228: the connect succeeded: Ready, hold-off
\* reset, f runs. The client is not checked for is_closed here (#27, D-8).
ConnectHandleOk(a) ==
    /\ rq[a].pc = "conn" /\ mx.h = a
    /\ ct.stage = "done" /\ ct.res = "ok"
    /\ slot' = [st |-> "Ready", conn |-> ct.conn]
    /\ ho' = [left |-> 0, err |-> "none", fails |-> 0]
    /\ ct' = NoCt
    /\ StartF(a, ct.conn)
    /\ UNCHANGED <<clock, mx, mtxAge, cmode, stx, cdisc, rowVars, hd, fd, ghostVars>>

\* conn_slot.rs:208-212, 59-67: the connect failed: Empty, hold-off armed
\* (BASE doubled per consecutive failure up to MAX; equal jitter
\* `ms/2 + random_inclusive(0, ms - ms/2)`, i.e. [floor(ms/2), ms], line 64),
\* error returned.
ConnectHandleErr(a) ==
    /\ rq[a].pc = "conn" /\ mx.h = a
    /\ ct.stage = "done" /\ ct.res \in {"transient", "fatal"}
    /\ LET f == Min(ho.fails + 1, HoFailCap)
           d == HoDelay(f)
       IN \E j \in (d \div 2)..d :
            ho' = [left |-> Min(j, HO_MAX), err |-> ct.res, fails |-> f]
    /\ slot' = [st |-> "Empty", conn |-> NoConn]
    /\ ct' = NoCt
    /\ FailBeforeF(a, ct.res)
    /\ UNCHANGED <<clock, cmode, stx, cdisc, rowAge, envf, fcomm>>

-----------------------------------------------------------------------------
(* The connect task: dsql.rs connect() (125-189) in its own tokio task.     *)
(* Its only bounds are the outer CONNECT_TIMEOUT, armed after the token     *)
(* (dsql.rs:176), and tokio-postgres's per-address connect_timeout          *)
(* (dsql.rs:152; connect_socket.rs:25). Callers cannot cancel it.           *)
-----------------------------------------------------------------------------
\* dsql.rs:131-142, 143-176: the IAM token is built with the SDK's
\* credentials provider (aws-sdk-dsql auth_token.rs: provide_credentials,
\* no timeout), then the outer timeout starts around cfg.connect, which
\* resolves the host (instant here) and tries the first address.
ConnectToken ==
    /\ ct.stage = "creds" /\ ~ct.credsStuck
    /\ ct' = [ct EXCEPT !.stage = "tcp", !.addr = 1, !.outer = CT_OUTER, !.tcp = CT_TCP]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

\* Fault: the credentials call does not return (a hung credential_process,
\* an STS/SSO endpoint that never answers; D-1).
ConnectTokenStall ==
    /\ ct.stage = "creds" /\ ~ct.credsStuck
    /\ ct' = [ct EXCEPT !.credsStuck = TRUE]
    /\ envf' = Stuck
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, fout, fcomm, gh>>

\* Fault: a slow credentials call returns after all.
ConnectTokenResume ==
    /\ ct.stage = "creds" /\ ct.credsStuck
    /\ ct' = [ct EXCEPT !.credsStuck = FALSE]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

\* Fault: the token cannot be built (dsql.rs:142: Transient).
ConnectTokenFail ==
    /\ ct.stage = "creds"
    /\ ct' = [ct EXCEPT !.stage = "done", !.res = "transient", !.credsStuck = FALSE]
    /\ envf' = Other
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, fout, fcomm, gh>>

\* tokio-postgres connect.rs:110-119: on an error, `continue` with the next
\* resolved address under a fresh connect_timeout; after the last, the
\* error (no SQLSTATE: Transient, dsql.rs:179).
NextAddr ==
    IF ct.addr < NAddr
    THEN [ct EXCEPT !.addr = @ + 1, !.tcp = CT_TCP]
    ELSE [ct EXCEPT !.stage = "done", !.res = "transient"]

\* A network step of cfg.connect (TCP handshake, TLS, startup, auth) needs
\* round trips, so once the outer timer is due (outer = 0) the next poll of
\* the inner future pends and tokio's Timeout fires (it polls the inner
\* future first, then its timer): such steps need ct.outer > 0.
ConnectTcpOk ==
    /\ ct.stage = "tcp" /\ AddrMode[ct.addr] = "ok" /\ ct.outer > 0
    /\ ct' = [ct EXCEPT !.stage = "tls"]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

ConnectTcpRefused ==
    /\ ct.stage = "tcp" /\ AddrMode[ct.addr] = "refuse" /\ ct.outer > 0
    /\ ct' = NextAddr
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

\* connect_socket.rs:25 connect_with_timeout: a black-holed address gives up
\* after connect_timeout (a local timer, not a network step).
ConnectTcpTimeout ==
    /\ ct.stage = "tcp" /\ AddrMode[ct.addr] = "blackhole" /\ ct.tcp = 0
    /\ ct' = NextAddr
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

FreeConn(c) ==
    /\ cmode[c] \in {"free", "closed"}
    /\ c # slot.conn /\ c # ct.conn
    /\ \A a \in Actor : rq[a].conn # c

\* dsql.rs:176-180, 187: TLS, startup and authentication succeed; the
\* connection task is spawned with no handle kept.
ConnectStartupOk ==
    /\ ct.stage = "tls" /\ ~ct.tlsStuck /\ ct.outer > 0
    /\ \E c \in Conns :
          /\ FreeConn(c)
          /\ ct' = [ct EXCEPT !.stage = "done", !.res = "ok", !.conn = c]
          /\ cmode' = [cmode EXCEPT ![c] = "answering"]
          /\ cq' = [cq EXCEPT ![c] = <<>>]
          /\ stx' = [stx EXCEPT ![c] = NoTx]
          /\ cdisc' = [cdisc EXCEPT ![c] = FALSE]
    /\ gh' = [gh EXCEPT !.everOk = TRUE]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, rowVars, actorVars, fout, fcomm, envf>>

\* Fault: the peer accepted TCP and goes silent in TLS/startup (#3's trigger;
\* D-4).
ConnectStartupStall ==
    /\ ct.stage = "tls" /\ ~ct.tlsStuck
    /\ ct' = [ct EXCEPT !.tlsStuck = TRUE]
    /\ envf' = Stuck
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, fout, fcomm, gh>>

\* Fault: the server refuses the login with a SQLSTATE (dsql.rs:177-178,
\* startup_failure 199-206: class 53/08/57P03 Transient, others Fatal).
ConnectStartupRefused(e) ==
    /\ ct.stage = "tls" /\ ct.outer > 0
    /\ e \in {"transient", "fatal"}
    /\ ct' = [ct EXCEPT !.stage = "done", !.res = e]
    /\ envf' = Other
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, fout, fcomm, gh>>

\* dsql.rs:181-185: the outer timeout fires; the connect future and its
\* socket are dropped; Transient.
ConnectTimeout ==
    /\ ct.stage \in {"tcp", "tls"} /\ ct.outer = 0
    /\ ct' = [ct EXCEPT !.stage = "done", !.res = "transient"]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, connVars, rowVars, actorVars, ghostVars>>

-----------------------------------------------------------------------------
(* The server (DSQL; the scripted server dsql_fake_pg.rs in tests). It      *)
(* processes an answering connection's queue in order. Variants: "ok" is   *)
(* the statement's semantics; the rest are injected answers (the menu of    *)
(* dsql_contract.rs:16-74, plus silence and late processing elsewhere).     *)
-----------------------------------------------------------------------------
TxVariants == {"ok", "err_occ", "err_fatal", "err_other", "drop"}
WriteVariants == TxVariants \cup {"applied_err", "applied_drop"}
ErrCls(v) == CASE v = "err_occ" -> "occ" [] v = "err_fatal" -> "fatal"
               [] v = "err_other" -> "other" [] v = "applied_err" -> "other"
FaultEnv(v) == IF v = "ok" THEN envf ELSE Other

Serving(c, kind) == cmode[c] = "answering" /\ cq[c] # <<>> /\ Head(cq[c]).kind = kind

\* "drop": the connection closes before the statement is processed; the
\* server rolls back an open transaction.
CloseNow(c) ==
    /\ cmode' = [cmode EXCEPT ![c] = "closed"]
    /\ ans' = ClosedAns(c)
    /\ cq' = [cq EXCEPT ![c] = <<>>]
    /\ stx' = [stx EXCEPT ![c] = NoTx]

ServerBegin(c, v) ==
    /\ Serving(c, "BEGIN") /\ v \in TxVariants
    /\ LET m == Head(cq[c]) IN
       IF v = "drop" THEN CloseNow(c)
       ELSE /\ cq' = [cq EXCEPT ![c] = Tail(@)]
            /\ stx' = IF v = "ok"
                      THEN [stx EXCEPT ![c] = [NoTx EXCEPT !.open = TRUE, !.key = m.key,
                                                           !.txo = m.txo, !.n = m.n]]
                      ELSE stx
            /\ ans' = Deliver(m, IF v = "ok" THEN OkAns(0, NoRec) ELSE ErrAns(ErrCls(v)))
            /\ cmode' = cmode
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* The no-op lock-row UPDATE (dsql.rs:482-488): the snapshot is taken now;
\* it matches iff the row still names the guard (owner, fence, unreleased).
ServerLockRow(c, v) ==
    /\ Serving(c, "LOCK") /\ v \in TxVariants
    /\ LET m == Head(cq[c])
           s == stx[c]
           match == s.open /\ ~s.failed /\ RowNamesSession(m.key)
       IN
       IF v = "drop" THEN CloseNow(c)
       ELSE /\ cq' = [cq EXCEPT ![c] = Tail(@)]
            /\ stx' = IF v = "ok"
                      THEN [stx EXCEPT ![c].snap = s.open, ![c].wrote = match]
                      ELSE [stx EXCEPT ![c].failed = s.open]
            /\ ans' = Deliver(m, IF v = "ok" /\ s.failed THEN ErrAns("other")   \* 25P02
                                 ELSE IF v = "ok" THEN OkAns(IF match THEN 1 ELSE 0, NoRec)
                                 ELSE ErrAns(ErrCls(v)))
            /\ cmode' = cmode
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* The caller's statement (dsql.rs:493-495): writes resource rows, which
\* take effect only if the transaction commits (fcomm).
ServerStatement(c, v) ==
    /\ Serving(c, "STMT") /\ v \in TxVariants
    /\ LET m == Head(cq[c]) s == stx[c] IN
       IF v = "drop" THEN CloseNow(c)
       ELSE /\ cq' = [cq EXCEPT ![c] = Tail(@)]
            /\ stx' = IF v = "ok" /\ ~s.failed
                      THEN [stx EXCEPT ![c].snap = s.open]
                      ELSE [stx EXCEPT ![c].failed = s.open]
            /\ ans' = Deliver(m, IF v = "ok" /\ ~s.failed THEN OkAns(1, NoRec)
                                 ELSE IF v = "ok" THEN ErrAns("other")   \* 25P02
                                 ELSE ErrAns(ErrCls(v)))
            /\ cmode' = cmode
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* COMMIT (dsql.rs:497; tokio-postgres batch_execute ignores the command
\* tag, simple_query.rs:46-62). DSQL OCC: a transaction that wrote the lock
\* row aborts with 40001 if a lock-row write committed after its snapshot
\* (spec 5, A6). A failed transaction is answered with the ROLLBACK tag,
\* which the client cannot tell from success (not committed).
CommitOk(s) == s.open /\ ~s.failed /\ ~(s.wrote /\ s.dirty)
ServerCommit(c, v) ==
    /\ Serving(c, "COMMIT") /\ v \in WriteVariants
    /\ LET m == Head(cq[c])
           s == stx[c]
           commits == v \in {"ok", "applied_err", "applied_drop"} /\ CommitOk(s)
           k == s.key
           s1 == IF commits /\ s.wrote THEN MarkDirty(k, c, stx) ELSE stx
       IN
       /\ v \in {"applied_err", "applied_drop"} => CommitOk(s)
       /\ fcomm' = IF commits /\ s.txo # NoActor
                   THEN [fcomm EXCEPT ![s.txo][s.n] = TRUE] ELSE fcomm
       \* P3 at the commit: the lock row names the session; and no
       \* lock-row write committed after the snapshot.
       /\ gh' = [gh EXCEPT !.p3 = @ \/ (commits /\ ~RowNamesSession(k)),
                           !.occ = @ \/ (commits /\ s.dirty)]
       /\ IF v \in {"drop", "applied_drop"}
          THEN /\ cmode' = [cmode EXCEPT ![c] = "closed"]
               /\ ans' = ClosedAns(c)
               /\ cq' = [cq EXCEPT ![c] = <<>>]
               /\ stx' = [s1 EXCEPT ![c] = NoTx]
          ELSE /\ cmode' = cmode
               /\ cq' = [cq EXCEPT ![c] = Tail(@)]
               /\ stx' = [s1 EXCEPT ![c] = NoTx]
               /\ ans' = Deliver(m,
                     CASE v = "ok" /\ commits -> OkAns(0, NoRec)
                       [] v = "ok" /\ s.open /\ s.failed -> OkAns(0, NoRec) \* ROLLBACK tag
                       [] v = "ok" /\ ~s.open -> OkAns(0, NoRec)            \* no transaction
                       [] v = "ok" -> ErrAns("occ")                          \* OCC abort
                       [] OTHER -> ErrAns(ErrCls(v)))
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout>>

\* ROLLBACK, awaited (dsql.rs:489) or fire-and-forget (Transaction drop).
ServerRollback(c, v) ==
    /\ Serving(c, "ROLLBACK") /\ v \in TxVariants
    /\ LET m == Head(cq[c]) IN
       IF v = "drop" THEN CloseNow(c)
       ELSE /\ cq' = [cq EXCEPT ![c] = Tail(@)]
            /\ stx' = [stx EXCEPT ![c] = NoTx]
            /\ ans' = Deliver(m, IF v = "ok" THEN OkAns(0, NoRec) ELSE ErrAns(ErrCls(v)))
            /\ cmode' = cmode
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* The cas write (dsql.rs:652-661): an autocommit
\* `UPDATE ... WHERE key = $1 AND version = $8`. "applied_err": applied, then
\* an error (40003, XX000); "applied_drop": applied, then the connection
\* drops (dsql_contract.rs AppliedThenError / AppliedThenDrop).
ServerCasWrite(c, v) ==
    /\ Serving(c, "CASW") /\ v \in WriteVariants
    /\ LET m == Head(cq[c])
           cond == row[m.key].ver = m.exp
           applies == cond /\ v \in {"ok", "applied_err", "applied_drop"}
           k == m.key
           s1 == IF applies THEN MarkDirty(k, c, stx) ELSE stx
       IN
       /\ v \in {"applied_err", "applied_drop"} => cond
       /\ row' = IF applies THEN [row EXCEPT ![k].ver = m.nver, ![k].wr = m.tag] ELSE row
       /\ rowAge' = IF applies THEN [rowAge EXCEPT ![k] = 0] ELSE rowAge
       /\ hd' = IF applies /\ m.src \in Holders /\ m.tag = "cur"
                THEN [hd EXCEPT ![m.src].wap = TRUE] ELSE hd
       /\ IF v \in {"drop", "applied_drop"}
          THEN /\ cmode' = [cmode EXCEPT ![c] = "closed"]
               /\ ans' = ClosedAns(c)
               /\ cq' = [cq EXCEPT ![c] = <<>>]
               /\ stx' = [s1 EXCEPT ![c] = NoTx]
          ELSE /\ cmode' = cmode
               /\ cq' = [cq EXCEPT ![c] = Tail(@)]
               /\ stx' = s1
               /\ ans' = Deliver(m, IF v = "ok" THEN OkAns(IF cond THEN 1 ELSE 0, NoRec)
                                    ELSE ErrAns(ErrCls(v)))
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rq, fd, fout, fcomm, gh>>

\* read_on's SELECT (dsql.rs:336-345), linearizable (A5).
ServerRead(c, v) ==
    /\ Serving(c, "READ") /\ v \in TxVariants
    /\ LET m == Head(cq[c]) IN
       IF v = "drop" THEN CloseNow(c)
       ELSE /\ cq' = [cq EXCEPT ![c] = Tail(@)]
            /\ ans' = Deliver(m, IF v = "ok" THEN OkAns(1, row[m.key]) ELSE ErrAns(ErrCls(v)))
            /\ UNCHANGED <<cmode, stx>>
    /\ envf' = FaultEnv(v)
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* tokio-postgres connection.rs:213-219: once the Client is dropped and no
\* answer is outstanding, the connection sends Terminate and closes. Until
\* then a discarded connection stays open (#17, D-7).
ConnTerminate(c) ==
    /\ cdisc[c] /\ cq[c] = <<>> /\ cmode[c] \in {"answering", "silent"}
    /\ cmode' = [cmode EXCEPT ![c] = "closed"]
    /\ stx' = [stx EXCEPT ![c] = NoTx]
    /\ UNCHANGED <<clock, slotVars, cq, cdisc, rowVars, actorVars, ghostVars>>

\* Fault: the server, a proxy or the path stops answering on c; TCP stays up
\* (keepalives answered): #8's and the black-hole tests' trigger.
ConnGoesSilent(c) ==
    /\ cmode[c] = "answering"
    /\ cmode' = [cmode EXCEPT ![c] = "silent"]
    /\ envf' = Stuck
    /\ UNCHANGED <<clock, slotVars, cq, stx, cdisc, rowVars, actorVars, fout, fcomm, gh>>

\* Fault: a silent connection answers again: everything queued is processed
\* late, including on a discarded connection.
ConnResumes(c) ==
    /\ cmode[c] = "silent"
    /\ cmode' = [cmode EXCEPT ![c] = "answering"]
    /\ UNCHANGED <<clock, slotVars, cq, stx, cdisc, rowVars, actorVars, ghostVars>>

\* Fault: the connection is lost (closed by the server or the network). On
\* an idle connection this is routine (DSQL ends connections after an hour)
\* and does not count against the premise.
ConnLost(c) ==
    /\ cmode[c] \in {"answering", "silent"}
    /\ CloseNow(c)
    /\ envf' = IF cq[c] = <<>> /\ \A a \in Actor : rq[a].conn # c THEN envf ELSE Other
    /\ UNCHANGED <<clock, slotVars, cdisc, rowVars, hd, rq, fd, fout, fcomm, gh>>

\* Environment: another client takes the lock over, which it may do only
\* after the row's version has been unchanged for a lease (spec 3.1 step 3);
\* under A1-A3 every lease of this client on k has run out by then (P1).
TakeOver(k) ==
    /\ row[k].owner = "me"
    /\ rowAge[k] >= LEASE
    /\ row' = [row EXCEPT ![k] = [ver |-> @.ver + 1, owner |-> "other", fence |-> @.fence + 1,
                                  rel |-> FALSE, wr |-> "other"]]
    /\ rowAge' = [rowAge EXCEPT ![k] = 0]
    /\ stx' = MarkDirty(k, NoConn, stx)
    /\ envf' = Other
    /\ UNCHANGED <<clock, slotVars, cmode, cq, cdisc, actorVars, fout, fcomm, gh>>

-----------------------------------------------------------------------------
(* DsqlStore::fenced (dsql.rs:417-423, 463-524) on the slot                 *)
(* (with_conn_limit(Some(fenced_wait), Some(fenced_timeout), f)).           *)
-----------------------------------------------------------------------------
\* dsql.rs:472-478; conn_slot.rs:179-185: a new call; it waits for the mutex
\* under fenced_wait.
FencedStart(a) ==
    /\ rq[a].pc = "idle"
    /\ fd[a].n < MaxFencedCalls
    /\ fd' = [fd EXCEPT ![a] = [n |-> @.n + 1, committing |-> FALSE, age |-> 0]]
    /\ rq' = [rq EXCEPT ![a] = [pc |-> "wait", conn |-> NoConn, tmr |-> FW]]
    /\ MxSet(MEnqueue(mx, a), FALSE)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, ans, ghostVars>>

\* conn_slot.rs:182-184: fenced_wait ran out before the mutex: Transient ->
\* Retry (dsql.rs:505); nothing was sent.
FencedWaitTimeout(a) ==
    /\ rq[a].pc = "wait" /\ rq[a].tmr = 0
    /\ fout' = [fout EXCEPT ![a][fd[a].n] = "Retry"]
    /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
    /\ MxSet(MLeave(mx, a), mx.h = a)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, ans, fd, fcomm, gh, envf>>

\* f returned (conn_slot.rs:234-235): the connection stays; outcome mapped
\* (dsql.rs:503-523); the mutex guard drops.
FencedComplete(a, outcome, q1) ==
    /\ fout' = [fout EXCEPT ![a][fd[a].n] = outcome]
    /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
    /\ ans' = [ans EXCEPT ![a] = NoAns]
    /\ cq' = q1
    /\ MxSet(MRelease(mx), TRUE)

\* dsql.rs:479 `c.transaction().await?` (BEGIN).
FencedBeginAnswered(a) ==
    /\ rq[a].pc = "begin" /\ ans[a] # NoAns
    /\ IF ans[a].res = "ok"
       THEN \* dsql.rs:482-488: the lock-row UPDATE.
            /\ SendNext(a, FMsg("LOCK", a), "lock")
            /\ UNCHANGED <<mx, mtxAge, fout>>
       ELSE \* `?` -> Err(BeforeCommit); RollbackIfNotDone queues ROLLBACK.
            FencedComplete(a, BeforeCommitOutcome(ans[a].cls), WithRollback(cq, a))
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowVars, hd, fd, fcomm, gh, envf>>

\* dsql.rs:488-496.
FencedLockRowAnswered(a) ==
    /\ rq[a].pc = "lock" /\ ans[a] # NoAns
    /\ CASE ans[a].res = "ok" /\ ans[a].rows = 1 ->
              IF NStmts > 0
              THEN \* dsql.rs:493-495: the caller's statement.
                   /\ SendNext(a, FMsg("STMT", a), "stmt")
                   /\ UNCHANGED <<fd, mx, mtxAge, fout>>
              ELSE \* dsql.rs:496-497: committing, then COMMIT in one poll.
                   /\ fd' = [fd EXCEPT ![a].committing = TRUE]
                   /\ SendNext(a, FMsg("COMMIT", a), "commit")
                   /\ UNCHANGED <<mx, mtxAge, fout>>
         [] ans[a].res = "ok" ->
              \* dsql.rs:488-489: 0 rows -> tx.rollback().await? (done = true).
              /\ SendNext(a, FMsg("ROLLBACK", a), "rb")
              /\ UNCHANGED <<fd, mx, mtxAge, fout>>
         [] OTHER ->
              \* `?` -> Err(BeforeCommit); Transaction::drop queues ROLLBACK.
              /\ FencedComplete(a, BeforeCommitOutcome(ans[a].cls), WithRollback(cq, a))
              /\ UNCHANGED fd
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowVars, hd, fcomm, gh, envf>>

\* dsql.rs:489-490: Ok(false) -> Rejected; an error -> classify (D-10).
FencedRollbackAnswered(a) ==
    /\ rq[a].pc = "rb" /\ ans[a] # NoAns
    /\ FencedComplete(a, IF ans[a].res = "ok" THEN "Rejected"
                         ELSE BeforeCommitOutcome(ans[a].cls), cq)
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowVars, hd, fd, fcomm, gh, envf>>

\* dsql.rs:494-497.
FencedStatementAnswered(a) ==
    /\ rq[a].pc = "stmt" /\ ans[a] # NoAns
    /\ IF ans[a].res = "ok"
       THEN /\ fd' = [fd EXCEPT ![a].committing = TRUE]
            /\ SendNext(a, FMsg("COMMIT", a), "commit")
            /\ UNCHANGED <<mx, mtxAge, fout>>
       ELSE /\ FencedComplete(a, BeforeCommitOutcome(ans[a].cls), WithRollback(cq, a))
            /\ UNCHANGED fd
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowVars, hd, fcomm, gh, envf>>

\* dsql.rs:497-498, 515, 522: Applied, or commit_failure.
FencedCommitAnswered(a) ==
    /\ rq[a].pc = "commit" /\ ans[a] # NoAns
    /\ FencedComplete(a, IF ans[a].res = "ok" THEN "Applied" ELSE CommitFailure(ans[a].cls), cq)
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowVars, hd, fd, fcomm, gh, envf>>

\* f is dropped inside the transaction (fenced_timeout or the caller):
\* RollbackIfNotDone / Transaction::drop queue ROLLBACK unless tx.done
\* (rollback or commit sent, transaction.rs:54-75); then Discard empties the
\* slot (conn_slot.rs:88-94, 228-231). The connection lingers while its
\* queue is unanswered (#17).
FencedAbandonInF(a, outcome) ==
    LET c == rq[a].conn
        q1 == [cq EXCEPT ![c] = Scrub(@, a)]
        q2 == IF rq[a].pc \in {"begin", "lock", "stmt"} THEN WithRollback(q1, a) ELSE q1
    IN
    /\ cq' = q2
    /\ slot' = [st |-> "Empty", conn |-> NoConn]
    /\ cdisc' = [cdisc EXCEPT ![c] = TRUE]
    /\ fout' = [fout EXCEPT ![a][fd[a].n] = outcome]
    /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
    /\ ans' = [ans EXCEPT ![a] = NoAns]
    /\ MxSet(MRelease(mx), TRUE)

\* conn_slot.rs:228-231 -> Ok(None); dsql.rs:506-514: Unknown if COMMIT was
\* sent (`committing`), else Retry.
FencedTimeout(a) ==
    /\ rq[a].pc \in FenPcs /\ rq[a].tmr = 0
    /\ FencedAbandonInF(a, IF fd[a].committing THEN "Unknown" ELSE "Retry")
    /\ UNCHANGED <<clock, ho, ct, cmode, stx, rowVars, hd, fd, fcomm, gh, envf>>

\* The application drops its `fenced` future at any await (a legal use,
\* guidance assumption). No outcome is reported ("dropped").
FencedCallerDrop(a) ==
    /\ rq[a].pc # "idle"
    /\ \/ /\ rq[a].pc = "wait"
          /\ fout' = [fout EXCEPT ![a][fd[a].n] = "dropped"]
          /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
          /\ MxSet(MLeave(mx, a), mx.h = a)
          /\ UNCHANGED <<slot, cq, cdisc, ans>>
       \/ /\ rq[a].pc = "conn"
          \* conn_slot.rs:196-198: the handle stays in the slot.
          /\ fout' = [fout EXCEPT ![a][fd[a].n] = "dropped"]
          /\ rq' = [rq EXCEPT ![a] = IdleReq("idle")]
          /\ MxSet(MRelease(mx), TRUE)
          /\ UNCHANGED <<slot, cq, cdisc, ans>>
       \/ /\ rq[a].pc \in FenPcs
          /\ FencedAbandonInF(a, "dropped")
    /\ envf' = Other
    /\ UNCHANGED <<clock, ho, ct, cmode, stx, rowVars, hd, fd, fcomm, gh>>

-----------------------------------------------------------------------------
(* The renewal task of a held lease (client.rs:1109-1240), its requests    *)
(* through Driver::perform (566-614) and DsqlStore::cas / read.             *)
-----------------------------------------------------------------------------
\* client.rs:1138-1151: the heartbeat timer fires in Holding (next_beat +=
\* period, or now + period if that is past); lock_core Renew (lib.rs:483-
\* 499): Renewing, with cur sent now (the lease will date from here).
HolderRenew(h) ==
    /\ rq[h].pc = "idle" /\ hd[h].cs = "Holding" /\ hd[h].st = "Held"
    /\ hd[h].beat <= 0
    /\ hd' = [hd EXCEPT ![h].beat = IF @ + HB <= 0 THEN HB ELSE @ + HB,
                        ![h].cs = "Renewing", ![h].ca = 0, ![h].op = "cas",
                        ![h].wap = FALSE, ![h].wcert = FALSE]
    /\ rq' = [rq EXCEPT ![h] = IdleReq("perform")]
    /\ UNCHANGED <<clock, mx, mtxAge, slot, ho, ct, connVars, rowVars, ans, fd, ghostVars>>

\* Driver::perform (client.rs:573 Read, 585-591 Cas): rpc_timeout starts and
\* DsqlStore::read / cas (dsql.rs:621-642) locks the slot (conn_slot.rs:181).
HolderPerform(h) ==
    /\ rq[h].pc = "perform"
    /\ rq' = [rq EXCEPT ![h] = [pc |-> "wait", conn |-> NoConn, tmr |-> RPC]]
    /\ MxSet(MEnqueue(mx, h), FALSE)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, ans, fd, ghostVars>>

\* dsql.rs:669-692: classify the write's answer; read back only after
\* NotApplied (dsql.rs:689-692); otherwise settle at once (693).
HolderCasWriteAnswered(h) ==
    /\ rq[h].pc = "casw" /\ ans[h] # NoAns
    /\ LET w == WriteAnswerOf(ans[h]) IN
       IF w.k = "notapplied"
       THEN /\ hd' = [hd EXCEPT ![h].wcert = w.cert]
            /\ SendNext(h, ReadMsg(h, h), "casr")
            /\ UNCHANGED <<mx, mtxAge, row, gh>>
       ELSE \* Applied -> Ok, Unknown -> Unknown, Fatal -> Fatal (lib.rs:988-991).
            /\ CasVerdict(h, CASE w.k = "applied" -> "Ok" [] w.k = "unknown" -> "Unknown"
                                [] w.k = "fatal" -> "Fatal",
                          NoRec, MRelease(mx), cq)
            /\ ans' = [ans EXCEPT ![h] = NoAns]
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowAge, fd, fout, fcomm, envf>>

\* dsql.rs:690, 693; store.rs:140-170; lib.rs:992-1009.
HolderCasRereadAnswered(h) ==
    /\ rq[h].pc = "casr" /\ ans[h] # NoAns
    /\ LET rb == ReadBackOf(ans[h])
           verdict == CasOutcomeNotApplied(hd[h].ver, hd[h].wcert, rb)
       IN CasVerdict(h, verdict, rb.rec, MRelease(mx), cq)
    /\ ans' = [ans EXCEPT ![h] = NoAns]
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowAge, fd, fout, fcomm, envf>>

\* client.rs:573-583 with dsql.rs:622-626, 339-345: ReadDone, Fatal ->
\* Error::Store, Transient -> backoff then ReadFailed.
HolderReadAnswered(h) ==
    /\ rq[h].pc = "read" /\ ans[h] # NoAns
    /\ CASE ans[h].res = "ok" -> OnReadDone(h, ans[h].rec, MRelease(mx), cq)
         [] ans[h].cls = "fatal" -> EndNext(h, "Failed", MRelease(mx), TRUE, cq)
         [] OTHER -> \E b \in BackoffSet(h) : BackoffNext(h, b, MRelease(mx), TRUE)
    /\ ans' = [ans EXCEPT ![h] = NoAns]
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowAge, fd, ghostVars>>

\* client.rs:573, 591: rpc_timeout drops the store call wherever it is: in
\* the mutex queue (nothing sent), on the connect handle (the connect goes
\* on), or in f (Discard). A cas is then CasUnknown (601-604), a read
\* ReadFailed after a backoff (579-582).
HolderRpcTimeout(h) ==
    /\ rq[h].pc \in {"wait", "conn", "casw", "casr", "read"} /\ rq[h].tmr = 0
    /\ LET inF == rq[h].pc \in InFPcs
           c == rq[h].conn
           m0 == IF rq[h].pc = "wait" THEN MLeave(mx, h) ELSE MRelease(mx)
           rel == rq[h].pc # "wait" \/ mx.h = h
           q0 == IF inF THEN [cq EXCEPT ![c] = Scrub(@, h)] ELSE cq
       IN
       /\ slot' = IF inF THEN [st |-> "Empty", conn |-> NoConn] ELSE slot
       /\ cdisc' = IF inF THEN [cdisc EXCEPT ![c] = TRUE] ELSE cdisc
       /\ IF hd[h].op = "cas"
          THEN /\ OnCasUnknown(h, m0, rel, q0)
               /\ UNCHANGED gh
          ELSE /\ \E b \in BackoffSet(h) :
                    /\ hd' = hd
                    /\ rq' = [rq EXCEPT ![h] = [pc |-> "backoff", conn |-> NoConn, tmr |-> b]]
                    /\ MxSet(m0, rel)
               /\ row' = row
               /\ cq' = q0
               /\ UNCHANGED gh
    /\ ans' = [ans EXCEPT ![h] = NoAns]
    /\ UNCHANGED <<clock, ho, ct, cmode, stx, rowAge, fd, fout, fcomm, envf>>

\* client.rs:562-563, 582: the backoff ends; ReadFailed reaches the core.
HolderBackoffDone(h) ==
    /\ rq[h].pc = "backoff" /\ rq[h].tmr = 0
    /\ OnReadFailed(h, mx, cq)
    /\ UNCHANGED <<clock, slot, ho, ct, cmode, stx, cdisc, rowAge, ans, fd, ghostVars>>

-----------------------------------------------------------------------------
(* Readers: LockClient::read (client.rs:849-859), Store::read on the        *)
(* DsqlStore directly (dsql.rs:621-626; D-5), or a client read retried     *)
(* forever (the liveness workload).                                         *)
-----------------------------------------------------------------------------
ReaderBegin(r) ==
    /\ rq' = [rq EXCEPT ![r] = [pc |-> "wait", conn |-> NoConn,
                                tmr |-> IF RKind[r] = "direct" THEN NoTimer ELSE RPC]]
    /\ MxSet(MEnqueue(mx, r), FALSE)

ReaderStart(r) ==
    /\ RKind[r] \in {"client", "direct"} /\ rq[r].pc = "idle"
    /\ ReaderBegin(r)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, ans, fd, ghostVars>>

ReaderWake(r) ==
    /\ RKind[r] = "poll" /\ rq[r].pc = "sleep" /\ rq[r].tmr = 0
    /\ ReaderBegin(r)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, ans, fd, ghostVars>>

ReaderDone(r) ==
    rq' = [rq EXCEPT ![r] = IF RKind[r] = "poll"
                            THEN [pc |-> "sleep", conn |-> NoConn, tmr |-> POLL_SLEEP]
                            ELSE IdleReq("idle")]

ReaderReadAnswered(r) ==
    /\ rq[r].pc = "read" /\ ans[r] # NoAns
    /\ ReaderDone(r)
    /\ ans' = [ans EXCEPT ![r] = NoAns]
    /\ MxSet(MRelease(mx), TRUE)
    /\ UNCHANGED <<clock, slot, ho, ct, connVars, rowVars, hd, fd, ghostVars>>

\* client.rs:851-857: rpc_timeout drops the read (Discard if inside f).
ReaderRpcTimeout(r) ==
    /\ RKind[r] # "direct"
    /\ rq[r].pc \in {"wait", "conn", "read"} /\ rq[r].tmr = 0
    /\ LET inF == rq[r].pc = "read"
           c == rq[r].conn
       IN
       /\ slot' = IF inF THEN [st |-> "Empty", conn |-> NoConn] ELSE slot
       /\ cdisc' = IF inF THEN [cdisc EXCEPT ![c] = TRUE] ELSE cdisc
       /\ cq' = IF inF THEN [cq EXCEPT ![c] = Scrub(@, r)] ELSE cq
       /\ MxSet(IF rq[r].pc = "wait" THEN MLeave(mx, r) ELSE MRelease(mx),
                rq[r].pc # "wait" \/ mx.h = r)
    /\ ReaderDone(r)
    /\ ans' = [ans EXCEPT ![r] = NoAns]
    /\ UNCHANGED <<clock, ho, ct, cmode, stx, rowVars, hd, fd, ghostVars>>

-----------------------------------------------------------------------------
(* Time                                                                     *)
-----------------------------------------------------------------------------
\* Every action that takes no time and must happen before time moves on.
Urgent ==
    \/ \E a \in Actor :
          \/ SlotCheckHeldOff(a) \/ SlotCheckSpawn(a) \/ SlotCheckConnecting(a)
          \/ SlotCheckReady(a) \/ ConnectHandleOk(a) \/ ConnectHandleErr(a)
    \/ \E a \in FActors :
          \/ FencedWaitTimeout(a) \/ FencedBeginAnswered(a) \/ FencedLockRowAnswered(a)
          \/ FencedRollbackAnswered(a) \/ FencedStatementAnswered(a)
          \/ FencedCommitAnswered(a) \/ FencedTimeout(a)
    \/ \E h \in Holders :
          \/ HolderRenew(h) \/ HolderPerform(h) \/ HolderCasWriteAnswered(h)
          \/ HolderCasRereadAnswered(h) \/ HolderReadAnswered(h) \/ HolderRpcTimeout(h)
          \/ HolderBackoffDone(h)
    \/ \E r \in RActors :
          \/ ReaderWake(r) \/ ReaderReadAnswered(r) \/ ReaderRpcTimeout(r)
    \/ \E c \in Conns :
          \/ ServerBegin(c, "ok") \/ ServerLockRow(c, "ok") \/ ServerStatement(c, "ok")
          \/ ServerCommit(c, "ok") \/ ServerRollback(c, "ok") \/ ServerCasWrite(c, "ok")
          \/ ServerRead(c, "ok") \/ ConnTerminate(c)
    \/ ConnectToken \/ ConnectTcpOk \/ ConnectTcpRefused \/ ConnectTcpTimeout
    \/ ConnectStartupOk \/ ConnectTimeout

\* One tick passes: countdowns run down, ages grow (saturating). The
\* trace spec uses TickBody directly (urgency is a modelling assumption,
\* not something a trace can show).
TickBody ==
    /\ clock' = IF clock < MaxClock THEN clock + 1 ELSE clock
    /\ rq' = [a \in Actor |-> [rq[a] EXCEPT !.tmr = IF @ > 0 THEN @ - 1 ELSE @]]
    /\ hd' = [h \in Holders |->
                IF hd[h].st # "Held" THEN hd[h]
                ELSE [hd[h] EXCEPT !.beat = IF @ > -HB THEN @ - 1 ELSE @,
                                   !.la = Min(@ + 1, HOLD + 1),
                                   !.ca = IF hd[h].cs \in {"Renewing", "RenewResolving"}
                                          THEN Min(@ + 1, HOLD + 1) ELSE @,
                                   !.pa = IF hd[h].pend THEN Min(@ + 1, HOLD + 1) ELSE @]]
    /\ rowAge' = [k \in Keys |-> Min(rowAge[k] + 1, LEASE)]
    /\ ct' = IF Running(ct.stage)
             THEN [ct EXCEPT !.outer = IF ct.stage = "creds" THEN @ ELSE Dec(@),
                             !.tcp = IF ct.stage = "tcp" THEN Dec(@) ELSE @,
                             !.age = Min(@ + 1, CtAgeCap)]
             ELSE ct
    /\ ho' = [ho EXCEPT !.left = Dec(@)]
    /\ fd' = [a \in FActors |-> IF rq[a].pc # "idle"
                               THEN [fd[a] EXCEPT !.age = Min(@ + 1, FAgeCap)] ELSE fd[a]]
    /\ mtxAge' = IF mx.h # NoActor THEN Min(mtxAge + 1, MtxAgeCap) ELSE mtxAge
    /\ UNCHANGED <<mx, slot, connVars, row, ans, ghostVars>>

Tick == ~ENABLED Urgent /\ TickBody

-----------------------------------------------------------------------------
Init ==
    /\ clock = 0
    /\ mx = [h |-> NoActor, q |-> <<>>]
    /\ mtxAge = 0
    /\ slot = IF InitConnected THEN [st |-> "Ready", conn |-> C0]
              ELSE [st |-> "Empty", conn |-> NoConn]
    /\ ho = [left |-> 0, err |-> "none", fails |-> 0]
    /\ ct = NoCt
    /\ cmode = [c \in Conns |-> IF InitConnected /\ c = C0 THEN "answering" ELSE "free"]
    /\ cq = [c \in Conns |-> <<>>]
    /\ stx = [c \in Conns |-> NoTx]
    /\ cdisc = [c \in Conns |-> FALSE]
    /\ row = [k \in Keys |-> [ver |-> 1, owner |-> "me", fence |-> GFence, rel |-> FALSE,
                              wr |-> "stale"]]
    /\ rowAge = [k \in Keys |-> 0]
    \* The lease was just acquired (lease_start = now); the first heartbeat
    \* is a period away (client.rs:1122-1129).
    /\ hd = [h \in Holders |-> [cs |-> "Holding", st |-> "Held", ver |-> 1, la |-> 0, ca |-> 0,
                                pend |-> FALSE, pa |-> 0, beat |-> HB, op |-> "none",
                                wcert |-> FALSE, wap |-> FALSE]]
    /\ rq = [a \in Actor |-> IF a \in RActors /\ RKind[a] = "poll"
                             THEN [pc |-> "sleep", conn |-> NoConn, tmr |-> 0]
                             ELSE IdleReq("idle")]
    /\ ans = [a \in Actor |-> NoAns]
    /\ fd = [a \in FActors |-> [n |-> 0, committing |-> FALSE, age |-> 0]]
    /\ fout = [a \in FActors |-> [n \in 1..MaxFencedCalls |-> "none"]]
    /\ fcomm = [a \in FActors |-> [n \in 1..MaxFencedCalls |-> FALSE]]
    /\ gh = [p3 |-> FALSE, occ |-> FALSE, cas |-> FALSE, everOk |-> FALSE]
    /\ envf = [stuck |-> 0, other |-> 0]

\* Environment and application actions that may happen at any time.
Spontaneous ==
    \/ \E a \in FActors : FencedStart(a) \/ FencedCallerDrop(a)
    \/ \E r \in RActors : ReaderStart(r)
    \/ \E c \in Conns : ConnGoesSilent(c) \/ ConnResumes(c) \/ ConnLost(c)
    \/ \E c \in Conns, v \in WriteVariants \ {"ok"} :
          \/ ServerBegin(c, v) \/ ServerLockRow(c, v) \/ ServerStatement(c, v)
          \/ ServerCommit(c, v) \/ ServerRollback(c, v) \/ ServerCasWrite(c, v)
          \/ ServerRead(c, v)
    \/ \E k \in Keys : TakeOver(k)
    \/ ConnectTokenStall \/ ConnectTokenResume \/ ConnectTokenFail
    \/ ConnectStartupStall \/ \E e \in {"transient", "fatal"} : ConnectStartupRefused(e)

Next == Tick \/ Urgent \/ Spontaneous

Spec == Init /\ [][Next]_vars

\* For base.cfg, which runs Spec directly (faults unbounded): a cfg cannot
\* write functions, and only a time bound keeps a run finite. MC.tla has its
\* own helpers and counter-bounded faults.
BaseFKey == [a \in FActors |-> CHOOSE k \in Keys : TRUE]
BaseRKey == [r \in RActors |-> CHOOSE k \in Keys : TRUE]
BaseRKind == [r \in RActors |-> "client"]
BaseAddrMode == [i \in 1..NAddr |-> "ok"]
BaseConstraint == clock < MaxClock

-----------------------------------------------------------------------------
(* Properties (modeling-brief §5 and cross-checks)                          *)
-----------------------------------------------------------------------------
InF(a) == rq[a].pc \in InFPcs

\* One request on the connection at a time; a discarded connection is never
\* handed out or used again (README "What is tested", Shuttle slot test).
SlotExclusive ==
    /\ \A a \in Actor : InF(a) => /\ mx.h = a
                                  /\ slot.st = "Ready" /\ rq[a].conn = slot.conn
                                  /\ ~cdisc[rq[a].conn]
    /\ slot.st = "Ready" => ~cdisc[slot.conn]

\* At most one connect task; it exists exactly while the slot is Connecting.
SingleConnectInFlight == (ct.stage # "none") <=> (slot.st = "Connecting")

\* Spec 1.4: Retry, Rejected and Fatal promise "not applied", now and later
\* (late processing on a discarded connection included).
RetryRejectedFatalNeverCommit ==
    \A a \in FActors, n \in 1..MaxFencedCalls :
        fout[a][n] \in {"Retry", "Rejected", "Fatal"} => ~fcomm[a][n]

\* Spec 1.4: Applied promises "applied".
AppliedImpliesCommitted ==
    \A a \in FActors, n \in 1..MaxFencedCalls : fout[a][n] = "Applied" => fcomm[a][n]

\* Spec 1.4's cas rows (Ok applied; Fatal not applied; Conflict(r): the
\* condition fails on r, and r is the write or later if it was applied),
\* checked when each verdict is reported.
CasDefiniteOutcomesTrue == ~gh.cas

\* A6 / P3: a fenced transaction commits only if no lock-row write committed
\* after its snapshot ...
NoCommitAfterNewerLockWrite == ~gh.occ
\* ... and only while the lock row names its session.
FencedCommitUnderGuard == ~gh.p3

\* "bounded by the 10 s connect timeout" (conn_slot.rs:199; dsql.rs:300-301).
ConnectAttemptBounded == Running(ct.stage) => ct.age <= CT_OUTER

\* dsql.rs:385-408: fenced_wait, then a reconnect of at most the connect
\* limit, then fenced_timeout.
FencedBounded ==
    \A a \in FActors : rq[a].pc # "idle" => fd[a].age <= FW + CT_OUTER + FT

\* Every holder of the slot gives it back within its documented bound:
\* rpc_timeout for driver requests and for Store::read/cas (the await-audit
\* note at conn_slot.rs:180 says only the driver calls them); the connect
\* limit plus fenced_timeout for fenced.
SlotBound(a) == IF a \in FActors THEN CT_OUTER + FT ELSE RPC
NoUnboundedWaitOnSlot == mx.h # NoActor => mtxAge <= SlotBound(mx.h)

\* With at most one stuck connection or connect attempt and nothing else
\* failing, while fresh connections are answered, no lease ends.
StoreAnswers == envf.stuck <= 1 /\ envf.other = 0
LeaseSurvivesWhileStoreAnswers == StoreAnswers => \A h \in Holders : hd[h].st = "Held"

\* Cross-checks of what the outcomes feed into the core: a lease this client
\* judges valid is named in the row (P1 under the takeover rule), and Lost
\* means another client took the lock (P5).
ValidLeaseNamesMe ==
    \A h \in Holders : (hd[h].st = "Held" /\ hd[h].la <= HOLD) => RowNamesSession(h)
LostMeansTakenOver == \A h \in Holders : hd[h].st = "Lost" => ~RowNamesSession(h)

\* Structural.
MutexWellFormed ==
    /\ mx.h = NoActor => mx.q = <<>>
    /\ mx.h \notin Range(mx.q)
    /\ Len(mx.q) = Cardinality(Range(mx.q))
    /\ \A a \in Range(mx.q) : rq[a].pc = "wait"
    /\ \A a \in Actor : rq[a].pc = "wait" => (mx.h = a \/ a \in Range(mx.q))
    /\ mx.h # NoActor => rq[mx.h].pc \in {"wait", "conn"} \cup InFPcs
AtMostOneAwaitedPerConn == \A c \in Conns : Cardinality(AwaitingOn(c)) <= 1
HoldOffOnlyAfterFailure == ho.left > 0 => ho.err # "none"
ConnPoolSuffices ==
    (ct.stage = "tls" /\ ~ct.tlsStuck /\ ct.outer > 0) => \E c \in Conns : FreeConn(c)
DiscardedNotInSlot == slot.st = "Ready" => ~cdisc[slot.conn]

\* Liveness (ReachableAddressUsed): with credentials resolving and some
\* resolved address accepting, a connect eventually succeeds.
ReachableAddressUsed == (\E i \in 1..NAddr : AddrMode[i] = "ok") => <>(gh.everOk)
=============================================================================
