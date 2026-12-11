-------------------------------- MODULE base --------------------------------
(***************************************************************************)
(* lease-client @ e45b920 (marcbrooker/lease-client): the async driver    *)
(* (crates/lock-client/src/client.rs), the DynamoDB adapter (dynamodb.rs),*)
(* the Store contract and settle_cas (store.rs), and the sans-IO core      *)
(* (LeaseCore.tla, a transcription of crates/lock-core/src/lib.rs), with  *)
(* DynamoDB and the AWS SDK's attempt loop as the environment.             *)
(*                                                                         *)
(* Category A (clients and one linearizable store exchanging requests     *)
(* whose outcomes can be lost, late, retried or ambiguous) with the        *)
(* brief's task-level overlay for the driver: the acquire future, the      *)
(* holder task, the release handshake, Lease::drop + abort, and teardown   *)
(* (abort, panic, runtime shutdown).                                       *)
(*                                                                         *)
(* Time: integer ticks on one clock every client reads (A1 with rho = 0,   *)
(* delta = 0, the brief's "exact integer time"). Sub-tick waits (the first *)
(* retry_backoff steps, the 10/20/40/80 ms conflict resend sleeps of       *)
(* dynamodb.rs:392, SDK retry backoff, the 1 ms floors of sleep_until) are *)
(* zero-tick steps. Tick is disabled while work the runtime does at once  *)
(* is pending (Urgent): an undelayed request in the network, a running     *)
(* transaction, a ready task step, a due timeout.                          *)
(*                                                                         *)
(* Every action names the function it models and cites file:line.          *)
(* Paths: client.rs, dynamodb.rs, store.rs are crates/lock-client/src/*;   *)
(* lib.rs is crates/lock-core/src/lib.rs; SDK paths are in the cargo       *)
(* registry (aws-sdk-dynamodb-1.140.0, aws-smithy-runtime-1.16.4,          *)
(* aws-runtime-1.10.4); tokio is 1.54.1.                                   *)
(***************************************************************************)
EXTENDS LeaseCore, FiniteSets, TLC

CONSTANTS
    Client,           \* owner ids of the LockClients, one per process (client.rs:686-688)
    Key,              \* lock keys
    NoKey,            \* model value: "no key"
    Sess,             \* session ids 1..n: one acquire call and, if it hands out a Lease, its holder task
    SessClient,       \* [Sess -> Client]
    SessKey,          \* [Sess -> Key]
    Write,            \* the application's logical fenced writes, 1..n
    WriteSess,        \* [Write -> Sess]: the Lease whose guard() the application uses for it
    RPC,              \* Config.rpc_timeout (client.rs:58-60)
    PERIOD,           \* Config.heartbeat_period (client.rs:54-57); POLL = PERIOD (lib.rs:860)
    WAIT,             \* the `wait` argument of LockClient::acquire (client.rs:798)
    FTIMEOUT,         \* DynamoStore.fenced_timeout (dynamodb.rs:84, 142, 164-172)
    MaxAttempts,      \* the SDK client's max_attempts (retries included)
    CONFLICT_RETRIES, \* dynamodb.rs:89 (= 4)
    MaxCalls,         \* bound on store calls (call ids 1..MaxCalls)
    MaxAppTries,      \* fenced calls the application makes for one logical write
    ForkShared        \* TRUE: the workers were forked after the parent used fastrand
                      \* (built an SDK client), so their SDK token streams are equal (D-3)

VARIABLES
    now,       \* the clock (ticks)
    rec,       \* [Key -> Record]: DynamoDB lock items (StoredRecord.record; lease_ms is A2-equal)
    txn,       \* [Key -> SUBSET Msg]: TransactWriteItems in progress that include the lock item
    net,       \* SUBSET Msg: SDK attempts transmitted and not yet processed by DynamoDB
    idem,      \* SUBSET IdemEntry: DynamoDB's ClientRequestToken table
    applied,   \* [Write -> Nat]: how many times each logical write's items were applied
    calls,     \* [CallId -> CallRec]: every store call (read, cas, fenced) and its attempts
    nCalls,    \* call ids in use
    nonceCtr,  \* the last nonce drawn (OsRng, 63-bit: modelled as unique)
    cs,        \* [Sess -> State]: the core state (acquire's `s`, then Shared.state)
    acq,       \* [Sess -> AcqRec]: the LockClient::acquire future
    hd,        \* [Sess -> HdRec]: holder_task
    lz,        \* [Sess -> LzRec]: Lease, Shared, the release channel, reply oneshot, watch, JoinHandle
    rl,        \* [Sess -> RlRec]: the Lease::release future
    claim,     \* [Client -> [Key -> Sess \cup {0}]]: LockClient.active (Claim, client.rs:655-675)
    rtDown,    \* [Client -> BOOLEAN]: the client's runtime was shut down
    tok,       \* [Client -> [seed, idx]]: the SDK client's idempotency-token stream
    app,       \* [Write -> AppRec]: the application's fenced writes and their recovery
    ob,        \* [Sess -> ObRec]: history for the per-session invariants
    bad,       \* transition-level property violations (flags)
    hk         \* [Key -> [maxHanded, lastFenced]]: per-key history (P2, P3)

vars == <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
          lz, rl, claim, rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* Data                                                                    *)
(***************************************************************************)
CallId == 1..MaxCalls
Token  == (Client \cup {0}) \X (0..MaxCalls)
Msg    == [cid : CallId, sdk : 0..CONFLICT_RETRIES, att : 1..MaxAttempts, late : BOOLEAN]

\* Client-visible answers of one SDK attempt.
\*  Rec: GetItem item; Applied: 200; CCF: ConditionalCheckFailedException with ALL_OLD;
\*  TCE: TransactionConflictException (PutItem, not retried: put_item.rs:478-480);
\*  CancelCCF / CancelConflict: TransactionCanceledException whose first reason is
\*  ConditionalCheckFailed / TransactionConflict; InProgress: TransactionInProgressException
\*  (a throttling error, retried: aws-runtime classifiers.rs:29-44); Mismatch:
\*  IdempotentParameterMismatchException (400, not retried); Throttle / S500: retried
\*  service errors; Transport: dispatch, timeout or response error (retried);
\*  FatalCode: a code in FATAL_CODES (dynamodb.rs:92-98); Construct: ConstructionFailure.
AnsTags == {"none", "Rec", "Applied", "CCF", "TCE", "CancelCCF", "CancelConflict",
            "InProgress", "Mismatch", "Throttle", "S500", "Transport", "FatalCode", "Construct"}
RetryableAns == {"Throttle", "S500", "Transport", "InProgress"}
\* Answers that say nothing definite about the request: "the store was unreachable"
IndefAns == {"Throttle", "S500", "Transport", "InProgress"}
MkAns(t, r) == [t |-> t, r |-> r]
NoAns == MkAns("none", NoRec)
OutTags == {"none", "Ok", "Fatal", "Transient", "Conflict", "Unknown", "Applied", "Rejected", "Retry",
            "cut"}   \* cut: the driver's rpc_timeout fired (Err(Elapsed))
MkOut(t, r) == [t |-> t, r |-> r]
NoOut == MkOut("none", NoRec)

CallSt == {"none", "inflight", "answered", "resend", "done", "cut", "abandoned"}
NoCall == [kind |-> "none", role |-> "none", sess |-> 0, key |-> NoKey, cl |-> 0,
           expect |-> 0, new |-> NoRec, gOwner |-> 0, gFence |-> 0, wid |-> 0, tk |-> <<0, 0>>,
           sdk |-> 0, att |-> 0, st |-> "none", ans |-> NoAns, out |-> NoOut,
           sentAt |-> 0, took |-> FALSE, xmit |-> FALSE, indef |-> FALSE]
\* took: some attempt of the call took effect (the truth, for the adapter contract)
\* xmit: some attempt was transmitted; indef: some attempt had an indefinite answer or was cut

AcqInit == [pc |-> "idle", dl |-> 0, cid |-> 0, until |-> 0, starved |-> FALSE, res |-> "none"]
HdInit  == [pc |-> "none", nb |-> 0, cid |-> 0, until |-> 0, closed |-> FALSE,
            aw |-> FALSE, endc |-> "none"]
\* aw ("abort window"): after Lease::drop / shutdown asked to abort, the holder may still
\* run until its current poll returns Pending (Shared::dropped doc, client.rs:886-890).
LzInit  == [handed |-> FALSE, status |-> "Held", terminal |-> "none", dropped |-> FALSE,
            abortReq |-> FALSE, joinDone |-> FALSE, txAlive |-> FALSE, rxAlive |-> FALSE,
            chan |-> "empty", replyTx |-> "none", replyVal |-> "none"]
\* chan: the mpsc(1) release channel's content; replyTx: release's oneshot sender:
\*   "chan" in the channel, "holder" taken into `reply` (client.rs:1130), "sent",
\*   "dropped", or "orphan" (pushed after the receiver was dropped and drained: issue #5)
RlInit  == [pc |-> "none", res |-> "none"]
ObInit  == [handAt |-> -1, handLs |-> -1, retAt |-> -1, everStarved |-> FALSE,
            wad |-> 0, relSent |-> FALSE, relApplied |-> FALSE, lost |-> FALSE,
            noAns |-> FALSE, fails |-> 0, lateOk |-> FALSE, expAns |-> FALSE,
            expEarly |-> FALSE]
BadInit == [p2 |-> FALSE, p3 |-> FALSE, p4 |-> FALSE, p5 |-> FALSE,
            adapter |-> FALSE, noXmit |-> FALSE, honest |-> FALSE]

-----------------------------------------------------------------------------
(***************************************************************************)
(* Helpers                                                                 *)
(***************************************************************************)
NewMsg(cid) == [cid |-> cid, sdk |-> 0, att |-> 1, late |-> FALSE]

\* A store call the driver starts in perform (client.rs:572-607): its first attempt is
\* transmitted on the first poll (Attempts counts 1 in read_before_attempt,
\* dynamodb.rs:67-75, orchestrator.rs:484) and takes effect only later (README.md:1076-1078).
DriverCallRec(kind, role, i, ex, new) ==
    [NoCall EXCEPT !.kind = kind, !.role = role, !.sess = i, !.key = SessKey[i],
                   !.cl = SessClient[i], !.expect = ex, !.new = new, !.att = 1,
                   !.st = "inflight", !.sentAt = now, !.xmit = TRUE]

\* DynamoStore::fenced (dynamodb.rs:204-245): ConditionCheck owner/fence/not released on the
\* lock item plus the application's items; the SDK sets a ClientRequestToken from the
\* client's token provider because none is set (transact_write_items.rs:73-78).
FencedCallRec(w, i, fe, tk) ==
    [NoCall EXCEPT !.kind = "fenced", !.role = "app", !.sess = i, !.key = SessKey[i],
                   !.cl = SessClient[i], !.gOwner = SessClient[i], !.gFence = fe,
                   !.wid = w, !.tk = tk, !.att = 1, !.st = "inflight", !.sentAt = now,
                   !.xmit = TRUE]

\* client.rs:490-501 Driver::step draws a fresh nonce on every step; only a step that
\* sends a write uses it (lib.rs:337, 485, 415), so the counter advances only then.
NonceAfter(cmd) == IF cmd.tag = "Cas" THEN nonceCtr + 1 ELSE nonceCtr

\* client.rs:356-366 Clock::sleep_until: at least 1 ms; a wake time not in the future
\* (the deadline, wake_at's clamp) ends one tick later.
SleepWake(t) == IF t > now THEN t ELSE now + 1

\* client.rs:637-653 give_up_at (-1 = None)
GiveUpAt(s) ==
    IF s.tag \in {"Reading", "Waiting", "Writing", "Resolving"} THEN s.deadline
    ELSE IF s.tag \in {"Renewing", "RenewResolving"} THEN s.ls + HOLD
    ELSE -1

\* client.rs:539-564 Driver::backoff. The retry budget and jitter (client.rs:443-483, 553)
\* are abstracted to any delay in 0..PERIOD ticks (cap = max(retry_backoff, poll)); a
\* delay of 0 ticks is a sub-tick sleep. Capped at deadline + 1 (:559); past the
\* deadline it returns at once (:557, handled by the callers).
BackoffChoices(d) ==
    IF d = -1 THEN {now + b : b \in 0..PERIOD}
    ELSE {Min(now + b, d + 1) : b \in 0..PERIOD}

\* the request ids the core tracks in state s (cur and pending)
Tracked(s) == {s.cur.nonce, s.pending.nonce} \ {0}

\* the attempt the call is waiting for
CurrentAttempt(m) ==
    LET c == calls[m.cid] IN c.st = "inflight" /\ c.sdk = m.sdk /\ c.att = m.att

\* a transmitted attempt of the call that can still take effect
ZombieOf(cid) == (\E m \in net : m.cid = cid) \/ (\E k \in Key : \E m \in txn[k] : m.cid = cid)

\* The holder may take a step: no abort was asked, or its current poll is still running
\* (abort takes effect when the poll returns, client.rs:886-890), or it is between two
\* awaits (no await between the dropped check and the step, or inside the End code).
MayRun(i) ==
    \/ ~lz[i].abortReq
    \/ hd[i].aw
    \/ hd[i].pc \in {"renewChk", "endA", "endB"}

\* the outer select (client.rs:1138-1159) has a ready branch
OuterReadyWith(i, nb, chan, txAlive) ==
    now >= nb \/ chan = "req" \/ (chan = "empty" /\ ~txAlive)
OuterReady(i) == OuterReadyWith(i, hd[i].nb, lz[i].chan, lz[i].txAlive)

\* a store call whose resend condition holds: TransactionConflictException on a single
\* attempt with fewer than CONFLICT_RETRIES resends (dynamodb.rs:388-390)
ResendDue(c) ==
    c.kind = "cas" /\ c.ans.t = "TCE" /\ c.att = 1 /\ c.sdk < CONFLICT_RETRIES

\* the call's timeout (client.rs:573, 591: rpc_timeout; dynamodb.rs:249: fenced_timeout)
CutDue(cid) ==
    LET c == calls[cid] IN
    IF c.kind = "fenced" THEN now >= c.sentAt + FTIMEOUT ELSE now >= c.sentAt + RPC

\* The awaiting process gets a result from the call: the SDK returned (an answered
\* attempt the SDK does not retry, or one it could retry but stops on: the retry quota)
\* and the adapter settled it, or the timeout fired while the call waits (tokio's Timeout
\* polls the inner future first, so an answered call is never cut).
CallReady(cid) ==
    LET c == calls[cid] IN
    \/ c.st = "answered" /\ ~ResendDue(c)
    \/ c.st \in {"inflight", "resend"} /\ CutDue(cid)

\* the perform branch of the inner select (client.rs:1176-1178) is ready
PerformReady(i) ==
    \/ hd[i].pc = "callWait" /\ CallReady(hd[i].cid)
    \/ hd[i].pc = "backoffWait" /\ now >= hd[i].until

\* the release branch of the inner select (client.rs:1179) is ready, for a holder at await
\* `pc` in core state `cst` with the `closed` flag and the Lease/channel record `lzi`
InnerRecvReadyWith(pc, cst, closed, lzi) ==
    /\ pc \in {"callWait", "backoffWait"}
    /\ lzi.replyTx # "holder" /\ ~closed
    /\ cst.tag \in {"Renewing", "RenewResolving"}              \* heartbeat_out (client.rs:1100-1104)
    /\ (lzi.chan = "req" \/ (lzi.chan = "empty" /\ ~lzi.txAlive))
InnerRecvReady(i) == InnerRecvReadyWith(hd[i].pc, cs[i], hd[i].closed, lz[i])

\* the holder task is being polled: something it awaits is ready, or it is mid-segment
HolderPollable(i) ==
    \/ hd[i].pc \in {"init", "renewChk", "endA", "endB"}
    \/ hd[i].pc = "outer" /\ OuterReady(i)
    \/ hd[i].pc = "callWait" /\ (calls[hd[i].cid].st \in {"answered", "resend"}
                                 \/ CallReady(hd[i].cid) \/ InnerRecvReady(i))
    \/ hd[i].pc = "backoffWait" /\ (now >= hd[i].until \/ InnerRecvReady(i))

\* When abort() is called (Lease::drop, client.rs:1091-1096, or runtime shutdown) a task
\* that is mid-segment finishes the segment; one that is ready may or may not be in a
\* poll already; an idle one is cancelled before it runs again.
AbortWinChoices(i) ==
    IF hd[i].pc \in {"renewChk", "endA", "endB"} THEN {TRUE}
    ELSE IF hd[i].pc \notin {"none", "gone"} /\ HolderPollable(i) THEN {TRUE, FALSE}
    ELSE {FALSE}

\* the process that polls call cid may run
OwnerMayRun(cid) ==
    LET c == calls[cid]
        i == c.sess
    IN CASE c.role = "acq"    -> acq[i].pc = "callWait" /\ acq[i].cid = cid /\ ~acq[i].starved
         [] c.role = "holder" -> hd[i].pc = "callWait" /\ hd[i].cid = cid /\ MayRun(i)
         [] c.role = "app"    -> TRUE
         [] OTHER             -> FALSE

\* A call that goes Pending again (an SDK retry, a conflict resend) makes `perform` Pending;
\* the inner select (client.rs:1176-1191) then polls its release branch in the same poll, so
\* the holder's poll goes on if that branch is ready (it handles it, HolderInnerRecv) and
\* ends otherwise. (Trace x01: the conflict sleep, then the closed channel, then the abort.)
HdAfterPending(cid) ==
    IF calls[cid].role = "holder"
    THEN [hd EXCEPT ![calls[cid].sess].aw = @ /\ InnerRecvReady(calls[cid].sess)]
    ELSE hd

\* the holder future is dropped (return, abort, panic, shutdown): release_rx is dropped,
\* which closes and drains the channel (tokio chan.rs Rx::drop), dropping a queued
\* request's reply sender; an unsent `reply` is dropped (client.rs:1109-1240).
DroppedLz(i) ==
    [lz EXCEPT ![i].rxAlive = FALSE,
               ![i].chan = IF @ = "req" THEN "empty" ELSE @,
               ![i].replyTx = IF @ \in {"chan", "holder"} THEN "dropped" ELSE @]

\* a dropped future drops its store call: the SDK future goes, attempts in flight remain
AbandonCall(cid) ==
    IF cid # 0 /\ calls[cid].st \notin {"done", "cut"}
    THEN [calls EXCEPT ![cid].st = "abandoned"] ELSE calls

\* Drop for Lease (client.rs:1091-1096): dropped := true, abort(); then its fields drop in
\* declaration order (client.rs:922-932): release_tx (closes the channel for recv) ...
\* _claim (frees the key, client.rs:665-674).
LeaseDropLz(lzb, i) ==
    [lzb EXCEPT ![i].dropped = TRUE, ![i].abortReq = TRUE, ![i].txAlive = FALSE]
FreeClaim(i) ==
    [claim EXCEPT ![SessClient[i]][SessKey[i]] = IF @ = i THEN 0 ELSE @]

\* calls of session i's acquire sent at or after t (the hold window of a lease that
\* starts at t) that had no definite answer, and that ended Unknown / failed
AcqIndefSince(i, t) ==
    \E cid \in 1..nCalls : /\ calls[cid].sess = i /\ calls[cid].role = "acq"
                           /\ calls[cid].sentAt >= t /\ calls[cid].indef
AcqFailsSince(i, t) ==
    Cardinality({cid \in 1..nCalls :
                    /\ calls[cid].sess = i /\ calls[cid].role = "acq"
                    /\ calls[cid].sentAt >= t
                    /\ (calls[cid].st = "cut" \/ calls[cid].out.t \in {"Unknown", "Transient"})})

\* P5 (spec P5, lib.rs:201-238): a step on a record written by a request the core
\* tracks must keep the lock; a step that concludes Lost must not leave the store
\* holding such a write.
P5Breach(i, s, ev, s2, cmd) ==
    LET me == SessClient[i]
        k  == SessKey[i]
    IN \/ /\ ev.tag \in {"CasConflict", "ReadDone"} /\ ~IsAbsent(ev.rec)
          /\ \E n \in Tracked(s) : ev.rec.owner = me /\ ~ev.rec.released /\ ev.rec.writer = n
          /\ s2.tag \notin HolderTags \cup {"Releasing"}
       \/ /\ cmd.tag = "Lost"
          /\ ~IsAbsent(rec[k]) /\ rec[k].owner = me /\ rec[k].writer \in Tracked(s)

EndCode(cmd) ==
    IF cmd.tag \in {"Lost", "Released", "Expired", "NotReleased"} THEN cmd.tag ELSE "Internal"

\* release's result from a reply / from the terminal error (client.rs:1056-1076)
ErrRes(e) ==
    CASE e = "Ok" -> "Ok"
      [] e = "NotReleased" -> "ErrNotReleased"
      [] e = "Store" -> "ErrStore"
      [] e = "Internal" -> "ErrInternal"

-----------------------------------------------------------------------------
(***************************************************************************)
(* Init                                                                    *)
(***************************************************************************)
Init ==
    /\ now = 0
    /\ rec = [k \in Key |-> NoRec]
    /\ txn = [k \in Key |-> {}]
    /\ net = {}
    /\ idem = {}
    /\ applied = [w \in Write |-> 0]
    /\ calls = [c \in CallId |-> NoCall]
    /\ nCalls = 0
    /\ nonceCtr = 0
    /\ cs = [i \in Sess |-> Idle]
    /\ acq = [i \in Sess |-> AcqInit]
    /\ hd = [i \in Sess |-> HdInit]
    /\ lz = [i \in Sess |-> LzInit]
    /\ rl = [i \in Sess |-> RlInit]
    /\ claim = [c \in Client |-> [k \in Key |-> 0]]
    /\ rtDown = [c \in Client |-> FALSE]
    \* aws-sdk-dynamodb config.rs:1462-1467 + idempotency_token.rs:84-87: the provider is
    \* fastrand::Rng::new(), forked from the thread-local fastrand state, which fork copies
    \* (fastrand global_rng.rs:25-32, 203-213). ForkShared: every worker's stream is equal.
    /\ tok = [c \in Client |-> [seed |-> IF ForkShared THEN 0 ELSE c, idx |-> 0]]
    /\ app = [w \in Write |-> [pc |-> "idle", cid |-> 0, tries |-> 0]]
    /\ ob = [i \in Sess |-> ObInit]
    /\ bad = BadInit
    /\ hk = [k \in Key |-> [maxHanded |-> 0, lastFenced |-> 0]]

-----------------------------------------------------------------------------
(***************************************************************************)
(* The adapter's outcome (dynamodb.rs) and the spec 1.4 checks            *)
(***************************************************************************)

\* read (dynamodb.rs:320-344)
ReadOutcome(a) ==
    CASE a.t = "Rec" -> MkOut("Ok", a.r)                                  \* :331-334
      [] a.t \in {"FatalCode", "Construct"} -> MkOut("Fatal", NoRec)      \* :336-338, :341
      [] OTHER -> MkOut("Transient", NoRec)                               \* :339, :342

\* cas (dynamodb.rs:397-439) + settle_cas (store.rs:140-170) + cas_outcome (lib.rs:987-1012)
CasOutcomeOf(c) ==
    LET a == c.ans
        certain == Settle(c.att, "NotApplied") = "NotApplied"              \* :399 not_applied_holds
        wr == CASE a.t = "Applied" -> [t |-> "Applied", certain |-> FALSE]            \* :411
                [] a.t = "CCF" -> [t |-> "NotApplied", certain |-> certain]           \* :415-425
                [] a.t = "FatalCode" /\ certain -> [t |-> "Fatal", certain |-> FALSE] \* :427-429
                [] a.t = "Construct" -> [t |-> "Fatal", certain |-> FALSE]            \* :436
                [] OTHER -> [t |-> "Unknown", certain |-> FALSE]                      \* :432, :437
        rd == IF a.t = "CCF" THEN [t |-> "Record", rec |-> a.r]           \* settle_cas :147-151
              ELSE [t |-> "Transient", rec |-> NoRec]
        v  == CasOutcomeV(c.expect, wr, rd)
    IN MkOut(v, IF v = "Conflict" THEN a.r ELSE NoRec)

\* fenced_outcome (dynamodb.rs:279-316) and the settle step (dynamodb.rs:258-276)
FencedRaw(a) ==
    CASE a.t = "Applied" -> "Applied"                                     \* :290
      [] a.t = "CancelCCF" -> "Rejected"                                  \* :301-302
      [] a.t = "CancelConflict" -> "Retry"                                \* :304-306
      [] a.t = "FatalCode" -> "Fatal"                                     \* :309
      [] a.t = "Construct" -> "Fatal"                                     \* :313
      [] OTHER -> "Unknown"                                               \* :310, :314
FencedSettled(c) ==
    LET o == FencedRaw(c.ans)
        holds == Settle(c.att, "NotApplied") = "NotApplied"               \* Attempts::not_applied_holds
    IN IF o \in {"Rejected", "Fatal", "Retry"} /\ ~holds THEN "Unknown" ELSE o   \* :262-275

OutcomeOf(c) ==
    CASE c.kind = "read"   -> ReadOutcome(c.ans)
      [] c.kind = "cas"    -> CasOutcomeOf(c)
      [] c.kind = "fenced" -> MkOut(FencedSettled(c), NoRec)

\* spec 1.4's table (docs/spec.md:122-131; store.rs:28-59), checked when the adapter
\* returns: a definite "not applied" needs no attempt applied and none still able to.
\* (A zombie that applies after the outcome is caught in CasApplyHist / CommitHist.)
AdapterOk(cid, c, out) ==
    /\ c.kind = "cas" =>
         /\ out.t = "Ok" => c.took
         /\ out.t = "Fatal" => (~c.took /\ ~ZombieOf(cid))
         /\ out.t = "Conflict" => /\ ~ConditionHolds(c.expect, out.r)
                                  /\ c.took => out.r.version >= c.new.version
    /\ c.kind = "fenced" =>
         /\ out.t = "Applied" => c.took
         /\ out.t \in {"Rejected", "Retry", "Fatal"} => (~c.took /\ ~ZombieOf(cid))

\* store.rs:44-59: Applied = this call's writes were applied; Unknown = they may have been.
\* A call that sent nothing (0 attempts), or whose single attempt was refused as another
\* request's token (IdempotentParameterMismatch), certainly was not applied.
HonestOk(cid, c, out) ==
    c.kind = "fenced" =>
        /\ out.t = "Applied" => c.took
        /\ out.t = "Unknown" =>
             ~(/\ ~c.took /\ ~ZombieOf(cid)
               /\ (c.att = 0 \/ (c.att = 1 /\ c.ans.t = "Mismatch")))

\* The result the awaiting process gets from a ready call (CallReady), in the same poll:
\* the SDK returned and the adapter settled the outcome, or the timeout fired. Records
\* the outcome in the call and checks the adapter contract. `out.t` is "cut" for a driver
\* call whose rpc_timeout fired (Err(Elapsed), client.rs:579, 601) and "Unknown" for a
\* fenced call whose fenced_timeout fired (dynamodb.rs:249-256).
Finish(cid) ==
    LET c == calls[cid] IN
    IF c.st = "answered"
    THEN LET out == OutcomeOf(c) IN
         [calls2 |-> [calls EXCEPT ![cid].st = "done", ![cid].out = out],
          bad2 |-> [bad EXCEPT
                      !.adapter = @ \/ ~AdapterOk(cid, c, out),
                      !.noXmit = @ \/ (c.kind # "read" /\ out.t = "Unknown" /\ ~c.xmit),
                      !.honest = @ \/ ~HonestOk(cid, c, out)],
          out |-> out, indef |-> c.indef]
    ELSE LET out == MkOut(IF c.kind = "fenced" THEN "Unknown" ELSE "cut", NoRec) IN
         [calls2 |-> [calls EXCEPT ![cid].st = "cut", ![cid].out = out, ![cid].indef = TRUE],
          bad2 |-> bad, out |-> out, indef |-> TRUE]

-----------------------------------------------------------------------------
(***************************************************************************)
(* LockClient::acquire (client.rs:798-846) and Driver::drive / perform      *)
(* (client.rs:566-634) as the acquire future runs them. One action per     *)
(* atomic segment: the answer of the awaited store call (or timer), the    *)
(* core step, and the start of the next command, with no await between.    *)
(***************************************************************************)

\* After the step (s2, cmd) of session i's drive: perform cmd, or end the drive and run
\* acquire's dead-on-arrival check and hand-out. `claim0`/`calls0`/`ob0`/`bad0` carry
\* updates the caller already made in the same segment.
AcqAfterStep(i, dl, s2, cmd, claim0, calls0, ob0, bad0) ==
    LET c   == SessClient[i]
        k   == SessKey[i]
        io  == cmd.tag \in {"Read", "Cas", "SleepUntil"}            \* perform does I/O (:572-611)
        acquired == cmd.tag = "Acquired"
        dead == acquired /\ ~IsValid(s2, now)                         \* :825-826 (16aea01, 7d867d8)
        restart == dead /\ now < dl                                   \* :828-830 continue
        rst  == Step(c, Idle, EvAcquire(dl), now, NonceAfter(cmd) + 1) \* drive(Idle, Acquire) again (:812-814)
        s3   == IF restart THEN rst[1] ELSE s2
        cmd3 == IF restart THEN rst[2] ELSE cmd
        newCall == cmd3.tag \in {"Read", "Cas"}
        cid  == nCalls + 1
        handOut == acquired /\ ~dead                                  \* :835-842 Lease::start
        ret  == ~io /\ ~restart                                       \* acquire returns
        res  == IF handOut THEN "lease"
                ELSE IF dead \/ cmd.tag = "NotAcquired" THEN "none"   \* :831, :843
                ELSE "err"                                            \* :844 Error::Internal
        ls   == LeaseStart(s2)
    IN
    /\ newCall => nCalls < MaxCalls
    /\ cs' = [cs EXCEPT ![i] = IF ret /\ ~handOut THEN Idle ELSE s3]
    /\ nonceCtr' = NonceAfter(cmd)
    /\ calls' = IF newCall
                THEN [calls0 EXCEPT ![cid] = DriverCallRec(IF cmd3.tag = "Read" THEN "read" ELSE "cas",
                                                           "acq", i, cmd3.expect, cmd3.new)]
                ELSE calls0
    /\ nCalls' = IF newCall THEN cid ELSE nCalls
    /\ net' = IF newCall THEN net \cup {NewMsg(cid)} ELSE net
    /\ acq' = [acq EXCEPT ![i].dl = dl,
                          ![i].pc = IF newCall THEN "callWait"
                                    ELSE IF cmd3.tag = "SleepUntil" THEN "sleepWait"
                                    ELSE "done",
                          ![i].cid = IF newCall THEN cid ELSE 0,
                          ![i].until = IF cmd3.tag = "SleepUntil" THEN SleepWake(cmd3.t) ELSE 0,
                          ![i].res = IF ret THEN res ELSE @]
    \* the Claim drops when acquire returns without a Lease (client.rs:665-674)
    /\ claim' = IF ret /\ ~handOut THEN [claim0 EXCEPT ![c][k] = 0] ELSE claim0
    \* Lease::start (client.rs:935-966): Shared.state = s, status Held, spawn the holder;
    \* spawning on a runtime that was shut down cancels the task at once.
    /\ hd' = IF handOut
             THEN [hd EXCEPT ![i] = [HdInit EXCEPT !.pc = IF rtDown[c] THEN "gone" ELSE "init"]]
             ELSE hd
    /\ lz' = IF handOut
             THEN [lz EXCEPT ![i] = [LzInit EXCEPT !.handed = TRUE, !.txAlive = TRUE,
                                                   !.rxAlive = ~rtDown[c]]]
             ELSE lz
    /\ ob' = [ob0 EXCEPT ![i].handAt = IF handOut THEN now ELSE @,
                         ![i].handLs = IF handOut THEN ls ELSE @,
                         ![i].retAt = IF ret THEN now ELSE @,
                         ![i].noAns = IF handOut THEN AcqIndefSince(i, ls) ELSE @,
                         ![i].fails = IF handOut THEN Min(AcqFailsSince(i, ls), 2) ELSE @]
    /\ bad' = [bad0 EXCEPT !.p2 = @ \/ (handOut /\ cmd.fence <= hk[k].maxHanded)]
    /\ hk' = IF handOut THEN [hk EXCEPT ![k].maxHanded = Max(@, cmd.fence)] ELSE hk
    /\ UNCHANGED <<now, rec, txn, idem, applied, rl, rtDown, tok, app>>

\* One core step of session i's drive on event ev, then perform.
AcqStep(i, ev, calls0, bad0) ==
    LET r == Step(SessClient[i], cs[i], ev, now, nonceCtr + 1)
    IN AcqAfterStep(i, acq[i].dl, r[1], r[2], claim, calls0, ob,
                    [bad0 EXCEPT !.p5 = @ \/ P5Breach(i, cs[i], ev, r[1], r[2])])

\* client.rs:799-814: claim the key (KeyInUse otherwise), deadline = now + wait,
\* drive(Idle, Acquire{deadline}) -> read (lib.rs:688-689, 657-675), perform the Read.
AcquireStart(i) ==
    LET c  == SessClient[i]
        k  == SessKey[i]
        dl == now + WAIT                                              \* :809-810
        r  == Step(c, Idle, EvAcquire(dl), now, nonceCtr + 1)
    IN /\ acq[i].pc = "idle"
       /\ \A j \in Sess : (j < i /\ SessClient[j] = c /\ SessKey[j] = k) => acq[j].pc # "idle"
       /\ claim[c][k] = 0                                             \* :800-803
       /\ AcqAfterStep(i, dl, r[1], r[2], [claim EXCEPT ![c][k] = i], calls, ob, bad)

\* The acquire's awaited store call returned or its rpc_timeout fired: the adapter's
\* outcome (Finish), perform's mapping to an event (client.rs:572-607), and the drive's
\* next core step, in one poll.
AcqCallDone(i) ==
    LET cid == acq[i].cid
        c   == calls[cid]
        f   == Finish(cid)
        o   == f.out
        d   == GiveUpAt(cs[i])
    IN /\ acq[i].pc = "callWait" /\ ~acq[i].starved
       /\ CallReady(cid)
       /\ \/ \* Ok(Ok(r)): ReadDone(check_lease(r)) (:574-577)
             /\ c.kind = "read" /\ o.t = "Ok"
             /\ AcqStep(i, EvReadDone(o.r), f.calls2, f.bad2)
          \/ \* Ok(Err(Fatal)) -> Err(Store) (:578); cas Fatal -> Err(Store) (:605).
             \* acquire returns the error; the Claim drops.
             /\ o.t = "Fatal"
             /\ calls' = f.calls2 /\ bad' = f.bad2
             /\ acq' = [acq EXCEPT ![i].pc = "done", ![i].cid = 0, ![i].res = "err"]
             /\ cs' = [cs EXCEPT ![i] = Idle]
             /\ claim' = FreeClaim(i)
             /\ ob' = [ob EXCEPT ![i].retAt = now]
             /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr,
                            hd, lz, rl, rtDown, tok, app, hk>>
          \/ \* Transient or timed out (:579-583): note(false); backoff(deadline); ReadFailed
             /\ c.kind = "read" /\ o.t \in {"Transient", "cut"}
             /\ IF d # -1 /\ now > d
                THEN AcqStep(i, EvReadFailed, f.calls2, f.bad2)       \* :557 no sleep
                ELSE \E u \in BackoffChoices(d) :
                       /\ acq' = [acq EXCEPT ![i].pc = "backoffWait", ![i].until = u, ![i].cid = 0]
                       /\ calls' = f.calls2 /\ bad' = f.bad2
                       /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls,
                                      nonceCtr, cs, hd, lz, rl, claim, rtDown, tok, app,
                                      ob, hk>>
          \/ /\ c.kind = "cas" /\ o.t = "Ok"                          \* :592-595
             /\ AcqStep(i, EvCasOk, f.calls2, f.bad2)
          \/ /\ c.kind = "cas" /\ o.t = "Conflict"                    \* :596-599
             /\ AcqStep(i, EvCasConflict(o.r), f.calls2, f.bad2)
          \/ /\ c.kind = "cas" /\ o.t \in {"Unknown", "cut"}          \* :600-604
             /\ AcqStep(i, EvCasUnknown, f.calls2, f.bad2)

\* backoff's sleep ended (client.rs:562): Ok(Some(ReadFailed))
AcqBackoffDone(i) ==
    /\ acq[i].pc = "backoffWait" /\ ~acq[i].starved /\ now >= acq[i].until
    /\ AcqStep(i, EvReadFailed, calls, bad)

\* perform(SleepUntil(t)) (client.rs:608-611): Wake
AcqWake(i) ==
    /\ acq[i].pc = "sleepWait" /\ ~acq[i].starved /\ now >= acq[i].until
    /\ AcqStep(i, EvWake, calls, bad)

\* Fault: the caller drops the acquire future at an await (README "Acquiring": safe to drop).
\* The core state goes; the call's attempts in flight may still land; the Claim drops.
AcqDrop(i) ==
    /\ acq[i].pc \in {"callWait", "backoffWait", "sleepWait"}
    /\ acq' = [acq EXCEPT ![i].pc = "dropped", ![i].cid = 0, ![i].starved = FALSE]
    /\ cs' = [cs EXCEPT ![i] = Idle]
    /\ calls' = IF acq[i].pc = "callWait" THEN AbandonCall(acq[i].cid) ELSE calls
    /\ claim' = FreeClaim(i)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, hd, lz, rl,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: the caller stops polling the acquire future (guidance: legal), and resumes.
AcqStarve(i) ==
    /\ acq[i].pc \in {"callWait", "backoffWait", "sleepWait"} /\ ~acq[i].starved
    /\ acq' = [acq EXCEPT ![i].starved = TRUE]
    /\ ob' = [ob EXCEPT ![i].everStarved = TRUE]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, hd, lz,
                   rl, claim, rtDown, tok, app, bad, hk>>
AcqUnstarve(i) ==
    /\ acq[i].starved
    /\ acq' = [acq EXCEPT ![i].starved = FALSE]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, hd, lz,
                   rl, claim, rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* holder_task (client.rs:1109-1240)                                        *)
(***************************************************************************)

\* After the holder's step (s2, cmd) from s on ev: shared.set(s) (:1171), perform cmd
\* (:1172), or Ok(None): back to the outer select (:1198) or end the session (:1199).
\* `hasReply`: the holder holds a release reply sender; `ind`: the call that produced ev
\* had an indefinite answer; `lzb`/`calls0`/`bad0`: updates the caller already made.
HolderGo(i, s, ev, hasReply, ind, lzb, calls0, bad0) ==
    LET me  == SessClient[i]
        r   == Step(me, s, ev, now, nonceCtr + 1)
        s2  == r[1]
        cmd == r[2]
        newCall == cmd.tag \in {"Read", "Cas"}
        cid == nCalls + 1
        toEnd == ~newCall /\ ~(cmd.tag = "Nothing" /\ ~hasReply)        \* :1196-1200
        failed == ev.tag \in {"CasUnknown", "ReadFailed"}
        fails1 == Min(ob[i].fails + (IF failed THEN 1 ELSE 0), 2)
        noAns1 == ob[i].noAns \/ ind
        lsAdv == LeaseStart(s) # -1 /\ LeaseStart(s2) > LeaseStart(s)  \* a confirmed write moved the lease start
    IN
    /\ newCall => nCalls < MaxCalls
    /\ cs' = [cs EXCEPT ![i] = s2]
    /\ nonceCtr' = NonceAfter(cmd)
    /\ calls' = IF newCall
                THEN [calls0 EXCEPT ![cid] = DriverCallRec(IF cmd.tag = "Read" THEN "read" ELSE "cas",
                                                           "holder", i, cmd.expect, cmd.new)]
                ELSE calls0
    /\ nCalls' = IF newCall THEN cid ELSE nCalls
    /\ net' = IF newCall THEN net \cup {NewMsg(cid)} ELSE net
    /\ hd' = [hd EXCEPT ![i].pc = IF newCall THEN "callWait" ELSE IF toEnd THEN "endA" ELSE "outer",
                        ![i].cid = IF newCall THEN cid ELSE 0,
                        ![i].endc = IF toEnd THEN EndCode(cmd) ELSE @,
                        \* a store call is Pending at its first poll, and the inner select then
                        \* polls its release branch (client.rs:1179) in the same poll; back at
                        \* the outer select the poll goes on only if a branch is ready
                        ![i].aw = IF newCall
                                  THEN @ /\ InnerRecvReadyWith("callWait", s2, hd[i].closed, lzb[i])
                                  ELSE IF toEnd THEN @
                                  ELSE @ /\ OuterReadyWith(i, hd[i].nb, lzb[i].chan, lzb[i].txAlive)]
    /\ lz' = lzb
    /\ ob' = [ob EXCEPT ![i].noAns = IF lsAdv THEN FALSE ELSE noAns1,
                        ![i].fails = IF lsAdv THEN 0 ELSE fails1,
                        \* README.md:233-235: a renewal answered within its timeout extends the
                        \* lease before it lapses (unless >= 2 requests of the window failed)
                        ![i].lateOk = @ \/ (ev.tag = "CasOk" /\ s.tag = "Renewing"
                                            /\ now > s.ls + HOLD /\ fails1 <= 1),
                        \* README.md:138: Expired = the lease ran out while the store was unreachable
                        ![i].expAns = @ \/ (cmd.tag = "Expired" /\ ~noAns1),
                        \* README.md:239-241: one failed renewal can be retried before the end
                        ![i].expEarly = @ \/ (cmd.tag = "Expired" /\ fails1 <= 1),
                        ![i].lost = @ \/ cmd.tag = "Lost",
                        ![i].relSent = @ \/ (newCall /\ s2.tag = "Releasing")]
    /\ bad' = [bad0 EXCEPT !.p5 = @ \/ P5Breach(i, s, ev, s2, cmd)]
    /\ UNCHANGED <<now, rec, txn, idem, applied, acq, rl, claim, rtDown, tok, app, hk>>

\* The task's first poll (client.rs:1116-1131): the heartbeat schedule starts at the lease
\* start; a lease already older than a period heartbeats at once.
HolderInit(i) ==
    /\ hd[i].pc = "init" /\ MayRun(i)
    /\ LET st    == LeaseStart(cs[i])
           since == IF st # -1 THEN Max(now - st, 0) ELSE 0           \* :1122-1124
           nb    == now + Max(PERIOD - since, 0)                      \* :1125-1129 saturating_sub
       IN hd' = [hd EXCEPT ![i].pc = "outer", ![i].nb = nb,
                           ![i].aw = @ /\ OuterReadyWith(i, nb, lz[i].chan, lz[i].txAlive)]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, lz,
                   rl, claim, rtDown, tok, app, ob, bad, hk>>

\* Outer select, timer branch first (biased, :1138-1151): next_beat += period, or now +
\* period if that is already past; Renew. Then the dropped check (1c131cc, :1160-1164):
\* a dropped Lease starts no heartbeat; the task returns without End.
HolderTimer(i) ==
    /\ hd[i].pc = "outer" /\ MayRun(i)
    /\ now >= hd[i].nb
    /\ LET nb1 == hd[i].nb + PERIOD
           nb2 == IF nb1 <= now THEN now + PERIOD ELSE nb1            \* :1145-1149
       IN IF lz[i].dropped
          THEN /\ hd' = [hd EXCEPT ![i].pc = "gone", ![i].nb = nb2]
               /\ lz' = DroppedLz(i)
          ELSE /\ hd' = [hd EXCEPT ![i].pc = "renewChk", ![i].nb = nb2]
               /\ UNCHANGED lz
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* The step after the check (:1168-1173): step(s, Renew), shared.set, perform the Cas.
\* Split from HolderTimer: Lease::drop on another thread can land between the check and
\* the write (check-then-act).
HolderRenew(i) ==
    /\ hd[i].pc = "renewChk"
    /\ HolderGo(i, cs[i], EvRenew, lz[i].replyTx = "holder", FALSE, lz, calls, bad)

\* Outer select, release branch (:1152-1156): Some(r) -> reply = r; Release; step.
HolderRecv(i) ==
    /\ hd[i].pc = "outer" /\ MayRun(i)
    /\ now < hd[i].nb /\ lz[i].chan = "req"
    /\ HolderGo(i, cs[i], EvRelease, TRUE, FALSE,
                [lz EXCEPT ![i].chan = "empty", ![i].replyTx = "holder"], calls, bad)

\* Outer select, release branch, None (:1157): the Lease is gone; return without End.
HolderRecvNone(i) ==
    /\ hd[i].pc = "outer" /\ MayRun(i)
    /\ now < hd[i].nb /\ lz[i].chan = "empty" /\ ~lz[i].txAlive
    /\ hd' = [hd EXCEPT ![i].pc = "gone"]
    /\ lz' = DroppedLz(i)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* Inner select, perform branch first (biased, :1174-1178): the store call returned or
\* timed out; the adapter's outcome (Finish) and perform's mapping (:572-607) in the same
\* poll; an error ends the session (:1194).
HolderCallDone(i) ==
    LET cid == hd[i].cid
        c   == calls[cid]
        f   == Finish(cid)
        o   == f.out
        hr  == lz[i].replyTx = "holder"
        d   == GiveUpAt(cs[i])
    IN /\ hd[i].pc = "callWait" /\ MayRun(i)
       /\ CallReady(cid)
       /\ \/ /\ c.kind = "read" /\ o.t = "Ok"
             /\ HolderGo(i, cs[i], EvReadDone(o.r), hr, f.indef, lz, f.calls2, f.bad2)
          \/ \* Err(Error::Store) from a Fatal read or cas: break 'session Err(e)
             /\ o.t = "Fatal"
             /\ calls' = f.calls2 /\ bad' = f.bad2
             /\ hd' = [hd EXCEPT ![i].pc = "endA", ![i].cid = 0, ![i].endc = "Store"]
             /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, cs,
                            acq, lz, rl, claim, rtDown, tok, app, ob, hk>>
          \/ /\ c.kind = "read" /\ o.t \in {"Transient", "cut"}
             /\ IF d # -1 /\ now > d
                THEN HolderGo(i, cs[i], EvReadFailed, hr, f.indef, lz, f.calls2, f.bad2) \* :557
                ELSE \E u \in BackoffChoices(d) :                     \* backoff(give_up_at) :581
                       \* perform is Pending on the backoff sleep; the inner select polls its
                       \* release branch in the same poll (client.rs:1179)
                       /\ hd' = [hd EXCEPT ![i].pc = "backoffWait", ![i].until = u,
                                           ![i].cid = 0,
                                           ![i].aw = @ /\ InnerRecvReadyWith("backoffWait", cs[i],
                                                                             hd[i].closed, lz[i])]
                       /\ ob' = [ob EXCEPT ![i].noAns = @ \/ f.indef]
                       /\ calls' = f.calls2 /\ bad' = f.bad2
                       /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls,
                                      nonceCtr, cs, acq, lz, rl, claim, rtDown, tok, app, hk>>
          \/ /\ c.kind = "cas" /\ o.t = "Ok"
             /\ HolderGo(i, cs[i], EvCasOk, hr, f.indef, lz, f.calls2, f.bad2)
          \/ /\ c.kind = "cas" /\ o.t = "Conflict"
             /\ HolderGo(i, cs[i], EvCasConflict(o.r), hr, f.indef, lz, f.calls2, f.bad2)
          \/ /\ c.kind = "cas" /\ o.t \in {"Unknown", "cut"}
             /\ HolderGo(i, cs[i], EvCasUnknown, hr, f.indef, lz, f.calls2, f.bad2)

\* backoff's sleep ended: ReadFailed (:581-582)
HolderBackoffDone(i) ==
    /\ hd[i].pc = "backoffWait" /\ MayRun(i) /\ now >= hd[i].until
    /\ HolderGo(i, cs[i], EvReadFailed, lz[i].replyTx = "holder", FALSE, lz, calls, bad)

\* Inner select, release branch (:1179-1190), only while a heartbeat is out and no reply
\* is held: Some(r) -> reply = r; step(s, Release) (the core answers Nothing); None ->
\* closed. Biased: only when the perform branch is not ready.
HolderInnerRecv(i) ==
    /\ MayRun(i) /\ InnerRecvReady(i) /\ ~PerformReady(i)
    /\ \/ /\ lz[i].chan = "req"
          /\ LET r == Step(SessClient[i], cs[i], EvRelease, now, nonceCtr + 1) IN
             cs' = [cs EXCEPT ![i] = r[1]]
          /\ lz' = [lz EXCEPT ![i].chan = "empty", ![i].replyTx = "holder"]
          /\ UNCHANGED hd
       \/ /\ lz[i].chan = "empty" /\ ~lz[i].txAlive
          /\ hd' = [hd EXCEPT ![i].closed = TRUE]
          /\ UNCHANGED <<cs, lz>>
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, acq, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* End code, first part (:1204-1238): Lost / Released send their status; Expired sets
\* Idle and sends Expired; anything else is fail(e): Idle, Failed, terminal = e.
HolderEndA(i) ==
    LET e == hd[i].endc IN
    /\ hd[i].pc = "endA"
    /\ cs' = IF e \in {"Lost", "Released"} THEN cs ELSE [cs EXCEPT ![i] = Idle]
    /\ lz' = [lz EXCEPT ![i].status = CASE e = "Lost" -> "Lost"
                                         [] e = "Released" -> "Released"
                                         [] e = "Expired" -> "Expired"
                                         [] OTHER -> "Failed",
                        ![i].terminal = IF e \in {"NotReleased", "Internal", "Store"} THEN e ELSE @]
    /\ hd' = [hd EXCEPT ![i].pc = "endB"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, acq, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* End code, second part: the reply (Ok for Lost / Released, the error for fail; Expired
\* sends none), then the function returns and its locals drop.
HolderEndB(i) ==
    LET e      == hd[i].endc
        sendIt == lz[i].replyTx = "holder" /\ e # "Expired"
    IN /\ hd[i].pc = "endB"
       /\ lz' = [lz EXCEPT ![i].replyTx = IF sendIt THEN "sent"
                                          ELSE IF @ \in {"chan", "holder"} THEN "dropped" ELSE @,
                           ![i].replyVal = IF sendIt
                                           THEN (IF e \in {"Lost", "Released"} THEN "Ok" ELSE e)
                                           ELSE @,
                           ![i].rxAlive = FALSE,
                           ![i].chan = IF @ = "req" THEN "empty" ELSE @]
       /\ hd' = [hd EXCEPT ![i].pc = "gone"]
       /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq,
                      rl, claim, rtDown, tok, app, ob, bad, hk>>

\* The task has finished (returned, cancelled or panicked): the JoinHandle is ready and
\* is_finished() is true (client.rs:1006, 1054).
TaskComplete(i) ==
    /\ hd[i].pc = "gone" /\ lz[i].handed /\ ~lz[i].joinDone
    /\ lz' = [lz EXCEPT ![i].joinDone = TRUE]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   rl, claim, rtDown, tok, app, ob, bad, hk>>

\* abort() takes effect at an await (Lease::drop, runtime shutdown): the future is
\* dropped without the End code; status stays Held, terminal None (issue #24, #15).
HolderCancel(i) ==
    /\ lz[i].abortReq
    /\ hd[i].pc \in {"init", "outer", "callWait", "backoffWait"}
    /\ hd' = [hd EXCEPT ![i].pc = "gone", ![i].cid = 0]
    /\ lz' = DroppedLz(i)
    /\ calls' = IF hd[i].pc = "callWait" THEN AbandonCall(hd[i].cid) ELSE calls
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, cs, acq, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: the holder panics in a poll (a Store that panics, or random_id's
\* OsRng.unwrap_err() in Driver::step, client.rs:246-249, 490-494: D-9). Unwinding drops
\* the future as an abort does.
HolderPanic(i) ==
    /\ hd[i].pc \in {"init", "outer", "renewChk", "callWait", "backoffWait"}
    /\ MayRun(i) /\ HolderPollable(i)
    /\ hd' = [hd EXCEPT ![i].pc = "gone", ![i].cid = 0]
    /\ lz' = DroppedLz(i)
    /\ calls' = IF hd[i].pc = "callWait" THEN AbandonCall(hd[i].cid) ELSE calls
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, cs, acq, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: the client's runtime shuts down. Every holder task of the client is cancelled
\* at its next await (running polls finish); later spawns are cancelled at once.
\* (release() may be awaited from another runtime: D-10's trigger.)
RuntimeShutdown(c) ==
    LET S == {i \in Sess : SessClient[i] = c /\ hd[i].pc \notin {"none", "gone"}} IN
    /\ ~rtDown[c]
    /\ rtDown' = [rtDown EXCEPT ![c] = TRUE]
    /\ \E aws \in [S -> BOOLEAN] :
          /\ \A i \in S : aws[i] \in AbortWinChoices(i)
          /\ lz' = [i \in Sess |-> IF i \in S THEN [lz[i] EXCEPT !.abortReq = TRUE] ELSE lz[i]]
          /\ hd' = [i \in Sess |-> IF i \in S THEN [hd[i] EXCEPT !.aw = aws[i]] ELSE hd[i]]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, rl,
                   claim, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The Lease API the application calls (client.rs:919-1096)                 *)
(***************************************************************************)

\* Drop for Lease (client.rs:1091-1096) by the application.
LeaseDrop(i) ==
    /\ lz[i].handed /\ ~lz[i].dropped /\ rl[i].pc = "none"
    /\ \E w \in AbortWinChoices(i) : hd' = [hd EXCEPT ![i].aw = w]
    /\ lz' = LeaseDropLz(lz, i)
    /\ claim' = FreeClaim(i)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, rl,
                   rtDown, tok, app, ob, bad, hk>>

\* Lease::release(self) is called (client.rs:1038-1039): the Lease moves into the future.
ReleaseCall(i) ==
    /\ lz[i].handed /\ ~lz[i].dropped /\ rl[i].pc = "none"
    /\ rl' = [rl EXCEPT ![i].pc = "reserve"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   lz, claim, rtDown, tok, app, ob, bad, hk>>

\* release_tx.send(tx).await (client.rs:1041): tokio reserves a permit (Err if the receiver
\* is closed) and then pushes; the holder thread can close and drain the channel between
\* the two (issue #5), so they are two steps.
ReleaseReserve(i) ==
    /\ rl[i].pc = "reserve"
    /\ rl' = [rl EXCEPT ![i].pc = IF lz[i].rxAlive THEN "push" ELSE "fallback"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   lz, claim, rtDown, tok, app, ob, bad, hk>>

ReleasePush(i) ==
    /\ rl[i].pc = "push"
    /\ lz' = [lz EXCEPT ![i].chan = IF lz[i].rxAlive THEN "req" ELSE "orphan",
                        ![i].replyTx = IF lz[i].rxAlive THEN "chan" ELSE "orphan"]
    /\ rl' = [rl EXCEPT ![i].pc = "await"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* select! biased (client.rs:1049-1058, add9cfa): a reply wins; then return it. The
\* Lease (self) drops when release returns.
ReleaseGotReply(i) ==
    /\ rl[i].pc = "await" /\ lz[i].replyTx = "sent"
    /\ rl' = [rl EXCEPT ![i].pc = "returned", ![i].res = ErrRes(lz[i].replyVal)]
    /\ \E w \in AbortWinChoices(i) : hd' = [hd EXCEPT ![i].aw = w]
    /\ lz' = LeaseDropLz(lz, i)
    /\ claim' = FreeClaim(i)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq,
                   rtDown, tok, app, ob, bad, hk>>

\* rx failed (reply sender dropped) or the task ended (JoinHandle ready): fall back.
ReleaseNoReply(i) ==
    /\ rl[i].pc = "await" /\ lz[i].replyTx # "sent"
    /\ lz[i].replyTx = "dropped" \/ lz[i].joinDone
    /\ rl' = [rl EXCEPT ![i].pc = "fallback"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   lz, claim, rtDown, tok, app, ob, bad, hk>>

\* The holder task had already stopped: report why (client.rs:1060-1076), from
\* Lease::status (client.rs:1004-1010: Held with the task finished reads Failed) and
\* terminal.take(). Then the Lease drops.
ReleaseFallback(i) ==
    LET st  == IF lz[i].status = "Held" /\ lz[i].joinDone THEN "Failed" ELSE lz[i].status
        res == CASE st \in {"Lost", "Released"} -> "Ok"
                 [] st = "Expired" -> "ErrNotReleased"
                 [] st = "Failed" -> IF lz[i].terminal # "none" THEN ErrRes(lz[i].terminal)
                                     ELSE "ErrStoreStopped"   \* Store("the lease's renewal task stopped")
                 [] st = "Held" -> "ErrInternal"
    IN /\ rl[i].pc = "fallback"
       /\ rl' = [rl EXCEPT ![i].pc = "returned", ![i].res = res]
       /\ \E w \in AbortWinChoices(i) : hd' = [hd EXCEPT ![i].aw = w]
       /\ lz' = [LeaseDropLz(lz, i) EXCEPT ![i].terminal = "none"]
       /\ claim' = FreeClaim(i)
       /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq,
                      rtDown, tok, app, ob, bad, hk>>

\* Fault: the caller drops the release future at its await; the Lease drops with it.
ReleaseDropFut(i) ==
    /\ rl[i].pc = "await"
    /\ rl' = [rl EXCEPT ![i].pc = "dropped"]
    /\ \E w \in AbortWinChoices(i) : hd' = [hd EXCEPT ![i].aw = w]
    /\ lz' = LeaseDropLz(lz, i)
    /\ claim' = FreeClaim(i)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq,
                   rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The application's fenced writes (README.md:145-189)                     *)
(***************************************************************************)

\* The app takes guard() (client.rs:992-999) and calls DynamoStore::fenced; a None
\* guard means the session is over: stop. A retry is a new call with a new token.
AppIssue(w) ==
    LET i  == WriteSess[w]
        c  == SessClient[i]
        fe == FenceOf(cs[i])
        cid == nCalls + 1
    IN /\ app[w].pc \in {"idle", "retry"} /\ app[w].tries < MaxAppTries
       /\ lz[i].handed /\ ~lz[i].dropped /\ rl[i].pc = "none"
       /\ IF fe # -1
          THEN /\ nCalls < MaxCalls
               /\ calls' = [calls EXCEPT ![cid] = FencedCallRec(w, i, fe, <<tok[c].seed, tok[c].idx>>)]
               /\ nCalls' = cid
               /\ net' = net \cup {NewMsg(cid)}
               /\ tok' = [tok EXCEPT ![c].idx = @ + 1]
               /\ app' = [app EXCEPT ![w].pc = "calling", ![w].cid = cid, ![w].tries = @ + 1]
          ELSE /\ app' = [app EXCEPT ![w].pc = "stopped"]
               /\ UNCHANGED <<calls, nCalls, net, tok>>
       /\ UNCHANGED <<now, rec, txn, idem, applied, nonceCtr, cs, acq, hd, lz, rl, claim,
                      rtDown, ob, bad, hk>>

\* DynamoStore::fenced returned (the SDK's answer settled, or its fenced_timeout fired:
\* Finish) and the application acts on the FencedOutcome table (README.md:179-185):
\* Applied done; Rejected stop; Retry retry; Unknown "read the data before retrying";
\* Fatal stop.
AppDone(w) ==
    LET cid == app[w].cid
        f   == Finish(cid)
    IN /\ app[w].pc = "calling" /\ CallReady(cid)
       /\ calls' = f.calls2 /\ bad' = f.bad2
       /\ app' = [app EXCEPT ![w].pc = CASE f.out.t = "Applied" -> "done"
                                         [] f.out.t \in {"Rejected", "Fatal"} -> "stopped"
                                         [] f.out.t = "Retry" -> "retry"
                                         [] OTHER -> "reading"]
       /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, cs, acq, hd,
                      lz, rl, claim, rtDown, tok, ob, hk>>

\* "read the data before retrying" (README.md:184): a strongly consistent read of the items.
AppRead(w) ==
    /\ app[w].pc = "reading"
    /\ app' = [app EXCEPT ![w].pc = IF applied[w] >= 1 THEN "done" ELSE "retry"]
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd,
                   lz, rl, claim, rtDown, tok, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* DynamoDB: processing one transmitted attempt                            *)
(***************************************************************************)

\* A processed attempt's answer reaches the call only if the call still waits for that
\* attempt; the effect (took) is the truth either way.
AnswerCall(m, a, eff) ==
    LET cid == m.cid
        cur == CurrentAttempt(m)
    IN [calls EXCEPT ![cid].st = IF cur THEN "answered" ELSE @,
                     ![cid].ans = IF cur THEN a ELSE @,
                     ![cid].took = @ \/ eff,
                     ![cid].indef = @ \/ (cur /\ a.t \in IndefAns)]

\* PutItem conditioned on version (dynamodb.rs:346-370): TransactionConflictException if
\* an ongoing transaction includes the item (issue #9's premise, accepted by the author);
\* else apply iff the condition holds (A5, store.rs:61-66); else CCF with ALL_OLD.
CasEffect(m) ==
    LET c   == calls[m.cid]
        k   == c.key
        cur == rec[k]
    IN IF txn[k] # {}
       THEN [rec2 |-> rec, ans |-> MkAns("TCE", NoRec), eff |-> FALSE]
       ELSE IF ConditionHolds(c.expect, cur)
            THEN [rec2 |-> [rec EXCEPT ![k] = c.new], ans |-> MkAns("Applied", NoRec), eff |-> TRUE]
            ELSE [rec2 |-> rec, ans |-> MkAns("CCF", cur), eff |-> FALSE]

\* history kept when a cas applies (P2, P4, writes after a drop, release applied, and a
\* definite "not applied" that was not)
CasApplyHist(m, eff) ==
    LET c   == calls[m.cid]
        i   == c.sess
        old == rec[c.key]
    IN /\ ob' = IF eff /\ c.role = "holder"
                \* wad counts renewals (writes that are not the release) landing after the
                \* Lease was dropped: README.md:876-878 bounds the writes a dropped holder had
                \* started; a release write lands only if the caller asked for it (a dropped
                \* release() future), changelog: bug hunting, Case A
                THEN [ob EXCEPT ![i].wad = IF lz[i].dropped /\ ~c.new.released
                                           THEN Min(@ + 1, 2) ELSE @,
                                ![i].relApplied = @ \/ c.new.released]
                ELSE ob
       /\ bad' = IF eff
                 THEN [bad EXCEPT !.p2 = @ \/ (~IsAbsent(old) /\ c.new.fence < old.fence),
                                  !.p4 = @ \/ (~IsAbsent(old) /\ c.new.fence = old.fence
                                               /\ c.new.owner # old.owner),
                                  !.adapter = @ \/ (c.st = "done" /\ c.out.t = "Fatal")]
                 ELSE bad

\* GetItem (consistent) and PutItem, answered normally.
DeliverReadCas(m) ==
    LET c == calls[m.cid] IN
    /\ m \in net /\ c.kind \in {"read", "cas"}
    /\ net' = net \ {m}
    /\ IF c.kind = "read"
       THEN /\ calls' = AnswerCall(m, MkAns("Rec", rec[c.key]), FALSE)
            /\ UNCHANGED <<rec, ob, bad>>
       ELSE LET x == CasEffect(m) IN
            /\ rec' = x.rec2
            /\ calls' = AnswerCall(m, x.ans, x.eff)
            /\ CasApplyHist(m, x.eff)
    /\ UNCHANGED <<now, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, hk>>

\* Fault: processed (the effect happens), but the client sees a retryable error (an
\* applied attempt answered with a 500 or a dropped connection), or nothing (lost).
DeliverReadCasFault(m, f) ==
    LET c == calls[m.cid] IN
    /\ m \in net /\ c.kind \in {"read", "cas"}
    /\ net' = net \ {m}
    /\ LET x == IF c.kind = "cas" THEN CasEffect(m)
                ELSE [rec2 |-> rec, ans |-> NoAns, eff |-> FALSE]
       IN /\ rec' = x.rec2
          /\ calls' = IF f = "lost"
                      THEN [calls EXCEPT ![m.cid].took = @ \/ x.eff]
                      ELSE AnswerCall(m, MkAns(f, NoRec), x.eff)
          /\ IF c.kind = "cas" THEN CasApplyHist(m, x.eff) ELSE UNCHANGED <<ob, bad>>
    /\ UNCHANGED <<now, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, hk>>

\* TransactWriteItems arrives (fenced): a known token is a replay (DynamoDB idempotency:
\* same parameters -> success without applying again; different parameters ->
\* IdempotentParameterMismatch; still in progress -> TransactionInProgressException);
\* a conflicting transaction on the item cancels it (TransactionConflict); otherwise the
\* transaction starts and holds the lock item until it commits.
FencedImmediate(m) ==
    LET c == calls[m.cid]
        P == <<c.gOwner, c.gFence, c.wid>>
        E == {e \in idem : e.tk = c.tk}
    IN IF E # {}
       THEN LET e == CHOOSE x \in E : TRUE IN
            IF e.st = "inprogress" THEN "InProgress"
            ELSE IF e.params = P THEN "Applied" ELSE "Mismatch"
       ELSE IF txn[c.key] # {} THEN "CancelConflict"
       ELSE "none"

FencedArrive(m) ==
    LET c == calls[m.cid]
        a == FencedImmediate(m)
    IN /\ m \in net /\ c.kind = "fenced"
       /\ net' = net \ {m}
       /\ IF a # "none"
          THEN /\ calls' = AnswerCall(m, MkAns(a, NoRec), FALSE)
               /\ UNCHANGED <<txn, idem>>
          ELSE /\ txn' = [txn EXCEPT ![c.key] = @ \cup {m}]
               /\ idem' = idem \cup {[tk |-> c.tk, params |-> <<c.gOwner, c.gFence, c.wid>>,
                                      st |-> "inprogress"]}
               /\ UNCHANGED calls
       /\ UNCHANGED <<now, rec, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim, rtDown,
                      tok, app, ob, bad, hk>>

\* Fault on an immediate fenced answer: the client sees a retryable error or nothing.
FencedArriveFault(m, f) ==
    LET c == calls[m.cid]
        a == FencedImmediate(m)
    IN /\ m \in net /\ c.kind = "fenced" /\ a # "none"
       /\ net' = net \ {m}
       /\ calls' = IF f = "lost" THEN calls ELSE AnswerCall(m, MkAns(f, NoRec), FALSE)
       /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl,
                      claim, rtDown, tok, app, ob, bad, hk>>

\* The transaction commits: the ConditionCheck (dynamodb.rs:221-231) is evaluated against
\* the lock item, which no PutItem could change meanwhile (TCE). Pass: the items apply
\* and the token is remembered; fail: cancelled with ConditionalCheckFailed.
CommitEffect(k, m) ==
    LET c    == calls[m.cid]
        r    == rec[k]
        pass == ~IsAbsent(r) /\ r.owner = c.gOwner /\ r.fence = c.gFence /\ ~r.released
        E    == {e \in idem : e.tk = c.tk}
    IN [pass |-> pass,
        idem2 |-> IF pass
                  THEN (idem \ E) \cup {[tk |-> c.tk, params |-> <<c.gOwner, c.gFence, c.wid>>,
                                         st |-> "done"]}
                  ELSE idem \ E,
        ans |-> MkAns(IF pass THEN "Applied" ELSE "CancelCCF", NoRec)]

CommitHist(k, m, pass) ==
    LET c == calls[m.cid] IN
    /\ applied' = IF pass THEN [applied EXCEPT ![c.wid] = @ + 1] ELSE applied
    /\ hk' = IF pass THEN [hk EXCEPT ![k].lastFenced = c.gFence] ELSE hk
    /\ bad' = IF pass
              THEN [bad EXCEPT !.p3 = @ \/ c.gFence < hk[k].lastFenced,
                               !.adapter = @ \/ (c.st = "done"
                                                 /\ c.out.t \in {"Rejected", "Retry", "Fatal"})]
              ELSE bad

FencedCommit(k, m) ==
    LET x == CommitEffect(k, m) IN
    /\ m \in txn[k]
    /\ txn' = [txn EXCEPT ![k] = @ \ {m}]
    /\ idem' = x.idem2
    /\ calls' = AnswerCall(m, x.ans, x.pass)
    /\ CommitHist(k, m, x.pass)
    /\ UNCHANGED <<now, rec, net, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim, rtDown, tok,
                   app, ob>>

\* Fault: committed, but the client sees a retryable error or nothing.
FencedCommitFault(k, m, f) ==
    LET x == CommitEffect(k, m) IN
    /\ m \in txn[k]
    /\ txn' = [txn EXCEPT ![k] = @ \ {m}]
    /\ idem' = x.idem2
    /\ calls' = IF f = "lost" THEN [calls EXCEPT ![m.cid].took = @ \/ x.pass]
                ELSE AnswerCall(m, MkAns(f, NoRec), x.pass)
    /\ CommitHist(k, m, x.pass)
    /\ UNCHANGED <<now, rec, net, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim, rtDown, tok,
                   app, ob>>

\* Fault: rejected before processing (throttled, or a 500 before the write), no effect.
RejectBefore(m, e) ==
    /\ m \in net
    /\ net' = net \ {m}
    /\ calls' = AnswerCall(m, MkAns(e, NoRec), FALSE)
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: the connection drops; the client sees a transport error; the request may still
\* reach DynamoDB later (it stays in the network as a late request) or never.
DropConn(m) ==
    /\ m \in net
    /\ net' = (net \ {m}) \cup {[m EXCEPT !.late = TRUE]}
    /\ calls' = AnswerCall(m, MkAns("Transport", NoRec), FALSE)
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: a non-retryable error code (AccessDenied, ResourceNotFound, ...), no effect.
FatalReply(m) ==
    /\ m \in net
    /\ net' = net \ {m}
    /\ calls' = AnswerCall(m, MkAns("FatalCode", NoRec), FALSE)
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* Fault: the request is delayed in the network; time may pass while it is in flight,
\* and it may land after its call gave up (a zombie, spec 1.3 "now or at any later time").
Delay(m) ==
    /\ m \in net /\ ~m.late
    /\ net' = (net \ {m}) \cup {[m EXCEPT !.late = TRUE]}
    /\ UNCHANGED <<now, rec, txn, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd, lz, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* Fault: ConstructionFailure (serialization or a client interceptor before it): the
\* orchestrator fails before its attempt loop (orchestrator.rs:257-300), so
\* read_before_attempt never ran and nothing was sent: 0 attempts.
ConstructFail(cid) ==
    LET c == calls[cid] IN
    /\ cid \in 1..nCalls
    /\ c.st = "inflight" /\ c.sdk = 0 /\ c.att = 1 /\ NewMsg(cid) \in net
    /\ net' = net \ {NewMsg(cid)}
    /\ calls' = [calls EXCEPT ![cid].att = 0, ![cid].st = "answered",
                              ![cid].ans = MkAns("Construct", NoRec), ![cid].xmit = FALSE]
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, hd, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* The SDK's attempt loop and the conflict resend loop (dynamodb.rs)        *)
(***************************************************************************)

\* The SDK retries an attempt that failed with a retryable error (orchestrator.rs:347
\* loop; aws-runtime retries/classifiers.rs: throttling, transient and 5xx) while
\* attempts remain: a new attempt, counted by Attempts (read_before_attempt,
\* orchestrator.rs:484), with the same request (and, for TransactWriteItems, the same
\* ClientRequestToken). It may also stop (the retry quota): then the awaiting process
\* gets the answer (CallReady). The retry backoff is a sub-tick await, after which the
\* attempt is Pending.
SdkRetry(cid) ==
    LET c == calls[cid] IN
    /\ cid \in 1..nCalls
    /\ c.st = "answered" /\ OwnerMayRun(cid)
    /\ c.ans.t \in RetryableAns /\ c.att < MaxAttempts
    /\ calls' = [calls EXCEPT ![cid].att = c.att + 1, ![cid].st = "inflight", ![cid].xmit = TRUE]
    /\ net' = net \cup {[cid |-> cid, sdk |-> c.sdk, att |-> c.att + 1, late |-> FALSE]}
    /\ hd' = HdAfterPending(cid)
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

\* dynamodb.rs:388-393 (9dded91): TransactionConflictException on a single attempt with
\* fewer than CONFLICT_RETRIES resends: conflicts += 1, sleep 5 ms << conflicts (an await).
CasConflict(cid) ==
    LET c == calls[cid] IN
    /\ cid \in 1..nCalls
    /\ c.st = "answered" /\ OwnerMayRun(cid) /\ ResendDue(c)
    /\ calls' = [calls EXCEPT ![cid].st = "resend"]
    /\ hd' = HdAfterPending(cid)
    /\ UNCHANGED <<now, rec, txn, net, idem, applied, nCalls, nonceCtr, cs, acq, lz, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

\* the conflict backoff elapsed: `continue` sends the same PutItem again with a fresh
\* Attempts (dynamodb.rs:380-387)
CasResend(cid) ==
    LET c == calls[cid] IN
    /\ cid \in 1..nCalls
    /\ c.st = "resend" /\ OwnerMayRun(cid)
    /\ calls' = [calls EXCEPT ![cid].sdk = c.sdk + 1, ![cid].att = 1, ![cid].st = "inflight",
                              ![cid].xmit = TRUE]
    /\ net' = net \cup {[cid |-> cid, sdk |-> c.sdk + 1, att |-> 1, late |-> FALSE]}
    /\ hd' = HdAfterPending(cid)
    /\ UNCHANGED <<now, rec, txn, idem, applied, nCalls, nonceCtr, cs, acq, lz, rl, claim,
                   rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
(***************************************************************************)
(* Time                                                                    *)
(***************************************************************************)
\* SDK work the owner does at once when it is polled: a retry or resend decision, or a
\* resend after the sub-tick conflict sleep. (A ready call's result is the owner's urgency.)
CallUrgent(cid) ==
    LET c == calls[cid] IN
    /\ c.kind # "none" /\ OwnerMayRun(cid)
    /\ \/ c.st = "resend"
       \/ c.st = "answered"
       \/ CallReady(cid)

HolderUrgent(i) ==
    \/ hd[i].pc = "gone" /\ lz[i].handed /\ ~lz[i].joinDone
    \/ lz[i].abortReq /\ hd[i].pc \in {"init", "outer", "callWait", "backoffWait"}
    \/ MayRun(i) /\ hd[i].pc \notin {"none", "gone"} /\ HolderPollable(i)

AcqUrgent(i) ==
    /\ ~acq[i].starved
    /\ \/ acq[i].pc = "callWait" /\ CallReady(acq[i].cid)
       \/ acq[i].pc \in {"backoffWait", "sleepWait"} /\ now >= acq[i].until

\* the awaited release() future runs when it is ready (client.rs:1038-1077)
RelUrgent(i) ==
    \/ rl[i].pc \in {"reserve", "push", "fallback"}
    \/ rl[i].pc = "await" /\ (lz[i].replyTx \in {"sent", "dropped"} \/ lz[i].joinDone)

Urgent ==
    \/ \E m \in net : ~m.late
    \/ \E k \in Key : txn[k] # {}
    \/ \E cid \in 1..nCalls : CallUrgent(cid)
    \/ \E i \in Sess : HolderUrgent(i) \/ AcqUrgent(i) \/ RelUrgent(i)

Tick ==
    /\ ~Urgent
    /\ now' = now + 1
    /\ UNCHANGED <<rec, txn, net, idem, applied, calls, nCalls, nonceCtr, cs, acq, hd, lz, rl,
                   claim, rtDown, tok, app, ob, bad, hk>>

-----------------------------------------------------------------------------
Next ==
    \/ \E i \in Sess :
          \/ AcquireStart(i) \/ AcqCallDone(i) \/ AcqBackoffDone(i) \/ AcqWake(i)
          \/ AcqDrop(i) \/ AcqStarve(i) \/ AcqUnstarve(i)
          \/ HolderInit(i) \/ HolderTimer(i) \/ HolderRenew(i) \/ HolderRecv(i)
          \/ HolderRecvNone(i) \/ HolderCallDone(i) \/ HolderBackoffDone(i)
          \/ HolderInnerRecv(i) \/ HolderEndA(i) \/ HolderEndB(i) \/ TaskComplete(i)
          \/ HolderCancel(i) \/ HolderPanic(i)
          \/ LeaseDrop(i) \/ ReleaseCall(i) \/ ReleaseReserve(i) \/ ReleasePush(i)
          \/ ReleaseGotReply(i) \/ ReleaseNoReply(i) \/ ReleaseFallback(i)
          \/ ReleaseDropFut(i)
    \/ \E c \in Client : RuntimeShutdown(c)
    \/ \E w \in Write : AppIssue(w) \/ AppDone(w) \/ AppRead(w)
    \/ \E m \in net :
          \/ DeliverReadCas(m) \/ FencedArrive(m)
          \/ \E f \in {"S500", "Transport", "lost"} :
                DeliverReadCasFault(m, f) \/ FencedArriveFault(m, f)
          \/ \E e \in {"Throttle", "S500"} : RejectBefore(m, e)
          \/ DropConn(m) \/ FatalReply(m) \/ Delay(m)
    \/ \E k \in Key : \E m \in txn[k] :
          \/ FencedCommit(k, m)
          \/ \E f \in {"S500", "Transport", "lost"} : FencedCommitFault(k, m, f)
    \/ \E cid \in 1..nCalls :
          \/ SdkRetry(cid) \/ CasConflict(cid) \/ CasResend(cid) \/ ConstructFail(cid)
    \/ Tick

Spec == Init /\ [][Next]_vars

\* Defaults for base.cfg, a small standalone run of Spec (MC.tla defines the hunting
\* layouts): session i belongs to client i when there is one, every session uses one key,
\* and every logical write uses one session.
BaseSessClient == [i \in Sess |-> IF i \in Client THEN i ELSE CHOOSE c \in Client : TRUE]
BaseSessKey    == [i \in Sess |-> CHOOSE k \in Key : TRUE]
BaseWriteSess  == [w \in Write |-> CHOOSE i \in Sess : TRUE]
BaseConstraint == now <= LEASE

-----------------------------------------------------------------------------
(***************************************************************************)
(* Invariants                                                              *)
(***************************************************************************)

\* ---- Standard protocol properties (docs/spec.md section 2) ----

\* P1: at most one session of a key judges its lease valid (core state = Shared.state)
MutualExclusion ==
    \A i, j \in Sess :
        (i # j /\ SessKey[i] = SessKey[j]) => ~(IsValid(cs[i], now) /\ IsValid(cs[j], now))

\* P2: the store's fence never decreases; every handed-out lease's fence is larger than
\* every earlier one's on the key
FenceMonotone == ~bad.p2

\* P3: successful fenced operations are by the session the record names, in fence order
FencedOrdered == ~bad.p3

\* P4: a write that keeps the fence is by the record's owner
OwnerOnly == ~bad.p4

\* P5: no spurious loss
NoSpuriousLoss == ~bad.p5

\* ---- Extension invariants (brief section 5) ----

\* spec 1.4 adapter contract: Ok => applied; Fatal/Retry/Rejected => not applied (now or
\* later); Conflict(r) => the condition fails against r, and r is the write or later
AdapterPromise == ~bad.adapter

\* spec 1.3 / dynamodb.rs:12-14: Unknown only for a request that may have reached DynamoDB
NoUnknownWithoutTransmission == ~bad.noXmit

\* store.rs:44-59: Applied only if this call applied; Unknown only if it may have
FencedDefiniteHonest == ~bad.honest

\* README.md:184 + spec 1.4 "applied at most once": a logical write recovered by
\* read-then-retry is applied at most once
LogicalFencedAtMostOnce == \A w \in Write : applied[w] <= 1

\* README.md:138: Expired only if some request of the last hold window got no answer
ExpiredOnlyWhenUnanswered == \A i \in Sess : ~ob[i].expAns

\* README.md:233-235, 239-241: a renewal answered in time extends the lease before it
\* lapses, and one failed renewal can be retried before the lease runs out
RenewalAnsweredInTimeExtends == \A i \in Sess : ~ob[i].lateOk /\ ~ob[i].expEarly

\* client.rs:816-824, README.md:116 intent: a handed-out lease can still be renewed in time
HandOutRenewable ==
    \A i \in Sess : ob[i].handAt # -1 => ob[i].handAt - ob[i].handLs <= HOLD - RPC

\* README.md:114-116, 7d867d8/16aea01: never a lease that is dead on arrival
NeverDeadOnArrival ==
    \A i \in Sess : ob[i].handAt # -1 =>
        (ob[i].handAt >= ob[i].handLs /\ ob[i].handAt - ob[i].handLs <= HOLD)

\* spec P8 / README.md:110: acquire returns within wait + rpc_timeout (+1 tick for the
\* 1 ms floor), for a caller that keeps polling
AcquireBound ==
    \A i \in Sess : (ob[i].retAt # -1 /\ ~ob[i].everStarved) => ob[i].retAt <= acq[i].dl + RPC + 1

\* client.rs:1023-1037, README.md:199-206, 274, 278
ReleaseResultMatchesRecord ==
    \A i \in Sess : rl[i].pc = "returned" =>
        /\ rl[i].res = "Ok" => (ob[i].relSent \/ ob[i].lost)
        /\ rl[i].res = "ErrNotReleased" => ~ob[i].relSent
        /\ rl[i].res \in {"ErrStore", "ErrStoreStopped", "ErrInternal"} => ~ob[i].relApplied

\* README.md:876-878: after a drop, at most one renewal of the session lands (a release
\* write the caller had requested before dropping release() is not counted: Case A, changelog)
AtMostOneWriteAfterDrop == \A i \in Sess : ob[i].wad <= 1

\* ---- Structural invariants ----
TypeOK ==
    /\ now \in Nat
    /\ \A k \in Key : rec[k].version \in Nat /\ rec[k].fence <= rec[k].version
    /\ net \subseteq Msg
    /\ \A k \in Key : txn[k] \subseteq Msg
    /\ nCalls \in 0..MaxCalls
    /\ \A cid \in CallId : calls[cid].st \in CallSt /\ calls[cid].ans.t \in AnsTags
                           /\ calls[cid].out.t \in OutTags
    /\ \A i \in Sess : /\ acq[i].pc \in {"idle", "callWait", "backoffWait", "sleepWait",
                                         "done", "dropped"}
                       /\ hd[i].pc \in {"none", "init", "outer", "renewChk", "callWait",
                                        "backoffWait", "endA", "endB", "gone"}
                       /\ lz[i].status \in {"Held", "Lost", "Failed", "Expired", "Released"}
                       /\ lz[i].chan \in {"empty", "req", "orphan"}
                       /\ lz[i].replyTx \in {"none", "chan", "orphan", "holder", "sent", "dropped"}
                       /\ rl[i].pc \in {"none", "reserve", "push", "await", "fallback",
                                        "returned", "dropped"}
                       /\ cs[i].tag \in {"Idle", "Reading", "Waiting", "Writing", "Resolving",
                                         "Holding", "Renewing", "RenewResolving", "Releasing"}

\* The Claim names the session that is acquiring or holds a live Lease of the key
ClaimConsistent ==
    \A c \in Client, k \in Key :
        claim[c][k] # 0 =>
            LET i == claim[c][k] IN
            /\ SessClient[i] = c /\ SessKey[i] = k
            /\ \/ acq[i].pc \in {"callWait", "backoffWait", "sleepWait"}
               \/ acq[i].res = "lease" /\ ~lz[i].dropped

\* A driver process waits for at most one store call, which is its own
OneCallPerProcess ==
    \A i \in Sess :
        /\ acq[i].pc = "callWait" => (acq[i].cid \in 1..nCalls /\ calls[acq[i].cid].sess = i
                                      /\ calls[acq[i].cid].role = "acq")
        /\ hd[i].pc = "callWait" => (hd[i].cid \in 1..nCalls /\ calls[hd[i].cid].sess = i
                                     /\ calls[hd[i].cid].role = "holder")

\* Status leaves Held only in the End code
StatusOnlyFromEnd ==
    \A i \in Sess : lz[i].status # "Held" => hd[i].pc \in {"endB", "gone"}

\* The holder's state is a holder state (or Idle once ended) after hand-out
HolderStateShape ==
    \A i \in Sess : hd[i].pc \in {"outer", "renewChk", "callWait", "backoffWait"} =>
        cs[i].tag \in HolderTags \cup {"Releasing"}

\* A reply sender is held by the holder only while the holder runs
ReplyHeldByLiveHolder ==
    \A i \in Sess : lz[i].replyTx = "holder" => hd[i].pc \notin {"none", "gone"}

\* Allocated call ids are in use, unallocated ones are empty
CallsAllocated ==
    \A cid \in CallId : (cid <= nCalls) <=> (calls[cid].kind # "none")

\* The store record's fence never exceeds its version (fence = version at acquisition,
\* lib.rs:330-336; renewals bump only the version, lib.rs:390-398)
FenceBelowVersion ==
    \A k \in Key : ~IsAbsent(rec[k]) => (rec[k].fence >= 1 /\ rec[k].fence <= rec[k].version)
=============================================================================
