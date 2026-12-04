---------------------------- MODULE RelaySlots ----------------------------
(***************************************************************************)
(* Model of the app slots in one relay room (apps/relay/src/room.js) and  *)
(* the bridge's eviction of stale sessions of the same device             *)
(* (internal/bridge/android, v0.4.233).                                    *)
(*                                                                         *)
(* A room accepts at most MaxApps app WebSockets; more get HTTP 429.      *)
(* A phone that loses its network keeps no handle to its old socket, but  *)
(* the relay still holds it ("half-open"): such a socket never answers a  *)
(* close frame, so it stays in getWebSockets("app") after being dropped.  *)
(*                                                                         *)
(* CountDropped = TRUE  models the relay before PR #286 (dropped sockets  *)
(*                      still count toward MaxApps).                       *)
(* CountDropped = FALSE models the relay after PR #286 (liveApps()).      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Devices,       \* paired phones
          MaxApps,       \* MAX_APPS in room.js
          MaxSockets,    \* bound on connection attempts, to keep the model finite
          CountDropped   \* see header

VARIABLES sockets,       \* app sockets the relay still holds
          holder,        \* holder[d] = id of the socket phone d uses, 0 = none
          nextId

vars == <<sockets, holder, nextId>>

Socket == [id : 1..MaxSockets, dev : Devices, dropped : BOOLEAN, halfOpen : BOOLEAN]

Counted == Cardinality({s \in sockets : CountDropped \/ ~s.dropped})

Init == /\ sockets = {}
        /\ holder = [d \in Devices |-> 0]
        /\ nextId = 1

\* The phone opens a new app socket. The relay answers 429 when full.
Connect(d) ==
    /\ holder[d] = 0
    /\ nextId <= MaxSockets
    /\ Counted < MaxApps
    /\ sockets' = sockets \cup {[id |-> nextId, dev |-> d, dropped |-> FALSE, halfOpen |-> FALSE]}
    /\ holder' = [holder EXCEPT ![d] = nextId]
    /\ nextId' = nextId + 1

\* Network switch: the phone forgets the socket without a close handshake.
LoseNetwork(d) ==
    /\ holder[d] # 0
    /\ \E s \in sockets :
          /\ s.id = holder[d]
          /\ sockets' = (sockets \ {s}) \cup {[s EXCEPT !.halfOpen = TRUE]}
    /\ holder' = [holder EXCEPT ![d] = 0]
    /\ UNCHANGED nextId

\* The phone closes its socket properly.
PhoneCloses(d) ==
    /\ holder[d] # 0
    /\ sockets' = {s \in sockets : s.id # holder[d]}
    /\ holder' = [holder EXCEPT ![d] = 0]
    /\ UNCHANGED nextId

\* Bridge (v0.4.233): a newer socket of the same device makes the older one
\* stale; the bridge sends CLOSE and the relay marks it dropped.
BridgeEvictStale ==
    \E s, t \in sockets :
        /\ s.dev = t.dev /\ s.id < t.id
        /\ ~s.dropped /\ ~t.dropped
        /\ sockets' = (sockets \ {s}) \cup {[s EXCEPT !.dropped = TRUE]}
        /\ UNCHANGED <<holder, nextId>>

\* A live peer answers the close frame; the relay then forgets the socket.
\* A half-open socket never answers.
CloseAck ==
    \E s \in sockets :
        /\ s.dropped /\ ~s.halfOpen
        /\ sockets' = sockets \ {s}
        /\ holder' = [d \in Devices |-> IF holder[d] = s.id THEN 0 ELSE holder[d]]
        /\ UNCHANGED nextId

Next == \/ \E d \in Devices : Connect(d) \/ LoseNetwork(d) \/ PhoneCloses(d)
        \/ BridgeEvictStale
        \/ CloseAck

Spec == Init /\ [][Next]_vars

TypeOK == /\ sockets \subseteq Socket
          /\ holder \in [Devices -> 0..MaxSockets]
          /\ nextId \in 1..(MaxSockets + 1)

(***************************************************************************)
(* Safety property: no stable lockout.                                    *)
(* A phone without a connection is refused (429) while neither the bridge *)
(* nor a close answer can ever free a slot.                                *)
(***************************************************************************)
Refused(d) == holder[d] = 0 /\ Counted >= MaxApps
Stuck == /\ ~ENABLED BridgeEvictStale
         /\ ~ENABLED CloseAck
NoStableLockout == ~(\E d \in Devices : Refused(d) /\ Stuck)
=============================================================================
