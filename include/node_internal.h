/*
 * node_internal.h - event-loop internals of node.c, exposed only for
 * tests/test_node.c (#37).  Not part of the node API: no other module
 * includes this header.
 */
#ifndef NODE_INTERNAL_H
#define NODE_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "cli.h"
#include "common.h"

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

#endif /* NODE_INTERNAL_H */
