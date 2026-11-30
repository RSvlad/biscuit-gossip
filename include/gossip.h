/*
 * gossip.h - gossip round, message handling, JOIN, LEAVE (spec 7.1, 7.4, 10).
 *
 * Owner: Dev B (issues #8, #9, #11).  node.c calls gossip_round,
 * gossip_on_message, gossip_tick_join and gossip_leave.  Everything that goes
 * out is sent through node_send() (node.h).
 */
#ifndef GOSSIP_H
#define GOSSIP_H

#include <netinet/in.h>
#include <stdint.h>

#include "common.h"
#include "proto.h"

/*
 * One round (push) (#8, F4, D10, D15).  While n->frozen nothing happens.
 * Otherwise self.heartbeat++ and self.last_update_ms = now, then up to
 * cfg.fanout peers are picked with mem_pick_peers() (ALIVE/SUSPECT, never
 * self) and each one gets its own fresh mem_sample() in a MSG_GOSSIP.  No
 * candidates (alone in the network, or not joined yet) is not an error: the
 * round is skipped quietly (LOG_D).  No blocking calls, no malloc.
 */
void gossip_round(node_t *n);

/*
 * Handles one decoded datagram from another node (#8, D6).  `from` is the
 * source address of the datagram; replies go there, never to the ip:port
 * carried inside a record.
 *   MSG_GOSSIP       merge every record, answer MSG_GOSSIP_REPLY with a fresh sample
 *   MSG_GOSSIP_REPLY merge every record, NO answer (no ping-pong); the first reply
 *                    that comes from cfg.seed_addr sets n->joined
 *   MSG_JOIN         gossip_handle_join()  (#9)
 *   MSG_LEAVE        gossip_handle_leave() (#11)
 * New members are logged at INFO ("discovered member"); state transitions are
 * logged by mem_* (D18), not here.
 */
void gossip_on_message(node_t *n, const msg_t *m, const struct sockaddr_in *from);

/* ---- JOIN (#9, spec 7.4, F2, D2, D17) ---------------------------------------------- */

/*
 * Sends one MSG_JOIN (a single record: self) to cfg.seed_addr, counts it in
 * n->join_tries and logs "join attempt i/JOIN_MAX_TRIES to ip:port".  Does nothing without
 * a seed.  The seed is not written into the table (D2: its id is unknown).
 */
void gossip_join(node_t *n);

/*
 * Join retry timer, called from node_run while cfg.has_seed && !n->joined and
 * now >= n->next_join_at: sends gossip_join() and sets next_join_at = now +
 * JOIN_RETRY_MS.  On the tick after the JOIN_MAX_TRIES-th attempt it logs
 * "seed unreachable" (ERROR), sets exit_code = 3 and running = false; no
 * exit() and no LEAVE (D17).
 */
void gossip_tick_join(node_t *n, uint64_t now_ms);

/*
 * The seed's side: a MSG_JOIN arrived (exactly one record, otherwise ignored).
 * Adds the joiner (mem_upsert; "discovered member" on MEM_ADDED) and always
 * answers MSG_GOSSIP_REPLY with a fresh sample to `from` (D6), also after
 * MEM_IGNORED/MEM_REJECTED.  The same id at another address without a newer
 * incarnation logs "id conflict" (WARN); not fatal.
 */
void gossip_handle_join(node_t *n, const msg_t *m, const struct sockaddr_in *from);

/* ---- LEAVE (#11, spec 7.4, F6, F7, D3, D10, D13) ------------------------------------ */

/*
 * Orderly exit, called once by node_run after the loop when n->leaving is set
 * (`leave`, SIGINT/SIGTERM; never `quit`, D13).  Not joined: nothing is sent.
 * Otherwise self.state = STATE_LEFT and self.heartbeat++ (so the LEFT record is
 * the newest), then a one-record MSG_LEAVE carrying self goes to up to
 * cfg.fanout peers from mem_pick_peers().  No peers / fanout 0: nothing sent.
 * Sent even while frozen (D10, node_send checks n->leaving).
 */
void gossip_leave(node_t *n);

/*
 * A MSG_LEAVE arrived: the single STATE_LEFT record of the sender is merged
 * with mem_upsert (D3 rules 3b/4 set LEFT; an unknown sender becomes a LEFT
 * tombstone).  Anything else than one LEFT record about the sender is ignored.
 * No answer (D6).  LEFT members get no more gossip (mem_pick_peers).
 */
void gossip_handle_leave(node_t *n, const msg_t *m);

#endif /* GOSSIP_H */
