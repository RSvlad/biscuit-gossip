/*
 * node.h - event loop, timers, the single send point (issue #6; D9..D13).
 *
 * One process == one node: a single thread blocked only in poll() on the UDP
 * socket and stdin.  node.c is the only module (besides net.c) that touches
 * the socket; everyone else sends through node_send().  No dynamic allocation.
 */
#ifndef NODE_H
#define NODE_H

#include <netinet/in.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/types.h>

#include "cli.h"
#include "common.h"

/*
 * Prepares *n (zeroed first): self (id, role, bind address as ip/port,
 * STATE_ALIVE, heartbeat 0, incarnation = (uint32_t)time(NULL), D5), mem_init,
 * net_open on cfg->bind_addr, next_gossip_at = now + gossip_ms,
 * next_failure_check_at = now + gossip_ms, running = true, joined = !has_seed,
 * join_tries = 0, next_join_at = now, exit_code = 0.
 * If the bind port is 0 (tests), the port chosen by the kernel is stored in
 * self.port and cfg.bind_addr.  Returns 0, or -1 (reason logged at ERROR; the
 * socket is not left open).
 */
int node_init(node_t *n, const config_t *cfg, uint32_t id, uint8_t role);

/*
 * Runs the loop until n->running is false and returns the process exit status
 * (D17, #36), which is also left in n->exit_code:
 *   0  orderly stop: `quit`, `leave`, SIGINT/SIGTERM;
 *   1  loop error: poll() failed (other than EINTR) or the UDP socket is
 *      invalid (POLLNVAL);
 *   3  JOIN exhausted: gossip_tick_join gave up after JOIN_MAX_TRIES (#9).
 * (2 = bad arguments is decided by main before node_run is called.)
 * Installs the signal handlers (sigaction): SIGINT/SIGTERM request an orderly
 * leave, SIGPIPE is ignored.  gossip_leave() is called once before returning
 * only if n->leaving is set and exit_code is still 0 - never after a loop
 * error or an exhausted JOIN.  main returns this value.
 */
int node_run(node_t *n);

/* Closes the socket.  Nothing is freed because nothing was allocated. */
void node_shutdown(node_t *n);

/*
 * The ONLY place that sends (D12).  Encodes with proto_encode, applies --loss,
 * hands the datagram to net_send and updates stats.
 *   - frozen (D10): nothing is sent, returns 0 - unless n->leaving is set.
 *   - dropped by --loss: stats.dropped_loss++, not counted as sent, returns 0.
 *   - otherwise returns the number of bytes sent, or -1 on an encode/send error
 *     (nothing is counted then).
 */
ssize_t node_send(node_t *n, const struct sockaddr_in *to, uint8_t type,
                  const member_t *entries, uint16_t count);

/* Same effect as the `leave` command: leaving = true, running = false (D13). */
void node_request_leave(node_t *n);

/* ---- extension: loop internals, exposed for tests/test_node.c (#37) ---------- */

/*
 * Called when now >= deadline; returns the next deadline (D11): deadline + period,
 * or now + period if the node is more than one period late (no burst of rounds
 * after a stall).
 */
uint64_t node_advance_deadline(uint64_t deadline, uint64_t now, uint64_t period);

/*
 * poll() timeout: milliseconds until the nearest timer, in [0, 1000].  While
 * frozen (D10) the gossip and failure timers are ignored (they would never be
 * served, so poll() would spin); a pending JOIN retry still counts.
 */
int node_ms_until_next_timer(const node_t *n, uint64_t now);

/*
 * Reads up to 64 datagrams from n->fd (until EAGAIN).  Valid ones are counted in
 * stats.recv[type] / bytes_recv and handed to gossip_on_message, except those
 * carrying our own node_id (counted, then ignored).  Undecodable or longer than
 * MAX_DATAGRAM: stats.dropped_malformed++.
 */
void node_drain_socket(node_t *n);

/* Assembles stdin lines from arbitrary read() chunks. Zero it before first use. */
typedef struct {
    char buf[CLI_MAX_LINE + 1];
    size_t len;
    bool discarding; /* inside a line that was too long: skip up to the next '\n' */
} node_line_buf_t;

/*
 * Feeds one chunk.  Every complete line (a trailing "\r" is stripped) goes to
 * cli_handle_line(n, line, out); a partial line is kept for the next chunk.  A
 * line longer than CLI_MAX_LINE is discarded and answered with one
 * "ERR line too long" when its '\n' arrives.  Stops as soon as n->running is
 * false (bytes after `quit`/`leave` are not executed).
 */
void node_feed_stdin(node_t *n, node_line_buf_t *lb, const char *data, size_t len, FILE *out);

/*
 * stdin reached EOF.  An unterminated last line is executed as if it ended with
 * '\n' (`printf quit | biscuitd ...` works); one that was already too long gets
 * "ERR line too long".  The buffer is left empty.  The node keeps running (D9).
 */
void node_stdin_eof(node_t *n, node_line_buf_t *lb, FILE *out);

#endif /* NODE_H */
