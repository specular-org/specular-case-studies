-------------------------------- MODULE base --------------------------------
(***************************************************************************)
(* lease-client (marcbrooker/lease-client @ 8cdb94a0): the async driver,   *)
(* the Lease API, the holder task, the store adapters and the DSQL         *)
(* connection slot, around the sans-IO core transcribed in LockCore.tla.   *)
(*                                                                         *)
(* Category A system (clients talk only through conditional writes on a    *)
(* shared store).  The parts of Scenarios 1 and 2 that live inside one     *)
(* client (task teardown, channels, the slot mutex) are modeled in the     *)
(* Category B style: one action per primitive step, cancellation as an     *)
(* action.                                                                 *)
(*                                                                         *)
(* Source abbreviations used in the annotations:                           *)
(*   client.rs    crates/lock-client/src/client.rs                         *)
(*   conn_slot.rs crates/lock-client/src/conn_slot.rs                      *)
(*   dsql.rs      crates/lock-client/src/dsql.rs                           *)
(*   dynamodb.rs  crates/lock-client/src/dynamodb.rs                       *)
(*   store.rs     crates/lock-client/src/store.rs                          *)
(*   core:        crates/lock-core/src/lib.rs (see LockCore.tla)           *)
(*   tokio:       tokio-1.54.1/src/...                                     *)
(*                                                                         *)
(* Time.  One global discrete clock `now` (clock rate error 0; the hold    *)
(* window Hold < Lease carries the allowance, as in the project's Veil     *)
(* model).  A process that the code assumes is "always polled" (a spawned  *)
(* holder task, the connect task, the acquire future of a client in        *)
(* PromptClients, a thread in PromptThreads) must take a step that is      *)
(* ready before time advances, and a timer of such a process fires no      *)
(* later than TimerLate ticks after it is due.  A store request is         *)
(* answered in the instant it is sent unless a fault delays it.  Caller    *)
(* owned futures outside PromptClients / PromptThreads may be left         *)
(* unpolled for any time (starvation), but only at an await: a poll that   *)
(* is under way ends before time moves (DrvMidPoll, ThrMidPoll), and a     *)
(* poll of a store request made after its rpc_timeout has certainly fired  *)
(* ends in Elapsed if it leaves the request pending (LatePoll).            *)
(*                                                                         *)
(* Not modeled (brief 3.2): millisecond rounding and clock slew, retry     *)
(* jitter and the token bucket (the backoff is RetryBackoff, capped as at  *)
(* client.rs:546-551), the codec, LeaseMismatch (A2 holds), SQL text and   *)
(* TLS, LockClient::read (it uses the store exactly as a driver read).     *)
(***************************************************************************)
EXTENDS LockCore, Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Client,         \* LockClients; a client's owner id is the client itself
    Key,            \* lock keys
    Thread,         \* caller threads using Lease handles and fenced writes
    NoThread,       \* the thread field of a driver request's slot id
    Backend,        \* "mem" (store.rs MemStore) | "ddb" (dynamodb.rs) | "dsql" (dsql.rs)
    HbPeriod,       \* Config::heartbeat_period
    RpcTimeout,     \* Config::rpc_timeout
    RetryBackoff,   \* Config::retry_backoff
    FencedWait,     \* DsqlStore fenced_wait (dsql.rs:280): bound on the mutex wait only
    ConnectTime,    \* how long a healthy DSQL connect takes
    HoldOff,        \* Reconnect hold-off after a failed connect (conn_slot.rs:59-67)
    AcquireWaits,   \* the `wait` values callers pass to acquire
    MaxSdkAttempts, \* AWS SDK attempts inside one send() (default 3)
    MaxTime,        \* time horizon of the model
    TimerLate,      \* how late a due timer of a prompt process may fire
    PromptClients,  \* clients whose acquire futures are polled promptly
    PromptThreads   \* threads whose futures are polled promptly

Max(a, b) == IF a >= b THEN a ELSE b
Min(a, b) == IF a <= b THEN a ELSE b
Monus(a, b) == IF a >= b THEN a - b ELSE 0        \* saturating_sub

ASSUME BackendOK == Backend \in {"mem", "ddb", "dsql"}

\* Config::core (client.rs:131-203) with clock rate error 0.
ASSUME ConfigOK ==
    /\ RpcTimeout \in Nat /\ RpcTimeout >= 1                 \* client.rs:138-143
    /\ HbPeriod \in Nat /\ HbPeriod >= 1                     \* client.rs:145-150
    /\ RetryBackoff \in Nat /\ RetryBackoff >= 1             \* client.rs:153-158
    /\ Max(HbPeriod, RpcTimeout) + RpcTimeout < Hold         \* client.rs:177-189, core:879-893
    /\ Poll = HbPeriod                                       \* core:860 (config)

ASSUME EnvOK ==
    /\ FencedWait \in Nat /\ ConnectTime \in Nat /\ HoldOff \in Nat
    /\ MaxTime \in Nat /\ TimerLate \in Nat /\ MaxSdkAttempts \in Nat
    /\ AcquireWaits \subseteq Nat
    /\ PromptClients \subseteq Client /\ PromptThreads \subseteq Thread

VARIABLES
    \* environment
    now,        \* the clock
    rec,        \* [Key -> Record]: the store, one linearizable record per key
    orphans,    \* conditional writes whose caller stopped waiting; they may still land
    txn,        \* [Key -> SUBSET Thread]: DynamoDB transactions prepared on the lock item
    \* driver (client.rs:476-644) and LockClient (client.rs:668-838)
    nseq,       \* [Sess -> Nat]: nonces drawn by a client for a key (A9: never reused)
    active,     \* [Client -> SUBSET Key]: the Active set (client.rs:648)
    crashed,    \* clients that crashed
    core,       \* [Sess -> core State]: the `s` of Driver::drive / holder_task
    drv,        \* [Sess -> record]: where the acquire future or the holder task is
    req,        \* [Sess -> record]: the driver's store request in flight
    \* Lease <-> holder task (client.rs:854-938)
    mirror,     \* [Sess -> core State]: Shared.state
    watch,      \* [Sess -> record]: the status watch channel
    chan,       \* [Sess -> record]: the release mpsc(1) and its oneshot reply
    terminal,   \* [Sess -> string]: Shared.terminal
    \* callers
    thr,        \* [Thread -> record]: a caller thread inside a Lease call or fenced
    \* DSQL connection slot (conn_slot.rs)
    slot,       \* [Client -> record]
    \* history (model-only)
    gs,         \* [Sess -> record]: per-session history
    maxHanded,  \* [Key -> Nat]: largest fence handed to a caller as a Lease
    takeover,   \* [Key -> record]: P9 measurement
    flags       \* contract violations observed by an action

vars == <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req,
          mirror, watch, chan, terminal, thr, slot, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* Sessions, records, defaults

Sess == Client \X Key
CliOf(s) == s[1]
KeyOf(s) == s[2]

\* The acquire future or the holder task of a session.
\*   mode "acq":  pc in perform | backoff | sleep
\*   mode "hold": pc in spawned | outer | perform | backoff | the exit steps | done
NoDrv == [mode |-> "none", pc |-> "none", t0 |-> 0, until |-> 0, reply |-> FALSE,
          closed |-> FALSE, nextBeat |-> 0, result |-> "none"]

RunPcs  == {"spawned", "outer", "perform", "backoff", "sleep"}
ExitPcs == {"x_idle", "x_status", "x_terminal", "x_reply", "x_replydrop",
            "x_dropwatch", "x_rxclose", "x_rxdrain", "x_complete"}

\* One store request of the driver (Driver::perform, client.rs:557-605).
\*   stage: queue (DSQL: waiting for the slot mutex, or handed it while the
\*   future was parked there), enter (DSQL: the mutex was free when the
\*   request was issued, so the issuing poll is past `lock()` and goes on
\*   through with_conn), conn (DSQL: owns the mutex, awaits the connect),
\*   wire (sent, not processed), wire2 (DSQL cas: statement did not apply,
\*   re-read pending, dsql.rs:614), done (answer available), lost (processed,
\*   answer never arrives), fail (failed locally, nothing sent).
\*   conn_late / wire_late: the request reached conn / wire in a poll made
\*   after its rpc_timeout had certainly fired.  tokio's Timeout polls the
\*   request first and, finding it still pending, returns Elapsed in that
\*   same poll (tokio:time/timeout.rs:210-224), so the only step left for
\*   such a request is DrvPerformTimeout.  A wire_late request has handed
\*   the connection only its first message: tokio-postgres prepares a string
\*   statement (Parse, one round trip) before it executes it
\*   (tokio-postgres:to_statement.rs:17-22, prepare.rs:61-73; dsql.rs:315,
\*   590, 598), and the future is dropped before the second step.  Nothing
\*   is executed, so it leaves no write in flight; the connection is
\*   discarded all the same (conn_slot.rs:83-94).
\*   applied / rejected / sent are history: what the store really did.
NoReq == [kind |-> "none", expect |-> 0, new |-> NoRec, stage |-> "idle", res |-> "none",
          resRec |-> NoRec, slow |-> FALSE, attempts |-> 0, applied |-> FALSE,
          rejected |-> FALSE, sent |-> FALSE]

NewReq(cm) ==
    [kind |-> IF cm.type = "Read" THEN "read" ELSE "cas",
     expect |-> cm.expect, new |-> cm.new,
     stage |-> IF Backend = "dsql" THEN "queue" ELSE "wire",
     res |-> "none", resRec |-> NoRec, slow |-> FALSE, attempts |-> 1,
     applied |-> FALSE, rejected |-> FALSE, sent |-> Backend # "dsql"]

\* The await a request future stands at, whatever the poll that took it there.
StageBase(st) ==
    CASE st = "enter" -> "queue"
      [] st = "conn_late" -> "conn"
      [] st = "wire_late" -> "wire"
      [] OTHER -> st

\* watch::channel(LeaseStatus::Held) (client.rs:920); `seen` is the Lease's
\* receiver version (borrow_and_update / changed).
FreshWatch == [val |-> "Held", ver |-> 0, closed |-> FALSE, seen |-> 0]

\* mpsc::channel(1) (client.rs:919) plus the oneshot of the one release call.
\*   st: empty | reserved (permit taken, tokio:sync/mpsc/bounded.rs:816-824)
\*       | queued | stuck (pushed after the receiver's single drain)
\*   reply: none | pending | Ok | NotReleased | Store | Internal | dropped
FreshChan == [st |-> "empty", rxClosed |-> FALSE, drained |-> FALSE, reply |-> "none"]

IdleThr == [op |-> "idle", ss |-> {}, pc |-> "none", snap |-> "none", h0 |-> "none",
            g |-> 0, t0 |-> 0, snapv |-> 0, stalled |-> FALSE, applied |-> FALSE,
            n |-> 0, out |-> "none"]

\* The session a busy thread works on (thr[t].ss is empty or a singleton).
TS(t) == CHOOSE s \in thr[t].ss : TRUE

FreshGs == [first |-> "none",       \* first status other than Held a caller read
            ownFault |-> FALSE,     \* a fault was injected into this session's own requests
            hardFault |-> FALSE,    \* ... other than a delay, or a request went unanswered
            hasFail |-> FALSE, lastFail |-> 0,   \* last request that failed in any way
            \* last request that timed out, failed before it was sent, or got a
            \* transient error (the store gave no definite answer)
            hasNoAns |-> FALSE, lastNoAns |-> 0,
            hasBeat |-> FALSE, lastBeat |-> 0,   \* last heartbeat sent
            beatOverdue |-> FALSE,  \* ... and it went out overdue (the task was busy)
            relSent |-> FALSE]      \* the release write reached the wire

----------------------------------------------------------------------------
\* The DSQL connection slot (conn_slot.rs:74-215).  A tokio Mutex is FIFO:
\* unlock hands the permit to the first waiter, which proceeds only when its
\* own future is polled.

DrvId(s)    == [kind |-> "drv", k |-> KeyOf(s), t |-> NoThread]
FenId(t, s) == [kind |-> "fen", k |-> KeyOf(s), t |-> t]

\* st: Empty | Connecting | Ready (conn_slot.rs:74-80)
\* conn: the connect task: none | running | stalled | ok | err
FreshSlot == [st |-> "Empty", conn |-> "none", ct0 |-> 0, closed |-> FALSE,
              owner |-> {}, queue |-> <<>>, notBefore |-> 0]

SlotLock(sl, id) ==                                   \* conn_slot.rs:165-171
    IF sl.owner = {} THEN [sl EXCEPT !.owner = {id}]
    ELSE [sl EXCEPT !.queue = Append(@, id)]

SlotUnlock(sl) ==                                     \* MutexGuard drop
    IF sl.queue = <<>> THEN [sl EXCEPT !.owner = {}]
    ELSE [sl EXCEPT !.owner = {Head(sl.queue)}, !.queue = Tail(sl.queue)]

SlotLeave(sl, id) ==                                  \* a waiter (or a granted owner) is dropped
    IF id \in sl.owner THEN SlotUnlock(sl)
    ELSE [sl EXCEPT !.queue = SelectSeq(@, LAMBDA x : x # id)]

\* Discard::drop with done = false (conn_slot.rs:83-94), then the guard drops.
SlotDiscard(sl) ==
    [SlotUnlock(sl) EXCEPT !.st = "Empty", !.conn = "none", !.closed = FALSE]

\* with_conn once the mutex is held (conn_slot.rs:172-188).
SlotEnter(sl) ==
    LET s1 == IF sl.st = "Ready" /\ sl.closed                        \* :172-174
              THEN [sl EXCEPT !.st = "Empty", !.closed = FALSE] ELSE sl
    IN IF s1.st = "Empty"
       THEN IF now < s1.notBefore                                    \* :176-179 holding_off
            THEN [sl |-> SlotUnlock(s1), out |-> "holdoff"]
            ELSE [sl |-> [s1 EXCEPT !.st = "Connecting",             \* :180 spawn the connector
                                    !.conn = "running", !.ct0 = now],
                  out |-> "conn"]
       ELSE IF s1.st = "Connecting"
            THEN [sl |-> s1, out |-> "conn"]                         \* :182-187 await the handle
            ELSE [sl |-> s1, out |-> "wire"]                         \* :205-212 f(client)

\* with_conn once the connect handle is ready (conn_slot.rs:189-204).
SlotAfterConnect(sl) ==
    IF sl.conn = "ok"
    THEN [sl |-> [sl EXCEPT !.st = "Ready", !.conn = "none",          \* :190-193 succeeded()
                            !.notBefore = 0, !.closed = FALSE],
          out |-> "wire"]
    ELSE [sl |-> SlotUnlock([sl EXCEPT !.st = "Empty", !.conn = "none",   \* :194-198 failed()
                                       !.notBefore = now + HoldOff]),
          out |-> "connerr"]

\* A driver request future is dropped (rpc_timeout, cancel, abort): what
\* that does to the slot depends on the await it was dropped at.
SlotAfterDrop(sl, id, stage) ==
    LET st == StageBase(stage) IN
    IF Backend # "dsql" THEN sl
    ELSE CASE st = "queue" -> SlotLeave(sl, id)                      \* conn_slot.rs:167: nothing sent
           [] st = "conn"  -> SlotUnlock(sl)                         \* :183-186: Connecting stays
           [] st \in {"wire", "wire2", "done", "lost"} -> SlotDiscard(sl)      \* :88-93
           [] OTHER -> sl

\* The write a dropped request leaves in flight (client.rs:591, 776-781).
\* A write whose condition already fails can never land and is not kept.
\* (Not "wire_late": that request never got as far as executing.)
OrphanOf(s, r) ==
    IF r.kind = "cas" /\ r.stage = "wire" /\ ConditionHolds(r.expect, rec[KeyOf(s)])
    THEN {[k |-> KeyOf(s), expect |-> r.expect, new |-> r.new]}
    ELSE {}

\* History check on every write the store applies (P2: the store's fence
\* never decreases; versions strictly increase).
WriteFlags(k, new) ==
    IF new.fence < rec[k].fence \/ new.version <= rec[k].version
    THEN {"StoreFenceDecreased"} ELSE {}

\* P9 measurement restarts when the set of waiters or the record changes.
TouchTakeover(k) ==
    [takeover EXCEPT ![k] = IF @.armed THEN [@ EXCEPT !.at = now] ELSE @]

\* give_up_at (client.rs:633-644)
GiveUp(st) ==
    IF st.st \in {"Reading", "Waiting", "Writing", "Resolving"}
    THEN [has |-> TRUE, at |-> st.deadline]
    ELSE IF st.st \in {"Renewing", "RenewResolving"}
         THEN [has |-> TRUE, at |-> st.lease_start + Hold]
         ELSE [has |-> FALSE, at |-> 0]

\* Lease handles and their callers
LeaseLive(s) == drv[s].mode = "hold"                   \* a Lease object exists
Finished(s)  == drv[s].mode = "hold" /\ drv[s].pc = "done"   \* JoinHandle::is_finished
ThreadsOn(s, ops) == {t \in Thread : thr[t].ss = {s} /\ thr[t].op \in ops}
\* wait_lost(&mut self) and release(self) are exclusive borrows of the Lease.
ExclBusy(s) == ThreadsOn(s, {"wait_lost", "release"}) # {}
AnyBusy(s)  == ThreadsOn(s, {"status", "wait_lost", "release"}) # {}

\* Lease::status (client.rs:976-982) from the watch value read first.
\* "FailedStopped" is LeaseStatus::Failed("the lease's renewal task stopped")
\* (:979); "Failed" is the Failed(e) the task itself reports (:1161).  The two
\* are different values of the enum (the strings differ).
StatusValue(s, snap) == IF snap = "Held" /\ Finished(s) THEN "FailedStopped" ELSE snap

\* holder_task's exits (client.rs:1158-1193)
FailKinds == {"NotReleased", "Internal", "Store"}
StatusOf(result) ==
    CASE result = "Lost" -> "Lost"                     \* :1169
      [] result = "Released" -> "Released"             \* :1175
      [] result = "Expired" -> "Expired"               \* :1182
      [] OTHER -> "Failed"                             \* :1161
FirstExit(result) == IF result \in {"Lost", "Released"} THEN "x_status" ELSE "x_idle"

----------------------------------------------------------------------------
\* The store (docs/spec.md 1.3): one linearizable record per key

\* The store processes a request: a read (GetItem, dynamodb.rs:212-219;
\* SELECT, dsql.rs:563-567; MemStore::get, store.rs:90-92) or a conditional
\* write (PutItem, dynamodb.rs:246-262; UPDATE/INSERT, dsql.rs:584-606;
\* MemStore::cas_now, store.rs:108-117).
StoreApply(s) ==
    LET k == KeyOf(s)  r == req[s]  cur == rec[k] IN
    /\ r.stage = "wire"
    /\ IF r.kind = "read"
       THEN /\ req' = [req EXCEPT ![s] = [r EXCEPT !.stage = "done", !.res = "rec",
                                                   !.resRec = cur]]
            /\ UNCHANGED <<rec, orphans, flags>>
       ELSE IF ConditionHolds(r.expect, cur)
            THEN /\ rec' = [rec EXCEPT ![k] = r.new]
                 /\ orphans' = {o \in orphans : o.k # k}
                 /\ req' = [req EXCEPT ![s] = [r EXCEPT !.stage = "done", !.res = "ok",
                                                        !.applied = TRUE]]
                 /\ flags' = flags \cup WriteFlags(k, r.new)
            ELSE \* The condition failed.  DynamoDB returns the record
                 \* (ALL_OLD, dynamodb.rs:264-272, condition_failed :63-71);
                 \* DSQL reports 0 rows and the adapter re-reads (dsql.rs:607, 614).
                 /\ req' = [req EXCEPT ![s] =
                        IF Backend = "dsql"
                        THEN [r EXCEPT !.stage = "wire2"]
                        ELSE [r EXCEPT !.stage = "done", !.res = "conflict", !.resRec = cur]]
                 /\ UNCHANGED <<rec, orphans, flags>>
    /\ UNCHANGED <<now, txn, nseq, active, crashed, core, drv, mirror, watch, chan,
                   terminal, thr, slot, gs, maxHanded, takeover>>

\* DSQL only: the re-read after a statement that did not apply
\* (dsql.rs:614-620) and not_applied (dsql.rs:100-106): Conflict only if the
\* condition fails on the record read now, otherwise Unknown.
StoreReadBack(s) ==
    LET k == KeyOf(s)  r == req[s]  cur == rec[k]
        holds == ConditionHolds(r.expect, cur) IN
    /\ r.stage = "wire2"
    /\ req' = [req EXCEPT ![s] = [r EXCEPT !.stage = "done",
                                           !.res = IF holds THEN "unknown" ELSE "conflict",
                                           !.resRec = IF holds THEN NoRec ELSE cur]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, gs, maxHanded, takeover, flags>>

\* A write whose caller stopped waiting (timeout, cancel, abort, crash)
\* lands later (client.rs:591, 776-781; README.md:111-114: "if a write was in
\* flight, the record may name this client with nobody renewing it").
OrphanApply(o) ==
    /\ o \in orphans
    /\ ConditionHolds(o.expect, rec[o.k])
    /\ rec' = [rec EXCEPT ![o.k] = o.new]
    /\ orphans' = {x \in orphans : x.k # o.k}
    /\ flags' = flags \cup WriteFlags(o.k, o.new)
    /\ takeover' = TouchTakeover(o.k)
    /\ UNCHANGED <<now, txn, nseq, active, crashed, core, drv, req, mirror, watch, chan,
                   terminal, thr, slot, gs, maxHanded>>

----------------------------------------------------------------------------
\* The driver: Driver::step / perform / drive (client.rs:481-625)

\* The command is a request or a sleep (client.rs:563-602).  Sets core',
\* nseq', req', drv', slot'.  A nonce is drawn at every step (client.rs:482-485)
\* but only a Cas carries it, so only a Cas consumes one here.
IssueCmd(s, o, d0, sl0) ==
    LET c == CliOf(s)  cm == o.c IN
    /\ core' = [core EXCEPT ![s] = o.s]
    /\ IF cm.type = "SleepUntil"
       THEN \* client.rs:599-602; Clock::sleep_until sleeps at least 1 ms (:353-357)
            /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = "sleep",
                                                    !.until = Max(cm.until, now + 1)]]
            /\ req' = [req EXCEPT ![s] = NoReq]
            /\ slot' = [slot EXCEPT ![c] = sl0]
            /\ UNCHANGED nseq
       ELSE \* client.rs:564 / :577-582: the request starts under rpc_timeout.
            \* On DSQL it first queues for the slot mutex (conn_slot.rs:165-167);
            \* a free mutex is taken in this same poll ("enter").
            /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = "perform", !.t0 = now]]
            /\ req' = [req EXCEPT ![s] =
                  [NewReq(cm) EXCEPT !.stage = IF Backend = "dsql" /\ sl0.owner = {}
                                               THEN "enter" ELSE @]]
            /\ slot' = [slot EXCEPT ![c] = IF Backend = "dsql"
                                           THEN SlotLock(sl0, DrvId(s)) ELSE sl0]
            /\ nseq' = [nseq EXCEPT ![s] = IF cm.type = "Cas" THEN @ + 1 ELSE @]

\* One turn of Driver::drive inside LockClient::acquire (client.rs:616-623,
\* 798-823): step the core on `ev`, then perform the command or return.
\* sl0, orph0, g0, fl0 are the caller's intermediate values of the slot,
\* the orphans, the session history and the flags.
AfterAcq(s, cs, ev, sl0, orph0, g0, fl0) ==
    LET c  == CliOf(s)
        k  == KeyOf(s)
        o  == Step(c, cs, ev, now, nseq[s] + 1)                  \* client.rs:481-487
        cm == o.c
        d0 == [NoDrv EXCEPT !.mode = "acq"]
        \* The future returns without a Lease: the Claim drops (client.rs:656-665).
        ends(extra) ==
            /\ core' = [core EXCEPT ![s] = IdleState]
            /\ drv' = [drv EXCEPT ![s] = NoDrv]
            /\ req' = [req EXCEPT ![s] = NoReq]
            /\ slot' = [slot EXCEPT ![c] = sl0]
            /\ active' = [active EXCEPT ![c] = @ \ {k}]
            /\ orphans' = orph0
            /\ gs' = [gs EXCEPT ![s] = FreshGs]
            /\ takeover' = TouchTakeover(k)
            /\ flags' = fl0 \cup extra
            /\ UNCHANGED <<nseq, mirror, watch, chan, terminal, maxHanded>>
    IN
    CASE cm.type \in {"Read", "Cas", "SleepUntil"} ->
           /\ IssueCmd(s, o, d0, sl0)                            \* client.rs:620
           /\ orphans' = orph0
           /\ gs' = [gs EXCEPT ![s] = g0]
           /\ flags' = fl0
           /\ UNCHANGED <<mirror, watch, chan, terminal, active, maxHanded, takeover>>
      [] cm.type = "Acquired" /\ IsValid(o.s, now) ->            \* client.rs:814-820
           \* Lease::start (client.rs:908-938)
           /\ core' = [core EXCEPT ![s] = o.s]
           /\ mirror' = [mirror EXCEPT ![s] = o.s]              \* :918 shared.set(s)
           /\ chan' = [chan EXCEPT ![s] = FreshChan]            \* :919
           /\ watch' = [watch EXCEPT ![s] = FreshWatch]         \* :920
           /\ terminal' = [terminal EXCEPT ![s] = "none"]       \* :916
           /\ drv' = [drv EXCEPT ![s] = [NoDrv EXCEPT !.mode = "hold",    \* :921 rt::spawn
                                                      !.pc = "spawned"]]
           /\ req' = [req EXCEPT ![s] = NoReq]
           /\ slot' = [slot EXCEPT ![c] = sl0]
           /\ orphans' = orph0
           \* The lease starts at the send time of the acquiring write, so the
           \* failures of the acquire's own requests belong to its history.
           /\ gs' = [gs EXCEPT ![s] =
                 [FreshGs EXCEPT !.ownFault = g0.ownFault, !.hardFault = g0.hardFault,
                                 !.hasFail = g0.hasFail, !.lastFail = g0.lastFail,
                                 !.hasNoAns = g0.hasNoAns, !.lastNoAns = g0.lastNoAns]]
           /\ maxHanded' = [maxHanded EXCEPT ![k] = Max(@, cm.fence)]
           /\ takeover' = [takeover EXCEPT ![k] = [@ EXCEPT !.armed = FALSE]]
           /\ flags' = fl0 \cup (IF cm.fence <= maxHanded[k]
                                 THEN {"FenceNotMonotonic"} ELSE {})
           /\ UNCHANGED <<nseq, active>>
      [] cm.type = "Acquired" /\ ~IsValid(o.s, now) ->           \* client.rs:809-813
           ends(IF now <= cs.deadline THEN {"NoneEarly"} ELSE {})
      [] cm.type = "NotAcquired" ->                              \* client.rs:821
           ends(IF now <= cs.deadline THEN {"NoneEarly"} ELSE {})
      [] OTHER ->                                                \* client.rs:822 Error::Internal
           ends({"AcquireInternal"})

\* One turn of holder_task's inner loop (client.rs:1122-1155): step the
\* core, publish the state, then perform the command, go back to the outer
\* select, or leave the session loop.  Sets core', nseq', req', drv', slot',
\* orphans', mirror', gs', flags'.
AfterHold(s, cs, ev, d0, sl0, orph0, g0, fl0) ==
    LET c  == CliOf(s)
        k  == KeyOf(s)
        o  == Step(c, cs, ev, now, nseq[s] + 1)                  \* client.rs:1123
        cm == o.c
        \* The history of the lease window being judged: failures at or after
        \* its start.  (A write confirmed late moves the start back to its send
        \* time; the failures that followed that send still count.)
        failSince == g0.hasFail /\ g0.lastFail >= cs.lease_start
        noAnswer  == g0.hasNoAns /\ g0.lastNoAns >= cs.lease_start
        res == IF cm.type \in {"Lost", "Released", "Expired", "NotReleased"}
               THEN cm.type ELSE "Internal"
        lapsed == cm.type \in {"Expired", "NotReleased"}
        hf == (IF ev.type = "CasOk" /\ cs.st = "Renewing" /\ ~IsValid(cs, now)
                  /\ ~failSince
               THEN {"RenewalLate"} ELSE {})
              \cup (IF cm.type = "Lost" /\ Present(rec[k]) /\ rec[k].owner = c
                       /\ rec[k].fence = cs.fence /\ ~rec[k].released
                    THEN {"SpuriousLoss"} ELSE {})
              \cup (IF lapsed /\ ~noAnswer THEN {"ExpiredAnswered"} ELSE {})
              \cup (IF lapsed /\ ~g0.ownFault THEN {"CrossKeyExpiry"} ELSE {})
              \cup (IF lapsed /\ (~g0.hasFail
                                  \/ now - g0.lastFail > HbPeriod + RpcTimeout + TimerLate)
                    THEN {"ExpiredNoRecentFailure"} ELSE {})
    IN
    /\ mirror' = [mirror EXCEPT ![s] = o.s]                      \* client.rs:1125 shared.set(s)
    /\ orphans' = orph0
    /\ gs' = [gs EXCEPT ![s] = g0]
    /\ CASE cm.type \in {"Read", "Cas", "SleepUntil"} ->
              /\ IssueCmd(s, o, d0, sl0)                         \* client.rs:1126
              /\ flags' = fl0 \cup hf
         [] cm.type = "Nothing" /\ ~d0.reply ->                  \* client.rs:1152 back in Holding
              /\ core' = [core EXCEPT ![s] = o.s]
              /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = "outer"]]
              /\ req' = [req EXCEPT ![s] = NoReq]
              /\ slot' = [slot EXCEPT ![c] = sl0]
              /\ flags' = fl0 \cup hf
              /\ UNCHANGED nseq
         [] OTHER ->                                             \* client.rs:1153 break 'session
              /\ core' = [core EXCEPT ![s] = o.s]
              /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = FirstExit(res),
                                                      !.result = res]]
              /\ req' = [req EXCEPT ![s] = NoReq]
              /\ slot' = [slot EXCEPT ![c] = sl0]
              /\ flags' = fl0 \cup hf
                          \cup (IF res = "Internal" THEN {"HolderInternal"} ELSE {})
              /\ UNCHANGED nseq

\* The next event goes to whichever loop owns the session.  Sets every
\* variable except now, rec, txn, crashed, thr.
Continue(s, ev, d0, sl0, orph0, g0, fl0) ==
    IF d0.mode = "acq"
    THEN AfterAcq(s, core[s], ev, sl0, orph0, g0, fl0)
    ELSE /\ AfterHold(s, core[s], ev, d0, sl0, orph0, g0, fl0)
         /\ UNCHANGED <<watch, chan, terminal, active, maxHanded, takeover>>

\* The delays Driver::backoff may choose (client.rs:535-546).  Jitter and the
\* retry budget are not modeled: the delay is retry_backoff.  (Trace.cfg
\* replaces this set with the delays a trace shows.)
BackoffChoices == {RetryBackoff}

\* A read failed or timed out: Driver::backoff (client.rs:534-555), then
\* Event::ReadFailed (client.rs:570-574).  The sleep never goes past
\* give_up_at + 1.
ReadFailed(s, d0, sl0, orph0, g0, fl0) ==
    LET gv == GiveUp(core[s]) IN
    IF gv.has /\ now > gv.at                                     \* client.rs:548 return at once
    THEN Continue(s, Ev("ReadFailed"), d0, sl0, orph0, g0, fl0)
    ELSE \E b \in BackoffChoices :
         /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = "backoff",
                       !.until = IF gv.has
                                 THEN Min(now + b, gv.at + 1)                \* :550
                                 ELSE now + b]]                              \* :547
         /\ req' = [req EXCEPT ![s] = NoReq]
         /\ slot' = [slot EXCEPT ![CliOf(s)] = sl0]
         /\ orphans' = orph0
         /\ gs' = [gs EXCEPT ![s] = g0]
         /\ flags' = fl0
         /\ UNCHANGED <<core, nseq, mirror, watch, chan, terminal, active, maxHanded,
                        takeover>>

\* The store answered Fatal (client.rs:569, 596): acquire returns
\* Err(Error::Store) and its Claim drops; the holder leaves the session loop
\* with Err(e) (client.rs:1148) and runs fail(e, reply) (client.rs:1192).
StoreFatal(s, d0, sl0, g0, fl0) ==
    LET c == CliOf(s)  k == KeyOf(s) IN
    IF d0.mode = "acq"
    THEN /\ core' = [core EXCEPT ![s] = IdleState]
         /\ drv' = [drv EXCEPT ![s] = NoDrv]
         /\ req' = [req EXCEPT ![s] = NoReq]
         /\ slot' = [slot EXCEPT ![c] = sl0]
         /\ active' = [active EXCEPT ![c] = @ \ {k}]             \* client.rs:656-665
         /\ gs' = [gs EXCEPT ![s] = FreshGs]
         /\ takeover' = TouchTakeover(k)
         /\ flags' = fl0
         /\ UNCHANGED <<nseq, orphans, mirror, watch, chan, terminal, maxHanded>>
    ELSE /\ drv' = [drv EXCEPT ![s] = [d0 EXCEPT !.pc = "x_idle", !.result = "Store"]]
         /\ req' = [req EXCEPT ![s] = NoReq]
         /\ slot' = [slot EXCEPT ![c] = sl0]
         /\ gs' = [gs EXCEPT ![s] = g0]
         /\ flags' = fl0
         /\ UNCHANGED <<core, nseq, orphans, mirror, watch, chan, terminal, active,
                        maxHanded, takeover>>

\* Driver::perform: the store call returned inside rpc_timeout
\* (client.rs:564-596).
DrvPerformDone(s) ==
    LET c == CliOf(s)  d == drv[s]  r == req[s]
        \* with_conn returned: slot.done = true, the guard drops, the
        \* connection stays (conn_slot.rs:213-215).
        sl0 == IF Backend = "dsql" /\ r.stage = "done" THEN SlotUnlock(slot[c]) ELSE slot[c]
        failed == r.res \in {"transient", "unknown"}
        ownRec == Present(r.resRec) /\ r.resRec.owner = c /\ r.resRec.writer = r.new.writer
        \* History: a definite outcome reported for a call one of whose attempts applied.
        def == IF r.applied /\ r.res = "fatal" THEN {"FatalAfterApplied"}
               ELSE IF r.applied /\ r.res = "conflict" /\ ~ownRec /\ ~r.new.released
                    THEN {"DefiniteNotDefinite"} ELSE {}
        noans == r.res = "transient" \/ r.stage = "fail"
        g0 == [gs[s] EXCEPT !.hasFail = @ \/ failed,
                            !.lastFail = IF failed THEN now ELSE @,
                            !.hasNoAns = @ \/ noans,
                            !.lastNoAns = IF noans THEN now ELSE @,
                            !.relSent = @ \/ (r.kind = "cas" /\ r.new.released /\ r.sent)]
        fl0 == flags \cup def
    IN
    /\ d.mode \in {"acq", "hold"} /\ d.pc = "perform"
    /\ r.stage \in {"done", "fail"}
    /\ CASE r.res = "rec" ->                                     \* client.rs:565-568
              Continue(s, EvRec("ReadDone", r.resRec), d, sl0, orphans, g0, fl0)
         [] r.res = "transient" ->                               \* client.rs:570-574
              ReadFailed(s, d, sl0, orphans, g0, fl0)
         [] r.res = "ok" ->                                      \* client.rs:583-586
              Continue(s, Ev("CasOk"), d, sl0, orphans, g0, fl0)
         [] r.res = "conflict" ->                                \* client.rs:587-590
              Continue(s, EvRec("CasConflict", r.resRec), d, sl0, orphans, g0, fl0)
         [] r.res = "unknown" ->                                 \* client.rs:592-595
              Continue(s, Ev("CasUnknown"), d, sl0, orphans, g0, fl0)
         [] OTHER ->                                             \* "fatal": client.rs:569, 596
              StoreFatal(s, d, sl0, g0, fl0)
    /\ UNCHANGED <<now, rec, txn, crashed, thr>>

\* Driver::perform: rpc_timeout elapsed first (client.rs:570 `Err(_)`, 592
\* `Err(_)`).  tokio's Timeout polls the request before the timer, so a
\* ready answer wins.  The request future is dropped: a write on the wire may
\* still land; on DSQL the slot is left or the connection discarded.
DrvPerformTimeout(s) ==
    LET c == CliOf(s)  d == drv[s]  r == req[s]
        sl0 == SlotAfterDrop(slot[c], DrvId(s), r.stage)
        orph0 == orphans \cup OrphanOf(s, r)
        g0 == [gs[s] EXCEPT !.hardFault = TRUE,
                            !.hasFail = TRUE, !.lastFail = now,
                            !.hasNoAns = TRUE, !.lastNoAns = now,
                            !.relSent = @ \/ (r.kind = "cas" /\ r.new.released /\ r.sent)]
    IN
    /\ d.mode \in {"acq", "hold"} /\ d.pc = "perform"
    /\ r.stage \notin {"done", "fail"}
    /\ now - d.t0 >= RpcTimeout                                  \* client.rs:564, 582
    /\ IF r.kind = "read"
       THEN ReadFailed(s, d, sl0, orph0, g0, flags)              \* client.rs:570-574
       ELSE Continue(s, Ev("CasUnknown"), d, sl0, orph0, g0, flags)   \* client.rs:592-595
    /\ UNCHANGED <<now, rec, txn, crashed, thr>>

\* Driver::backoff's sleep ended (client.rs:552-554), then ReadFailed (:573).
DrvBackoffDone(s) ==
    LET d == drv[s] IN
    /\ d.mode \in {"acq", "hold"} /\ d.pc = "backoff"
    /\ now >= d.until
    /\ Continue(s, Ev("ReadFailed"), d, slot[CliOf(s)], orphans, gs[s], flags)
    /\ UNCHANGED <<now, rec, txn, crashed, thr>>

\* Command::SleepUntil ended: Event::Wake (client.rs:599-602).
DrvWake(s) ==
    LET d == drv[s] IN
    /\ d.mode \in {"acq", "hold"} /\ d.pc = "sleep"
    /\ now >= d.until
    /\ Continue(s, Ev("Wake"), d, slot[CliOf(s)], orphans, gs[s], flags)
    /\ UNCHANGED <<now, rec, txn, crashed, thr>>

\* The rpc_timeout of driver s's request has certainly fired: a poll made now
\* that leaves the request pending returns Elapsed (client.rs:564, 582;
\* tokio:time/timeout.rs:210-224).  Only a future that was left unpolled
\* gets here: a promptly polled one times out when the timer fires (Urgent).
LatePoll(s) == now - drv[s].t0 > RpcTimeout + TimerLate

\* DSQL: a driver request that was granted the slot mutex goes on
\* (ConnSlot::with_conn, conn_slot.rs:172-188).  A request refused by the
\* reconnect hold-off has sent nothing: read -> Transient (dsql.rs:565-566),
\* cas -> Unknown (dsql.rs:625-626).  In a late poll the request still goes
\* this far (it starts or joins the connect, or hands its first message to
\* the connection), and the poll then ends in Elapsed.
SlotProceedDrv(s) ==
    LET c == CliOf(s)  r == req[s]  e == SlotEnter(slot[c]) IN
    /\ Backend = "dsql" /\ drv[s].pc = "perform"
    /\ \/ r.stage = "enter"
       \/ r.stage = "queue" /\ DrvId(s) \in slot[c].owner
    /\ slot' = [slot EXCEPT ![c] = e.sl]
    /\ req' = [req EXCEPT ![s] =
          CASE e.out = "holdoff" ->
                 [r EXCEPT !.stage = "fail",
                           !.res = IF r.kind = "read" THEN "transient" ELSE "unknown"]
            [] e.out = "conn" ->
                 [r EXCEPT !.stage = IF LatePoll(s) THEN "conn_late" ELSE "conn"]
            [] OTHER ->
                 [r EXCEPT !.stage = IF LatePoll(s) THEN "wire_late" ELSE "wire",
                           !.sent = ~LatePoll(s)]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, gs, maxHanded, takeover, flags>>

\* DSQL: the connect handle a driver request awaits is ready
\* (conn_slot.rs:186-204).  In a late poll the request hands its first
\* message to the new connection and the poll ends in Elapsed.
SlotConnectedDrv(s) ==
    LET c == CliOf(s)  r == req[s]  e == SlotAfterConnect(slot[c]) IN
    /\ Backend = "dsql" /\ drv[s].pc = "perform"
    /\ r.stage = "conn" /\ slot[c].conn \in {"ok", "err"}
    /\ slot' = [slot EXCEPT ![c] = e.sl]
    /\ req' = [req EXCEPT ![s] =
          IF e.out = "connerr"
          THEN [r EXCEPT !.stage = "fail",
                         !.res = IF r.kind = "read" THEN "transient" ELSE "unknown"]
          ELSE [r EXCEPT !.stage = IF LatePoll(s) THEN "wire_late" ELSE "wire",
                         !.sent = ~LatePoll(s)]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* LockClient::acquire (client.rs:785-824)

\* The call: claim the key (:786-795; KeyInUse otherwise), fix the deadline
\* (:796-797), step the core on Acquire and start its first read (:798-800).
\* No await separates these.
AcquireStart(c, k, w) ==
    LET s == <<c, k>>
        o == Step(c, IdleState, EvAcquire(now + w), now, nseq[s] + 1) IN
    /\ c \notin crashed
    /\ k \notin active[c] /\ drv[s].mode = "none"
    /\ w \in AcquireWaits
    /\ active' = [active EXCEPT ![c] = @ \cup {k}]
    /\ IssueCmd(s, o, [NoDrv EXCEPT !.mode = "acq"], slot[c])
    /\ gs' = [gs EXCEPT ![s] = FreshGs]
    /\ takeover' = TouchTakeover(k)
    /\ UNCHANGED <<now, rec, orphans, txn, crashed, mirror, watch, chan, terminal, thr,
                   maxHanded, flags>>

\* The caller drops the acquire future at whichever await it is parked on
\* (README.md:111-114; client.rs:776-781): the Claim drops, a write in
\* flight may still land, and on DSQL the slot is left or the connection
\* discarded (conn_slot.rs:83-94, 183-186).
CancelAcquire(s) ==
    LET c == CliOf(s)  k == KeyOf(s) IN
    /\ drv[s].mode = "acq"
    /\ core' = [core EXCEPT ![s] = IdleState]
    /\ drv' = [drv EXCEPT ![s] = NoDrv]
    /\ orphans' = orphans \cup OrphanOf(s, req[s])
    /\ slot' = [slot EXCEPT ![c] = SlotAfterDrop(@, DrvId(s), req[s].stage)]
    /\ req' = [req EXCEPT ![s] = NoReq]
    /\ active' = [active EXCEPT ![c] = @ \ {k}]
    /\ gs' = [gs EXCEPT ![s] = FreshGs]
    /\ takeover' = TouchTakeover(k)
    /\ UNCHANGED <<now, rec, txn, nseq, crashed, mirror, watch, chan, terminal, thr,
                   maxHanded, flags>>

----------------------------------------------------------------------------
\* Variable groups for UNCHANGED

vAllButDrv == <<now, rec, orphans, txn, nseq, active, crashed, core, req, mirror, watch,
                chan, terminal, thr, slot, gs, maxHanded, takeover, flags>>
vAllButThr == <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                watch, chan, terminal, slot, gs, maxHanded, takeover, flags>>
vAllButThrWatch == <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                     chan, terminal, slot, gs, maxHanded, takeover, flags>>
vAllButThrChan == <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                    watch, terminal, slot, gs, maxHanded, takeover, flags>>
vAllButThrGsFlags == <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req,
                       mirror, watch, chan, terminal, slot, maxHanded, takeover>>

----------------------------------------------------------------------------
\* holder_task (client.rs:1068-1194), the renewal task a Lease spawns

\* The request or backoff the inner select races against is ready
\* (client.rs:1132, first branch of the biased select).
PerformAnswered(s) == drv[s].pc = "perform" /\ req[s].stage \in {"done", "fail"}
PerformTimerDue(s) ==
    \/ drv[s].pc = "perform" /\ now - drv[s].t0 >= RpcTimeout
    \/ drv[s].pc = "backoff" /\ now >= drv[s].until

\* First poll of the spawned task: the beat schedule starts at the lease
\* start, not at now (client.rs:1075-1090).
HolderInit(s) ==
    LET d == drv[s] IN
    /\ d.mode = "hold" /\ d.pc = "spawned"
    /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "outer",
                 !.nextBeat = now + Monus(HbPeriod, Monus(now, core[s].lease_start))]]
    /\ UNCHANGED vAllButDrv

\* Outer select, first (biased) branch: the beat timer (client.rs:1099-1110).
\* `next_beat += period`, reset to now + period only if still not in the
\* future (:1104-1108).  Then Event::Renew enters the inner loop (:1123-1126).
HolderBeat(s) ==
    LET d  == drv[s]
        nb == IF d.nextBeat + HbPeriod <= now THEN now + HbPeriod
              ELSE d.nextBeat + HbPeriod
        \* Later than a late timer explains: the task was resolving the
        \* earlier heartbeat when this one fell due.
        overdue == now - d.nextBeat > TimerLate
        g0 == [gs[s] EXCEPT !.hasBeat = TRUE, !.lastBeat = now, !.beatOverdue = overdue]
        fl0 == flags \cup (IF gs[s].hasBeat /\ gs[s].beatOverdue
                              /\ now - gs[s].lastBeat < HbPeriod
                           THEN {"BeatTooSoon"} ELSE {})
    IN
    /\ d.mode = "hold" /\ d.pc = "outer"
    /\ now >= d.nextBeat                                          \* client.rs:1099
    /\ AfterHold(s, core[s], Ev("Renew"), [d EXCEPT !.nextBeat = nb],
                 slot[CliOf(s)], orphans, g0, fl0)
    /\ UNCHANGED <<now, rec, txn, active, crashed, watch, chan, terminal, thr, maxHanded,
                   takeover>>

\* Outer select, second branch: a release request arrived (client.rs:1111-1115).
\* With both branches ready the heartbeat goes first (biased, :1097-1098); a
\* due timer that has not fired yet (TimerLate) leaves this branch open.
\* (`None => return`, :1116, needs every Sender gone, which only a dropped
\* Lease does: see LeaseDrop.)
HolderRecvRelease(s) ==
    LET d == drv[s] IN
    /\ d.mode = "hold" /\ d.pc = "outer"
    /\ now < d.nextBeat \/ TimerLate > 0
    /\ chan[s].st = "queued"
    /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.st = "empty"]]
    /\ AfterHold(s, core[s], Ev("Release"), [d EXCEPT !.reply = TRUE],   \* :1113-1114
                 slot[CliOf(s)], orphans, gs[s], flags)
    /\ UNCHANGED <<now, rec, txn, active, crashed, watch, terminal, thr, maxHanded,
                   takeover>>

\* Inner select, second branch: a release request while a heartbeat is out
\* (client.rs:1133-1141).  The core takes Event::Release without sending
\* anything (heartbeat_out, :1061-1063); the request in flight goes on.
HolderRecvReleaseInner(s) ==
    LET d == drv[s]
        o == Step(CliOf(s), core[s], Ev("Release"), now, nseq[s] + 1) IN
    /\ d.mode = "hold" /\ d.pc \in {"perform", "backoff"}
    /\ ~d.reply /\ ~d.closed                                      \* :1133 guard
    /\ core[s].st \in {"Renewing", "RenewResolving"}              \* :1133 heartbeat_out(s)
    /\ ~PerformAnswered(s)                                        \* :1131-1132 biased
    /\ ~PerformTimerDue(s) \/ TimerLate > 0
    /\ chan[s].st = "queued"
    /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.st = "empty"]]
    /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.reply = TRUE]]       \* :1136
    /\ core' = [core EXCEPT ![s] = o.s]                           \* :1137-1139
    /\ mirror' = [mirror EXCEPT ![s] = o.s]                       \* :1140
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, req, watch, terminal, thr,
                   slot, gs, maxHanded, takeover, flags>>

\* The task's end, one primitive step at a time.  The exit code
\* (client.rs:1158-1193) is synchronous, but each step is a separate atomic
\* operation that caller threads interleave with.  After it the future's
\* locals and parameters drop in reverse declaration order (an unanswered
\* reply; then `status`, the watch Sender, client.rs:1073; then `release_rx`,
\* client.rs:1072, whose drop closes the channel and drains it once,
\* tokio:sync/mpsc/chan.rs:503-540), and only then does the harness set
\* COMPLETE (tokio:runtime/task/harness.rs, complete()).
HolderExitStep(s) ==
    LET d   == drv[s]
        res == d.result
        afterStatus == IF res \in FailKinds THEN "x_terminal"
                       ELSE IF d.reply /\ res \in {"Lost", "Released"} THEN "x_reply"
                       ELSE IF d.reply THEN "x_replydrop"
                       ELSE "x_dropwatch"
        replyVal == IF res \in FailKinds THEN res ELSE "Ok"
    IN
    /\ d.mode = "hold" /\ d.pc \in ExitPcs
    /\ CASE d.pc = "x_idle" ->            \* client.rs:1160, 1181 shared.set(State::Idle)
              /\ mirror' = [mirror EXCEPT ![s] = IdleState]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_status"]]
              /\ UNCHANGED <<watch, chan, terminal>>
         [] d.pc = "x_status" ->          \* client.rs:1161, 1169, 1175, 1182 status.send
              /\ watch' = [watch EXCEPT ![s] = [@ EXCEPT !.val = StatusOf(res),
                                                         !.ver = @ + 1]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = afterStatus]]
              /\ UNCHANGED <<mirror, chan, terminal>>
         [] d.pc = "x_terminal" ->        \* client.rs:1162 terminal = Some(e)
              /\ terminal' = [terminal EXCEPT ![s] = res]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = IF d.reply THEN "x_reply"
                                                            ELSE "x_dropwatch"]]
              /\ UNCHANGED <<mirror, watch, chan>>
         [] d.pc = "x_reply" ->           \* client.rs:1164, 1171, 1177 reply.send
              /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.reply = replyVal]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_dropwatch", !.reply = FALSE]]
              /\ UNCHANGED <<mirror, watch, terminal>>
         [] d.pc = "x_replydrop" ->       \* the local `reply` (client.rs:1089) drops unanswered
              /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.reply = "dropped"]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_dropwatch", !.reply = FALSE]]
              /\ UNCHANGED <<mirror, watch, terminal>>
         [] d.pc = "x_dropwatch" ->       \* watch::Sender dropped: the watch closes
              /\ watch' = [watch EXCEPT ![s] = [@ EXCEPT !.closed = TRUE]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_rxclose"]]
              /\ UNCHANGED <<mirror, chan, terminal>>
         [] d.pc = "x_rxclose" ->         \* Rx::drop: close() (chan.rs:506)
              /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.rxClosed = TRUE]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_rxdrain"]]
              /\ UNCHANGED <<mirror, watch, terminal>>
         [] d.pc = "x_rxdrain" ->         \* Rx::drop: drain once (chan.rs:508-538);
                                          \* a queued reply sender is dropped with its message
              /\ chan' = [chan EXCEPT ![s] =
                            [@ EXCEPT !.drained = TRUE,
                                      !.st = IF @ = "queued" THEN "empty" ELSE @,
                                      !.reply = IF chan[s].st = "queued" THEN "dropped" ELSE @]]
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "x_complete"]]
              /\ UNCHANGED <<mirror, watch, terminal>>
         [] OTHER ->                      \* x_complete: JoinHandle::is_finished turns true
              /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.pc = "done"]]
              /\ UNCHANGED <<mirror, watch, chan, terminal>>
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, req, thr, slot, gs,
                   maxHanded, takeover, flags>>

\* The task ends without its exit code: a panic inside it (a user Store, for
\* example) or its runtime shut down (README "What is tested": runtime
\* shutdown with a lease held).  tokio drops the future (cancel_task /
\* the poll guard in tokio:runtime/task/harness.rs), so the locals and
\* parameters drop as at a normal return, but no status is sent, the mirror
\* is not cleared and `terminal` is not set.  The request future in flight
\* is dropped with the task.
HolderDies(s) ==
    LET c == CliOf(s)  d == drv[s] IN
    /\ d.mode = "hold" /\ d.pc \in {"spawned", "outer", "perform", "backoff"}
    /\ drv' = [drv EXCEPT ![s] = [d EXCEPT !.result = "Died",
                 !.pc = IF d.reply THEN "x_replydrop" ELSE "x_dropwatch"]]
    /\ orphans' = orphans \cup OrphanOf(s, req[s])
    /\ slot' = [slot EXCEPT ![c] = SlotAfterDrop(@, DrvId(s), req[s].stage)]
    /\ req' = [req EXCEPT ![s] = NoReq]
    /\ UNCHANGED <<now, rec, txn, nseq, active, crashed, core, mirror, watch, chan, terminal,
                   thr, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* The Lease API (client.rs:907-1055), called from caller threads

\* The Lease goes away: Drop for Lease aborts the task (client.rs:1051-1055),
\* which takes effect at its next yield (a request it started may still
\* land), and the Claim frees the key at once (client.rs:656-665, 903-904).
EndLease(s) ==
    LET c == CliOf(s)  k == KeyOf(s) IN
    /\ core' = [core EXCEPT ![s] = IdleState]
    /\ drv' = [drv EXCEPT ![s] = NoDrv]
    /\ orphans' = orphans \cup OrphanOf(s, req[s])
    /\ slot' = [slot EXCEPT ![c] = SlotAfterDrop(@, DrvId(s), req[s].stage)]
    /\ req' = [req EXCEPT ![s] = NoReq]
    /\ mirror' = [mirror EXCEPT ![s] = IdleState]
    /\ watch' = [watch EXCEPT ![s] = FreshWatch]
    /\ chan' = [chan EXCEPT ![s] = FreshChan]
    /\ terminal' = [terminal EXCEPT ![s] = "none"]
    /\ active' = [active EXCEPT ![c] = @ \ {k}]
    /\ gs' = [gs EXCEPT ![s] = FreshGs]

\* The caller drops a Lease it is not using (no call borrows it).
LeaseDrop(s) ==
    /\ LeaseLive(s) /\ ~AnyBusy(s)
    /\ EndLease(s)
    /\ UNCHANGED <<now, rec, txn, nseq, crashed, thr, maxHanded, takeover, flags>>

\* History of what callers were told about a session.
ObsG(g, r) == IF g.first = "none" /\ r # "Held" THEN [g EXCEPT !.first = r] ELSE g
ObsF(s, snap, r, h0) ==
    \* a call that began after some call returned X # Held returns something else
    (IF h0 # "none" /\ r # h0 THEN {"StatusUnstable"} ELSE {})
    \* `Failed` from the finished-bit rule although the task did report a status
    \cup (IF snap = "Held" /\ r = "FailedStopped" /\ watch[s].val # "Held"
          THEN {"FailedForReported"} ELSE {})

\* Lease::status, first read: the watch (client.rs:977).
StatusBegin(t, s) ==
    /\ thr[t].op = "idle" /\ LeaseLive(s) /\ ~ExclBusy(s)
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.op = "status", !.ss = {s}, !.pc = "fin",
                                                 !.snap = watch[s].val,
                                                 !.h0 = gs[s].first]]
    /\ UNCHANGED vAllButThr

\* Lease::status, second read: the task's finished bit (client.rs:978-981).
StatusFinish(t) ==
    LET s == TS(t)  r == StatusValue(s, thr[t].snap) IN
    /\ thr[t].op = "status" /\ thr[t].pc = "fin"
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = r]]
    /\ gs' = [gs EXCEPT ![s] = ObsG(@, r)]
    /\ flags' = flags \cup ObsF(s, thr[t].snap, r, thr[t].h0)
    /\ UNCHANGED vAllButThrGsFlags

\* Lease::wait_lost: `borrow_and_update` at the loop head (client.rs:986).
WaitLostBegin(t, s) ==
    /\ thr[t].op = "idle" /\ LeaseLive(s) /\ ~AnyBusy(s)
    /\ watch' = [watch EXCEPT ![s] = [@ EXCEPT !.seen = watch[s].ver]]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.op = "wait_lost", !.ss = {s},
                                                 !.h0 = gs[s].first,
                                                 !.pc = IF watch[s].val = "Held"
                                                        THEN "changed" ELSE "stWatch"]]
    /\ UNCHANGED vAllButThrWatch

\* Lease::wait_lost: `self.status.changed().await` (client.rs:988).  tokio's
\* watch returns Ok when the version moved (and marks it seen), otherwise Err
\* once the Sender is gone (tokio:sync/watch.rs, maybe_changed), else waits.
WaitLostChanged(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "wait_lost" /\ thr[t].pc = "changed"
    /\ \/ /\ watch[s].ver # watch[s].seen
          /\ watch' = [watch EXCEPT ![s] = [@ EXCEPT !.seen = watch[s].ver]]
          /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "check"]]
       \/ /\ watch[s].ver = watch[s].seen /\ watch[s].closed       \* is_err(): break (:989)
          /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "stWatch"]]
          /\ UNCHANGED watch
    /\ UNCHANGED vAllButThrWatch

\* Lease::wait_lost: the loop head again (client.rs:986).
WaitLostCheck(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "wait_lost" /\ thr[t].pc = "check"
    /\ watch' = [watch EXCEPT ![s] = [@ EXCEPT !.seen = watch[s].ver]]
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = IF watch[s].val = "Held"
                                                 THEN "changed" ELSE "stWatch"]]
    /\ UNCHANGED vAllButThrWatch

\* Lease::wait_lost ends with self.status() (client.rs:992): the watch read ...
WaitLostStatusWatch(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "wait_lost" /\ thr[t].pc = "stWatch"
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "stFin", !.snap = watch[s].val]]
    /\ UNCHANGED vAllButThr

\* ... and the finished-bit read (client.rs:978-981).
WaitLostStatusFinish(t) ==
    LET s == TS(t)  r == StatusValue(s, thr[t].snap) IN
    /\ thr[t].op = "wait_lost" /\ thr[t].pc = "stFin"
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = r]]
    /\ gs' = [gs EXCEPT ![s] = ObsG(@, r)]
    /\ flags' = flags \cup ObsF(s, thr[t].snap, r, thr[t].h0)
                      \cup (IF r = "Held" THEN {"WaitLostHeld"} ELSE {})
    /\ UNCHANGED vAllButThrGsFlags

\* Lease::release returns `out`; the Lease it consumed drops.  History
\* checks compare the result with how the session really ended.
ReleaseReturn(t, s, out) ==
    LET res == drv[s].result
        expected == CASE res \in {"Lost", "Released"} -> "Ok"           \* client.rs:1022, 1171, 1177
                      [] res \in {"Expired", "NotReleased"} -> "NotReleased"   \* :1023, 1184
                      [] res = "Internal" -> "Internal"                 \* :1188
                      [] OTHER -> "Store"                               \* :1026-1032, 1192
        fl == (IF out = "Internal" /\ res # "Internal" THEN {"ReleaseInternal"} ELSE {})
              \cup (IF out = "Ok" /\ res # "Lost" /\ ~gs[s].relSent
                    THEN {"ReleaseOkNotSent"} ELSE {})
              \cup (IF out # expected THEN {"ReleaseMismatch"} ELSE {})
    IN
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = out]]
    /\ flags' = flags \cup fl
    /\ EndLease(s)
    /\ UNCHANGED <<now, rec, txn, nseq, crashed, maxHanded, takeover>>

\* Lease::release: the oneshot is made (client.rs:1011) and
\* `release_tx.send(tx)` starts.  tokio's bounded send is `reserve().await`,
\* then `permit.send(value)` (tokio:sync/mpsc/bounded.rs:816-824).  This is
\* the reserve: it fails if the receiver has closed, else takes the permit.
ReleaseReserve(t, s) ==
    /\ thr[t].op = "idle" /\ LeaseLive(s) /\ ~AnyBusy(s)
    /\ IF chan[s].rxClosed
       THEN /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.op = "release", !.ss = {s},
                                                         !.pc = "fbWatch"]]   \* :1014 is_ok() false
            /\ UNCHANGED chan
       ELSE /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.st = "reserved", !.reply = "pending"]]
            /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.op = "release", !.ss = {s},
                                                         !.pc = "push"]]
    /\ UNCHANGED vAllButThrChan

\* Lease::release: `permit.send(value)` pushes without looking at the
\* receiver.  After the receiver's single drain the message, and the reply
\* sender in it, stay in the channel for as long as `self.release_tx` lives.
ReleasePush(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "release" /\ thr[t].pc = "push"
    /\ chan' = [chan EXCEPT ![s] = [@ EXCEPT !.st = IF chan[s].drained THEN "stuck"
                                                   ELSE "queued"]]
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "await"]]
    /\ UNCHANGED vAllButThrChan

\* Lease::release: `rx.await` (client.rs:1016).  A value is the result
\* (:1017); a dropped sender falls through to the status fallback (:1021).
ReleaseAwait(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "release" /\ thr[t].pc = "await"
    /\ chan[s].reply \in {"Ok", "NotReleased", "Store", "Internal", "dropped"}
    /\ IF chan[s].reply = "dropped"
       THEN /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "fbWatch"]]
            /\ UNCHANGED vAllButThr
       ELSE ReleaseReturn(t, s, chan[s].reply)

\* Lease::release fallback: self.status() (client.rs:1021), the watch read (:977).
ReleaseFbWatch(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "release" /\ thr[t].pc = "fbWatch"
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "fbFin", !.snap = watch[s].val]]
    /\ UNCHANGED vAllButThr

\* Lease::release fallback: the finished-bit read (:978-981) and the match
\* (client.rs:1021-1035).
ReleaseFbFinish(t) ==
    LET s == TS(t)  r == StatusValue(s, thr[t].snap) IN
    /\ thr[t].op = "release" /\ thr[t].pc = "fbFin"
    /\ CASE r \in {"Lost", "Released"} -> ReleaseReturn(t, s, "Ok")       \* :1022
         [] r = "Expired" -> ReleaseReturn(t, s, "NotReleased")           \* :1023-1025
         [] r = "Held" -> ReleaseReturn(t, s, "Internal")                 \* :1033-1035
         [] OTHER -> /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "fbTerminal"]]   \* :1026
                     /\ UNCHANGED vAllButThr

\* Lease::release fallback, Failed: `terminal.take()` or Error::Store(m)
\* (client.rs:1026-1032).
ReleaseFbTerminal(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "release" /\ thr[t].pc = "fbTerminal"
    /\ ReleaseReturn(t, s, IF terminal[s] = "none" THEN "Store" ELSE terminal[s])

\* The caller drops the release future (a timeout around it, say): the Lease
\* it owns drops with it.
CancelRelease(t) ==
    LET s == TS(t) IN
    /\ thr[t].op = "release"
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "cancelled"]]
    /\ EndLease(s)
    /\ UNCHANGED <<now, rec, txn, nseq, crashed, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* Fenced writes (docs/spec.md 3.5): DynamoStore::fenced (dynamodb.rs:139-206),
\* DsqlStore::fenced (dsql.rs:423-465), MemStore::fenced (store.rs:97-105)

\* The record still names the guard's session, unreleased.
Names(s, g) ==
    LET r == rec[KeyOf(s)] IN
    Present(r) /\ r.owner = CliOf(s) /\ r.fence = g /\ ~r.released

\* A fenced write applied although a later session had already been handed
\* the lock (P3).
StaleFlag(s, g) == IF g < maxHanded[KeyOf(s)] THEN {"FencedStale"} ELSE {}

\* The application takes Lease::guard() (client.rs:964-971: Some while the
\* mirror holds a fence) and calls `fenced` with it.  On DSQL the call first
\* queues for the slot mutex under fenced_wait (conn_slot.rs:168); a free
\* mutex is taken in the calling poll ("enter"), which goes on through
\* with_conn.
FencedCall(t, s) ==
    /\ thr[t].op = "idle" /\ LeaseLive(s) /\ ~ExclBusy(s)
    /\ HasFence(mirror[s])
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.op = "fenced", !.ss = {s},
                                                 !.g = mirror[s].fence, !.t0 = now, !.n = 1,
                                                 !.pc = IF Backend # "dsql" THEN "send"
                                                        ELSE IF slot[CliOf(s)].owner = {}
                                                             THEN "enter" ELSE "queue"]]
    /\ slot' = [slot EXCEPT ![CliOf(s)] = IF Backend = "dsql"
                                          THEN SlotLock(@, FenId(t, s)) ELSE @]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover, flags>>

\* DynamoDB: the TransactWriteItems (dynamodb.rs:171-178) reaches the
\* service, which prepares its items, the lock item among them
\* (ConditionCheck, dynamodb.rs:156-166).  Until it commits or cancels, a
\* PutItem on the lock item is rejected (StoreRejectTxnConflict).
FencedSend(t) ==
    LET s == TS(t) IN
    /\ Backend = "ddb"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "send"
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \cup {t}]
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "commit"]]
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, slot, gs, maxHanded, takeover, flags>>

\* DynamoDB / MemStore: the transaction's check and writes take effect
\* atomically (dynamodb.rs:180 Applied; :183-193 ConditionalCheckFailed ->
\* Rejected; store.rs:97-105).  A retry of an attempt that already applied
\* is answered from the idempotency token.
FencedCommit(t) ==
    LET s == TS(t)
        ok == thr[t].applied \/ Names(s, thr[t].g) IN
    /\ thr[t].op = "fenced"
    /\ (Backend = "ddb" /\ thr[t].pc = "commit") \/ (Backend = "mem" /\ thr[t].pc = "send")
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \ {t}]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = IF ok THEN "Applied" ELSE "Rejected"]]
    /\ flags' = flags \cup (IF ok /\ ~thr[t].applied THEN StaleFlag(s, thr[t].g) ELSE {})
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, slot, gs, maxHanded, takeover>>

\* DSQL: fenced_wait ran out while the call still waited for the mutex
\* (conn_slot.rs:168-170 -> Transient -> FencedOutcome::Retry, dsql.rs:455).
\* Nothing bounds the call once it owns the mutex.
FencedMutexTimeout(t) ==
    LET s == TS(t)  c == CliOf(s)  id == FenId(t, s) IN
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "queue"
    /\ id \notin slot[c].owner
    /\ now - thr[t].t0 >= FencedWait
    /\ slot' = [slot EXCEPT ![c] = SlotLeave(@, id)]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Retry"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover, flags>>

\* DSQL: the fenced call was granted the mutex and goes on
\* (conn_slot.rs:172-188); refused by the hold-off it returns Retry.
FencedSlotProceed(t) ==
    LET s == TS(t)  c == CliOf(s)  e == SlotEnter(slot[c]) IN
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced"
    /\ \/ thr[t].pc = "enter"
       \/ thr[t].pc = "queue" /\ FenId(t, s) \in slot[c].owner
    /\ slot' = [slot EXCEPT ![c] = e.sl]
    /\ thr' = [thr EXCEPT ![t] =
          CASE e.out = "holdoff" -> [IdleThr EXCEPT !.out = "Retry"]
            [] e.out = "conn" -> [@ EXCEPT !.pc = "conn"]
            [] OTHER -> [@ EXCEPT !.pc = "begin"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover, flags>>

\* DSQL: the connect handle the fenced call awaits is ready
\* (conn_slot.rs:186-204).  This await has no bound (D-1, D-5).
FencedSlotConnected(t) ==
    LET s == TS(t)  c == CliOf(s)  e == SlotAfterConnect(slot[c]) IN
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "conn"
    /\ slot[c].conn \in {"ok", "err"}
    /\ slot' = [slot EXCEPT ![c] = e.sl]
    /\ thr' = [thr EXCEPT ![t] = IF e.out = "connerr" THEN [IdleThr EXCEPT !.out = "Retry"]
                                 ELSE [@ EXCEPT !.pc = "begin"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover, flags>>

\* DSQL: BEGIN and the no-op UPDATE of the lock row (dsql.rs:432-444).  One
\* matching row puts the lock row in the write set at the version seen (A6);
\* none rolls back: Rejected, connection kept (conn_slot.rs:213).
FencedTxnLockRow(t) ==
    LET s == TS(t)  c == CliOf(s) IN
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "begin" /\ ~thr[t].stalled
    /\ IF Names(s, thr[t].g)
       THEN /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.pc = "stmt",
                                                   !.snapv = rec[KeyOf(s)].version]]
            /\ UNCHANGED slot
       ELSE /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Rejected"]]
            /\ slot' = [slot EXCEPT ![c] = SlotUnlock(@)]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover, flags>>

\* DSQL: the statements and COMMIT (dsql.rs:446-450).  The commit succeeds
\* only if no other write to the lock row committed since the lock-row
\* statement (OCC; 40001 -> Retry, dsql.rs:225-229).
FencedTxnCommit(t) ==
    LET s == TS(t)  c == CliOf(s)
        ok == rec[KeyOf(s)].version = thr[t].snapv IN
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "stmt" /\ ~thr[t].stalled
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = IF ok THEN "Applied" ELSE "Retry"]]
    /\ slot' = [slot EXCEPT ![c] = SlotUnlock(@)]
    /\ flags' = flags \cup (IF ok THEN StaleFlag(s, thr[t].g) ELSE {})
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, gs, maxHanded, takeover>>

\* The caller drops the fenced future.  On DSQL the slot is left, or the
\* connection discarded if a statement was out (conn_slot.rs:83-94).
CancelFenced(t) ==
    LET s == TS(t)  c == CliOf(s)  id == FenId(t, s) IN
    /\ thr[t].op = "fenced"
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "cancelled"]]
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \ {t}]
    /\ slot' = [slot EXCEPT ![c] =
          IF Backend # "dsql" THEN @
          ELSE CASE thr[t].pc \in {"queue", "enter"} -> SlotLeave(@, id)
                 [] thr[t].pc = "conn" -> SlotUnlock(@)
                 [] OTHER -> SlotDiscard(@)]
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* The DSQL connect task (conn_slot.rs:180; dsql.rs:116-165, 269-279)

\* A healthy connect completes ConnectTime after it was spawned.
ConnectDone(c) ==
    /\ slot[c].st = "Connecting" /\ slot[c].conn = "running"
    /\ now >= slot[c].ct0 + ConnectTime
    /\ slot' = [slot EXCEPT ![c] = [@ EXCEPT !.conn = "ok"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, thr, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* Environment faults (brief 3.3).  MC.tla bounds how often each may happen.

\* The store or the network is slow with this request: it stays on the wire
\* until the store processes it or the caller stops waiting.
DelayRequest(s) ==
    /\ req[s].stage = "wire" /\ ~req[s].slow
    /\ req' = [req EXCEPT ![s] = [@ EXCEPT !.slow = TRUE]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* The request was processed but its answer never arrives (lost response;
\* on DSQL: the server goes silent with TCP up).
LoseResponse(s) ==
    /\ req[s].stage = "done"
    /\ req' = [req EXCEPT ![s] = [@ EXCEPT !.stage = "lost"]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE, !.hardFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* DynamoDB rejects a PutItem that meets a TransactWriteItems in progress on
\* the same item with TransactionConflictException; the SDK does not retry
\* it and the adapter reports Unknown (dynamodb.rs:273-278).  Not an injected
\* fault: it follows from the application's own fenced writes.
StoreRejectTxnConflict(s) ==
    /\ Backend = "ddb"
    /\ req[s].kind = "cas" /\ req[s].stage = "wire"
    /\ txn[KeyOf(s)] # {}
    /\ req' = [req EXCEPT ![s] = [@ EXCEPT !.stage = "done", !.res = "unknown",
                                           !.rejected = TRUE]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* Any other definite rejection that is not a failed condition: DynamoDB
\* throttling after the SDK's retries (dynamodb.rs:275-277 -> Unknown); DSQL
\* 40001 or another server error (dsql.rs:608-609), after which the adapter
\* re-reads (dsql.rs:614).
StoreRejectOther(s) ==
    /\ Backend \in {"ddb", "dsql"}
    /\ req[s].kind = "cas" /\ req[s].stage = "wire"
    /\ req' = [req EXCEPT ![s] =
          IF Backend = "dsql"
          THEN [@ EXCEPT !.stage = "wire2", !.rejected = TRUE]
          ELSE [@ EXCEPT !.stage = "done", !.res = "unknown", !.rejected = TRUE]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE, !.hardFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* A read fails with a Transient error (dynamodb.rs:229, 232; dsql.rs:565-566).
StoreFailRead(s) ==
    /\ req[s].kind = "read" /\ req[s].stage = "wire"
    /\ req' = [req EXCEPT ![s] = [@ EXCEPT !.stage = "done", !.res = "transient"]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE, !.hardFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* The (last) attempt is answered with an error the adapter maps to Fatal
\* (FATAL_CODES, dynamodb.rs:38-44, 226-228, 273-275; dsql.rs:189-196).
StoreAnswerFatal(s) ==
    /\ req[s].kind \in {"read", "cas"} /\ req[s].stage = "wire"
    /\ req' = [req EXCEPT ![s] = [@ EXCEPT !.stage = "done", !.res = "fatal"]]
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE, !.hardFault = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, mirror, watch,
                   chan, terminal, thr, slot, maxHanded, takeover, flags>>

\* DynamoDB: one SDK attempt of a PutItem is processed by the service but
\* answered with a retryable error (a 500, a dropped connection); the SDK
\* sends the same request again inside the same send() (dynamodb.rs:261).
SdkAttemptLost(s) ==
    LET k == KeyOf(s)  r == req[s] IN
    /\ Backend = "ddb"
    /\ r.kind = "cas" /\ r.stage = "wire" /\ r.attempts < MaxSdkAttempts
    /\ IF ConditionHolds(r.expect, rec[k])
       THEN /\ rec' = [rec EXCEPT ![k] = r.new]
            /\ orphans' = {o \in orphans : o.k # k}
            /\ req' = [req EXCEPT ![s] = [r EXCEPT !.applied = TRUE, !.attempts = @ + 1]]
            /\ flags' = flags \cup WriteFlags(k, r.new)
       ELSE /\ req' = [req EXCEPT ![s] = [r EXCEPT !.attempts = @ + 1]]
            /\ UNCHANGED <<rec, orphans, flags>>
    /\ gs' = [gs EXCEPT ![s] = [@ EXCEPT !.ownFault = TRUE, !.hardFault = TRUE]]
    /\ UNCHANGED <<now, txn, nseq, active, crashed, core, drv, mirror, watch, chan, terminal,
                   thr, slot, maxHanded, takeover>>

\* A fault injected into a fenced call counts as a fault of that key's own
\* session (NoCrossKeyExpiry is about the other keys).
FencedFault(t) == [gs EXCEPT ![TS(t)] = [@ EXCEPT !.ownFault = TRUE]]

\* DynamoDB: one SDK attempt of a TransactWriteItems takes effect but its
\* answer is a retryable error; the SDK sends it again with the same token.
FencedAttemptLost(t) ==
    LET s == TS(t)  first == ~thr[t].applied /\ Names(s, thr[t].g) IN
    /\ Backend = "ddb"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "commit" /\ thr[t].n < MaxSdkAttempts
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.applied = @ \/ first, !.n = @ + 1]]
    /\ flags' = flags \cup (IF first THEN StaleFlag(s, thr[t].g) ELSE {})
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, slot, maxHanded, takeover>>

\* DynamoDB: the (last) attempt of a fenced call is answered with a code in
\* FATAL_CODES (dynamodb.rs:198-199).
FencedAnswerFatal(t) ==
    LET s == TS(t) IN
    /\ Backend = "ddb"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "commit"
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \ {t}]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Fatal"]]
    /\ flags' = flags \cup (IF thr[t].applied THEN {"FatalAfterApplied"} ELSE {})
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, slot, maxHanded, takeover>>

\* DynamoDB: the transaction is cancelled for a reason other than the
\* condition (a conflicting PutItem, throttling): Retry (dynamodb.rs:194-196).
FencedAnswerRetry(t) ==
    LET s == TS(t) IN
    /\ Backend = "ddb"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "commit" /\ ~thr[t].applied
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \ {t}]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Retry"]]
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, slot, maxHanded, takeover, flags>>

\* DynamoDB: any other error after the SDK's retries: Unknown
\* (dynamodb.rs:200, 204).
FencedAnswerUnknown(t) ==
    LET s == TS(t) IN
    /\ Backend = "ddb"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "commit"
    /\ txn' = [txn EXCEPT ![KeyOf(s)] = @ \ {t}]
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Unknown"]]
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, slot, maxHanded, takeover, flags>>

\* DSQL: the server stops answering a statement or the COMMIT of a fenced
\* transaction while TCP stays up.  Nothing in fenced_inner (dsql.rs:432-449)
\* or with_conn (conn_slot.rs:212) bounds that wait.
WireStall(t) ==
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc \in {"begin", "stmt"} /\ ~thr[t].stalled
    /\ thr' = [thr EXCEPT ![t] = [@ EXCEPT !.stalled = TRUE]]
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, slot, maxHanded, takeover, flags>>

\* DSQL: the server answers a statement of the fenced transaction, before
\* COMMIT, with an error (`?` in dsql.rs:432-447 -> Fenced::BeforeCommit,
\* classified at :458-462): a SQLSTATE in classify's fatal set -> Fatal, any
\* other SQLSTATE -> Retry, a failed connection -> Unknown.  Nothing has
\* applied.  with_conn returned, so the connection stays in the slot
\* (conn_slot.rs:213-215); a failed one is noticed at the next entry (:172-174).
FencedStmtError(t, how) ==
    LET s == TS(t)  c == CliOf(s)  u == SlotUnlock(slot[c]) IN
    /\ Backend = "dsql"
    /\ how \in {"Retry", "Unknown", "Fatal"}
    /\ thr[t].op = "fenced" /\ thr[t].pc \in {"begin", "stmt"} /\ ~thr[t].stalled
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = how]]
    /\ slot' = [slot EXCEPT ![c] = [u EXCEPT !.closed = @ \/ how = "Unknown"]]
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, maxHanded, takeover, flags>>

\* DSQL: the COMMIT is answered with an error that does not say whether the
\* server committed: commit_failure reports Unknown (dsql.rs:225-232, 449,
\* 463).  Either the connection failed (`drop`: it is noticed at the next
\* entry, conn_slot.rs:172-174) or the server sent a SQLSTATE other than
\* 40001 and the fatal set (40003, say) and the connection lives on.  The
\* server committed if the lock row was unchanged (worst case for P3).
FencedCommitError(t, drop) ==
    LET s == TS(t)  c == CliOf(s)  u == SlotUnlock(slot[c])
        ok == rec[KeyOf(s)].version = thr[t].snapv IN
    /\ Backend = "dsql"
    /\ drop \in BOOLEAN
    /\ thr[t].op = "fenced" /\ thr[t].pc = "stmt" /\ ~thr[t].stalled
    /\ thr' = [thr EXCEPT ![t] = [IdleThr EXCEPT !.out = "Unknown"]]
    /\ slot' = [slot EXCEPT ![c] = [u EXCEPT !.closed = @ \/ drop]]
    /\ flags' = flags \cup (IF ok THEN StaleFlag(s, thr[t].g) ELSE {})
    /\ gs' = FencedFault(t)
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, maxHanded, takeover>>

\* DSQL: the connect fails (startup_failure, dsql.rs:159-162, 175-182).
ConnectFail(c) ==
    /\ slot[c].st = "Connecting" /\ slot[c].conn = "running"
    /\ slot' = [slot EXCEPT ![c] = [@ EXCEPT !.conn = "err"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, thr, gs, maxHanded, takeover, flags>>

\* DSQL: the connect stalls after the TCP handshake (SSLRequest, TLS,
\* startup, authentication or the IAM token never answered).  connect_timeout
\* (dsql.rs:141) covers the TCP connect only, so the task never finishes.
ConnectStall(c) ==
    /\ slot[c].st = "Connecting" /\ slot[c].conn = "running"
    /\ slot' = [slot EXCEPT ![c] = [@ EXCEPT !.conn = "stalled"]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, thr, gs, maxHanded, takeover, flags>>

\* DSQL: the server closes an idle connection; the next request notices at
\* entry (conn_slot.rs:172-174).
ServerCloseConn(c) ==
    /\ slot[c].st = "Ready" /\ ~slot[c].closed /\ slot[c].owner = {}
    /\ slot' = [slot EXCEPT ![c] = [@ EXCEPT !.closed = TRUE]]
    /\ UNCHANGED <<now, rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror,
                   watch, chan, terminal, thr, gs, maxHanded, takeover, flags>>

\* The client process crashes: every future and task of it is gone; writes
\* it had on the wire may still land; the record names it until a waiter has
\* seen it unchanged for one lease (P9).
Crash(c) ==
    LET mine(s) == CliOf(s) = c
        gone(t) == thr[t].ss # {} /\ \A s \in thr[t].ss : mine(s)
    IN
    /\ c \notin crashed
    /\ crashed' = crashed \cup {c}
    /\ orphans' = orphans \cup UNION {OrphanOf(<<c, k>>, req[<<c, k>>]) : k \in Key}
    /\ core' = [s \in Sess |-> IF mine(s) THEN IdleState ELSE core[s]]
    /\ drv' = [s \in Sess |-> IF mine(s) THEN NoDrv ELSE drv[s]]
    /\ req' = [s \in Sess |-> IF mine(s) THEN NoReq ELSE req[s]]
    /\ mirror' = [s \in Sess |-> IF mine(s) THEN IdleState ELSE mirror[s]]
    /\ watch' = [s \in Sess |-> IF mine(s) THEN FreshWatch ELSE watch[s]]
    /\ chan' = [s \in Sess |-> IF mine(s) THEN FreshChan ELSE chan[s]]
    /\ terminal' = [s \in Sess |-> IF mine(s) THEN "none" ELSE terminal[s]]
    /\ gs' = [s \in Sess |-> IF mine(s) THEN FreshGs ELSE gs[s]]
    /\ active' = [active EXCEPT ![c] = {}]
    /\ slot' = [slot EXCEPT ![c] = FreshSlot]
    /\ thr' = [t \in Thread |-> IF gone(t) THEN IdleThr ELSE thr[t]]
    /\ txn' = [k \in Key |-> {t \in txn[k] : ~gone(t)}]
    /\ takeover' = [k \in Key |->
          IF drv[<<c, k>>].mode = "hold" /\ Present(rec[k]) /\ rec[k].owner = c
             /\ ~rec[k].released
          THEN [armed |-> TRUE, at |-> now] ELSE takeover[k]]
    /\ UNCHANGED <<now, rec, nseq, maxHanded, flags>>

----------------------------------------------------------------------------
\* Time

\* A timer due at `due` has certainly fired by due + TimerLate.
TimerDue(due) == now >= due + TimerLate

\* Driver s can take a step that does not wait for time.
DrvStepReady(s) ==
    LET d == drv[s]  r == req[s]  c == CliOf(s) IN
    \/ d.pc = "perform" /\ r.stage \in {"done", "fail", "enter"}
    \/ d.pc = "perform" /\ r.stage = "queue" /\ DrvId(s) \in slot[c].owner
    \/ d.pc = "perform" /\ r.stage = "conn" /\ slot[c].conn \in {"ok", "err"}
    \/ d.mode = "hold" /\ d.pc \in {"spawned"} \cup ExitPcs
    \/ d.mode = "hold" /\ d.pc = "outer" /\ chan[s].st = "queued"
    \/ /\ d.mode = "hold" /\ d.pc \in {"perform", "backoff"}
       /\ ~d.reply /\ ~d.closed /\ core[s].st \in {"Renewing", "RenewResolving"}
       /\ chan[s].st = "queued"

\* A timer of driver s is overdue.
DrvTimerDue(s) ==
    LET d == drv[s]  r == req[s] IN
    \/ d.pc = "perform" /\ r.stage \notin {"done", "fail"} /\ TimerDue(d.t0 + RpcTimeout)
    \/ d.pc \in {"backoff", "sleep"} /\ TimerDue(d.until)
    \/ d.mode = "hold" /\ d.pc = "outer" /\ TimerDue(d.nextBeat)

\* A spawned holder task is always polled (await-audit notes, client.rs:987,
\* 1012-1015); an acquire future is polled promptly only if its caller does.
PromptDrv(s) ==
    \/ drv[s].mode = "hold"
    \/ drv[s].mode = "acq" /\ CliOf(s) \in PromptClients

ThrStepReady(t) ==
    /\ thr[t].op # "idle"
    /\ LET s == TS(t)  c == CliOf(s)  p == thr[t].pc  op == thr[t].op IN
       CASE op = "status" -> TRUE
         [] op = "wait_lost" ->
               p # "changed" \/ watch[s].ver # watch[s].seen \/ watch[s].closed
         [] op = "release" ->
               p # "await"
               \/ chan[s].reply \in {"Ok", "NotReleased", "Store", "Internal", "dropped"}
         [] OTHER ->          \* fenced
               CASE p \in {"send", "commit"} -> TRUE
                 [] p = "queue" -> FenId(t, s) \in slot[c].owner
                 [] p = "enter" -> TRUE
                 [] p = "conn" -> slot[c].conn \in {"ok", "err"}
                 [] OTHER -> ~thr[t].stalled

ThrTimerDue(t) ==
    /\ Backend = "dsql"
    /\ thr[t].op = "fenced" /\ thr[t].pc = "queue"
    /\ FenId(t, TS(t)) \notin slot[CliOf(TS(t))].owner
    /\ TimerDue(thr[t].t0 + FencedWait)

\* A poll that is under way ends before the clock moves, whoever owns the
\* future: a request issued with the slot mutex free goes on through
\* with_conn ("enter"), a request that failed locally returns ("fail"), a
\* request left pending by a late poll is dropped by Elapsed, and a fenced
\* call that found the mutex free goes on.  These are not awaits a future
\* can be left parked at.
DrvMidPoll(s) ==
    drv[s].pc = "perform" /\ req[s].stage \in {"enter", "fail", "conn_late", "wire_late"}
ThrMidPoll(t) == thr[t].op = "fenced" /\ thr[t].pc = "enter"

\* Something must happen before the clock moves.
Urgent ==
    \/ \E s \in Sess : DrvMidPoll(s)
    \/ \E t \in Thread : ThrMidPoll(t)
    \/ \E s \in Sess : PromptDrv(s) /\ (DrvStepReady(s) \/ DrvTimerDue(s))
    \/ \E s \in Sess : req[s].stage \in {"wire", "wire2"} /\ ~req[s].slow
    \/ \E c \in Client : /\ slot[c].st = "Connecting" /\ slot[c].conn = "running"
                         /\ now >= slot[c].ct0 + ConnectTime
    \/ \E t \in PromptThreads : ThrStepReady(t) \/ ThrTimerDue(t)
    \* DynamoDB finishes a transaction it has prepared on its own, whether or
    \* not the caller is polled: the window in which a PutItem on the lock item
    \* is rejected does not span time in the model.
    \/ \E t \in Thread : Backend = "ddb" /\ thr[t].op = "fenced" /\ thr[t].pc = "commit"

Tick ==
    /\ now < MaxTime
    /\ ~Urgent
    /\ now' = now + 1
    /\ UNCHANGED <<rec, orphans, txn, nseq, active, crashed, core, drv, req, mirror, watch,
                   chan, terminal, thr, slot, gs, maxHanded, takeover, flags>>

----------------------------------------------------------------------------
\* Specification

Init ==
    /\ now = 0
    /\ rec = [k \in Key |-> NoRec]
    /\ orphans = {}
    /\ txn = [k \in Key |-> {}]
    /\ nseq = [s \in Sess |-> 0]
    /\ active = [c \in Client |-> {}]
    /\ crashed = {}
    /\ core = [s \in Sess |-> IdleState]
    /\ drv = [s \in Sess |-> NoDrv]
    /\ req = [s \in Sess |-> NoReq]
    /\ mirror = [s \in Sess |-> IdleState]
    /\ watch = [s \in Sess |-> FreshWatch]
    /\ chan = [s \in Sess |-> FreshChan]
    /\ terminal = [s \in Sess |-> "none"]
    /\ thr = [t \in Thread |-> IdleThr]
    /\ slot = [c \in Client |-> FreshSlot]
    /\ gs = [s \in Sess |-> FreshGs]
    /\ maxHanded = [k \in Key |-> 0]
    /\ takeover = [k \in Key |-> [armed |-> FALSE, at |-> 0]]
    /\ flags = {}

\* Steps the implementation takes when polled, and the store's own steps.
DriverStep(s) ==
    \/ DrvPerformDone(s) \/ DrvPerformTimeout(s) \/ DrvBackoffDone(s) \/ DrvWake(s)
    \/ SlotProceedDrv(s) \/ SlotConnectedDrv(s)

HolderStep(s) ==
    \/ HolderInit(s) \/ HolderBeat(s) \/ HolderRecvRelease(s)
    \/ HolderRecvReleaseInner(s) \/ HolderExitStep(s)

StoreStep(s) == StoreApply(s) \/ StoreReadBack(s) \/ StoreRejectTxnConflict(s)

\* A caller thread goes on with the call it is in.
ThreadStep(t) ==
    \/ StatusFinish(t)
    \/ WaitLostChanged(t) \/ WaitLostCheck(t) \/ WaitLostStatusWatch(t)
    \/ WaitLostStatusFinish(t)
    \/ ReleasePush(t) \/ ReleaseAwait(t) \/ ReleaseFbWatch(t) \/ ReleaseFbFinish(t)
    \/ ReleaseFbTerminal(t)
    \/ FencedSend(t) \/ FencedCommit(t) \/ FencedMutexTimeout(t) \/ FencedSlotProceed(t)
    \/ FencedSlotConnected(t) \/ FencedTxnLockRow(t) \/ FencedTxnCommit(t)

\* A caller starts a call.
CallStep(t, s) ==
    \/ StatusBegin(t, s) \/ WaitLostBegin(t, s) \/ ReleaseReserve(t, s) \/ FencedCall(t, s)

\* Faults and caller choices that end something early.
FaultStep ==
    \/ \E s \in Sess :
          \/ DelayRequest(s) \/ LoseResponse(s) \/ StoreRejectOther(s) \/ StoreFailRead(s)
          \/ StoreAnswerFatal(s) \/ SdkAttemptLost(s) \/ HolderDies(s)
          \/ CancelAcquire(s) \/ LeaseDrop(s)
    \/ \E t \in Thread :
          \/ FencedAttemptLost(t) \/ FencedAnswerFatal(t) \/ FencedAnswerRetry(t)
          \/ FencedAnswerUnknown(t) \/ WireStall(t) \/ CancelRelease(t) \/ CancelFenced(t)
          \/ \E drop \in BOOLEAN : FencedCommitError(t, drop)
          \/ \E how \in {"Retry", "Unknown", "Fatal"} : FencedStmtError(t, how)
    \/ \E c \in Client : ConnectFail(c) \/ ConnectStall(c) \/ ServerCloseConn(c) \/ Crash(c)

Next ==
    \/ Tick
    \/ \E c \in Client, k \in Key, w \in AcquireWaits : AcquireStart(c, k, w)
    \/ \E s \in Sess : DriverStep(s) \/ HolderStep(s) \/ StoreStep(s)
    \/ \E o \in orphans : OrphanApply(o)
    \/ \E t \in Thread : ThreadStep(t) \/ \E s \in Sess : CallStep(t, s)
    \/ \E c \in Client : ConnectDone(c)
    \/ FaultStep

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
\* Structural invariants

TypeOK ==
    /\ now \in 0..MaxTime
    /\ crashed \subseteq Client
    /\ \A s \in Sess :
          /\ core[s].st \in CoreStates /\ mirror[s].st \in CoreStates
          /\ drv[s].mode \in {"none", "acq", "hold"}
          /\ drv[s].pc \in {"none", "done"} \cup RunPcs \cup ExitPcs
          /\ req[s].kind \in {"none", "read", "cas"}
          /\ req[s].stage \in {"idle", "queue", "enter", "conn", "conn_late", "wire",
                               "wire_late", "wire2", "done", "lost", "fail"}
          /\ watch[s].val \in {"Held", "Lost", "Failed", "Expired", "Released"}
          /\ chan[s].st \in {"empty", "reserved", "queued", "stuck"}
          /\ terminal[s] \in {"none"} \cup FailKinds
    /\ \A t \in Thread :
          /\ thr[t].op \in {"idle", "status", "wait_lost", "release", "fenced"}
          /\ Cardinality(thr[t].ss) <= 1
          /\ (thr[t].op = "idle") <=> (thr[t].ss = {})
    /\ \A c \in Client :
          /\ slot[c].st \in {"Empty", "Connecting", "Ready"}
          /\ slot[c].conn \in {"none", "running", "stalled", "ok", "err"}
          /\ active[c] \subseteq Key

\* The Active set is exactly the keys with an acquire in progress or a Lease
\* (client.rs:646-666).
ClaimConsistent ==
    \A s \in Sess : (KeyOf(s) \in active[CliOf(s)]) <=> (drv[s].mode # "none")

\* While the holder task runs, the mirror is the task's core state
\* (client.rs:1125, 1140).
MirrorMatchesTask ==
    \A s \in Sess :
        drv[s].mode = "hold" /\ drv[s].pc \in RunPcs /\ drv[s].result = "none"
            => mirror[s] = core[s]

\* The slot mutex has one owner; whoever is past the mutex owns it
\* (conn_slot.rs:165-215).
SlotConsistent ==
    \A c \in Client :
        LET sl == slot[c] IN
        /\ Cardinality(sl.owner) <= 1
        /\ (sl.owner = {} => sl.queue = <<>>)
        /\ (sl.st = "Connecting") <=> (sl.conn # "none")
        /\ \A k \in Key :
              Backend = "dsql"
              /\ req[<<c, k>>].stage \in {"enter", "conn", "conn_late", "wire", "wire_late",
                                           "wire2", "done", "lost"}
                  => DrvId(<<c, k>>) \in sl.owner
        /\ (Backend # "dsql" => sl = FreshSlot)

\* The record: the fence is the version of the acquiring write (core:328-336).
RecordOK ==
    \A k \in Key :
        /\ rec[k].fence <= rec[k].version
        /\ (Present(rec[k]) => rec[k].owner \in Client)

\* The driver never sees a command it does not expect (client.rs:822, 1188).
NoInternalError == flags \cap {"AcquireInternal", "HolderInternal"} = {}

----------------------------------------------------------------------------
\* Protocol properties (docs/spec.md section 2)

\* P1: at most one client holds a Lease that is_valid() by its clock.
ValidHolders(k) ==
    {c \in Client : drv[<<c, k>>].mode = "hold" /\ IsValid(mirror[<<c, k>>], now)}
MutualExclusion == \A k \in Key : Cardinality(ValidHolders(k)) <= 1

\* P2: fences handed out as Leases strictly increase per key, and the
\* store's fence never decreases.
FenceMonotonic == flags \cap {"FenceNotMonotonic", "StoreFenceDecreased"} = {}

\* P3: no fenced write of an earlier session applies once a later session
\* has been handed the lock.  (That it applies only while the record names
\* its guard is how FencedCommit / FencedTxnCommit are defined.)
FencedByOwner == "FencedStale" \notin flags

\* P4 (owner_only): a heartbeat or release write, in flight or delayed, that
\* the store would apply is by the client the store names, at its fence.
InFlightCas ==
    {[k |-> KeyOf(s), expect |-> req[s].expect, new |-> req[s].new] :
        s \in {x \in Sess : req[x].kind = "cas"
                               /\ req[x].stage \in {"queue", "enter", "conn", "wire"}}}
    \cup orphans
OwnerOnlyRenewRelease ==
    \A w \in InFlightCas :
        (w.new.released \/ w.new.fence # w.new.version) /\ ConditionHolds(w.expect, rec[w.k])
            => /\ rec[w.k].owner = w.new.owner
               /\ rec[w.k].fence = w.new.fence
               /\ ~rec[w.k].released

\* P5 (holder part): a holder concludes Lost only when the store no longer
\* names its session.
NoSpuriousLoss == "SpuriousLoss" \notin flags

\* acquire returns Ok(Some) only for a lease valid by the local clock at
\* that moment (client.rs:809-813; regression for 7d867d8).  A Lease whose
\* task has not been polled yet was returned in this same instant.
AcquiredIsValid ==
    \A s \in Sess : drv[s].mode = "hold" /\ drv[s].pc = "spawned" => IsValid(mirror[s], now)

\* P8: a polled acquire returns by deadline + rpc_timeout on the local clock
\* (timer lateness comes on top, docs/spec.md:227-228).
AcquireBounded ==
    \A s \in Sess :
        drv[s].mode = "acq" /\ CliOf(s) \in PromptClients
            => now <= core[s].deadline + RpcTimeout + TimerLate

\* acquire returns Ok(None) only after `wait` ran out.  Known to fail
\* (upstream issue #1): regression target, kept apart from new findings.
NoneOnlyAtDeadline == "NoneEarly" \notin flags

\* P9: a lone waiter that keeps trying takes a crashed holder's lock within
\* lease + poll + 2 * rpc_timeout when its requests are answered at once
\* (docs/spec.md:239-247).  The spec itself derives lease + poll + 4 * rpc
\* for answers that take up to rpc_timeout and says the stated bound was not
\* revised (docs/spec.md:269-277): TakeoverBoundComposed checks that one.
P9Bound == Lease + Poll + 2 * RpcTimeout
P9Composed == Lease + Poll + 4 * RpcTimeout
Waiters(k) == {c \in Client : drv[<<c, k>>].mode = "acq"}
TakeoverBound ==
    \A k \in Key : takeover[k].armed =>
        \A c \in Waiters(k) :
            ( /\ Waiters(k) = {c} /\ c \in PromptClients
              /\ ~gs[<<c, k>>].ownFault /\ ~gs[<<c, k>>].hardFault
              /\ core[<<c, k>>].deadline >= takeover[k].at + P9Bound )
                => now <= takeover[k].at + P9Bound
TakeoverBoundComposed ==
    \A k \in Key : takeover[k].armed =>
        \A c \in Waiters(k) :
            ( /\ Waiters(k) = {c} /\ c \in PromptClients
              /\ ~gs[<<c, k>>].hardFault
              /\ core[<<c, k>>].deadline >= takeover[k].at + P9Composed )
                => now <= takeover[k].at + P9Composed

----------------------------------------------------------------------------
\* What the Lease API tells its callers (README "Using it"; Scenario 1)

\* Once any thread has read a status other than Held, guard() is None and
\* is_valid() is false (README: the guard "is None once the session is over
\* (lost, failed or released)").  guard() and is_valid() are single reads of
\* the mirror (client.rs:956-971), so this is a state predicate.
GuardGoneAfterHeld ==
    \A s \in Sess :
        LeaseLive(s) /\ gs[s].first # "none"
            => ~HasFence(mirror[s]) /\ ~IsValid(mirror[s], now)

\* The first status other than Held that a call returns is what every later
\* call returns.
StatusStable == "StatusUnstable" \notin flags

\* status() never reports Failed("the lease's renewal task stopped") for a
\* task that did report its own status (client.rs:973-975).
StatusMatchesReport == "FailedForReported" \notin flags

\* wait_lost() never returns Held (client.rs:984 "Waits until the status
\* changes from Held").
WaitLostNeverHeld == "WaitLostHeld" \notin flags

\* release() returns Error::Internal only if the core returned a command the
\* driver did not expect (README "Errors").
ReleaseErrorMatchesEnd == "ReleaseInternal" \notin flags

\* release() returns what the session's end calls for (client.rs:995-1009).
ReleaseResultMatchesEnd == "ReleaseMismatch" \notin flags

\* No release request is ever pushed into a channel whose receiver has
\* already drained: nobody will read it or drop it (the safety face of
\* ReleaseTerminates).
ReleaseNotStuck == \A s \in Sess : chan[s].st # "stuck"

\* release() returns Ok only if the session ended as Lost or its release
\* write was sent (client.rs:1004-1005).  Observation only: release is
\* documented best-effort.
ReleaseOkMeansAttempted == "ReleaseOkNotSent" \notin flags

----------------------------------------------------------------------------
\* Sessions that end although the store answers (Scenarios 2, 3, 4)

\* A session ends Expired (or NotReleased) only if, since its lease start,
\* some request of it timed out, could not be sent, or got a transient
\* error.  A store that answers every request definitely does not end it.
ExpiredOnlyIfUnanswered == "ExpiredAnswered" \notin flags

\* ... and only if a request of it failed within the last heartbeat period
\* plus one rpc_timeout (README "Retries and load": a failed read is retried
\* within the heartbeat period).
ExpiredOnlyIfRecentFailure == "ExpiredNoRecentFailure" \notin flags

\* With a healthy store, no lease ends Expired unless a fault hit a request
\* of that same session (one key's trouble does not end another key's lease).
NoCrossKeyExpiry == "CrossKeyExpiry" \notin flags

\* A renewal answered within its timeout extends the lease before it lapses
\* (README "Configuration"), when no request failed since the lease start.
RenewalAnsweredExtends == "RenewalLate" \notin flags

\* The heartbeat after one that went out overdue (an earlier one was still
\* being resolved) is sent no less than a period later (README "Retries and
\* load": "the overdue one goes out at once, and the next a period later";
\* client.rs:1100-1108).  Gaps shortened by a late timer alone are not counted.
BeatSpacing == "BeatTooSoon" \notin flags

----------------------------------------------------------------------------
\* Definite outcomes (docs/spec.md 1.3; Scenario 5)

\* A reported Fatal or Conflict means no attempt of that call applied.  A
\* Conflict that carries the call's own write is the A8 case (the core
\* resolves it by the writer nonce) and is not counted; neither is a Conflict
\* on a release write, which the core treats like any other answer.
\* Fatal after an applied attempt is upstream issue #2 (known).
DefiniteMeansDefinite == flags \cap {"FatalAfterApplied", "DefiniteNotDefinite"} = {}
DefiniteExceptKnownFatal == "DefiniteNotDefinite" \notin flags

----------------------------------------------------------------------------
\* Liveness (checked under the fairness MC.tla states)

\* A release() call that is polled eventually returns.
ReleaseTerminates ==
    \A t \in Thread : (thr[t].op = "release") ~> (thr[t].op # "release")

\* A polled fenced call returns.
FencedTerminates ==
    \A t \in Thread : (thr[t].op = "fenced") ~> (thr[t].op # "fenced")

\* A connect in the slot finishes, so that the next request can use it or
\* start another (conn_slot.rs:175-204).
SlotRecovers ==
    \A c \in Client :
        (slot[c].st = "Connecting")
            ~> (slot[c].st # "Connecting" \/ slot[c].conn \in {"ok", "err"})

----------------------------------------------------------------------------
\* A bound for checking this module on its own (base.cfg): every Cas draws a
\* nonce, so bounding the nonces bounds the writes.  MC.tla bounds the
\* workload and the faults with counters instead.
BaseBound == \A s \in Sess : nseq[s] <= 2

=============================================================================
