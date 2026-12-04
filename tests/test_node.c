/*
 * test_node.c - node.c unit tests (issues #36, #37).
 *
 * node_run exit status (#36, D17):
 *   0  orderly stop (`quit`, `leave`, SIGINT/SIGTERM)
 *   1  loop error (poll() failure / invalid UDP socket)
 *   3  JOIN exhausted (#9)
 * Each case is set up so that node_run returns after at most one poll() with a
 * zero timeout: nothing sleeps.  stdin is /dev/null so the CLI sees EOF at once.
 *
 * node internals (#37): node_init, node_send (D10, D12), node_drain_socket,
 * stdin line assembly, timers (D11).  Everything runs over loopback on
 * ephemeral ports (port 0); the only wait is a poll() until a datagram that
 * was already sent becomes readable.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "check.h"
#include "cli.h"
#include "net.h"
#include "node.h"
#include "node_internal.h"
#include "proto.h"
#include "util.h"

#define WAIT_MS 2000 /* upper bound only: poll() returns as soon as data is there */

static void make_node(node_t *n, uint32_t id, const struct sockaddr_in *seed)
{
    config_t cfg;

    config_defaults(&cfg);
    cfg.bind_addr.sin_family = AF_INET;
    cfg.bind_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    cfg.bind_addr.sin_port = 0;
    if (seed != NULL) {
        cfg.has_seed = true;
        cfg.seed_addr = *seed;
    }
    CHECK(node_init(n, &cfg, id, ROLE_MIXER) == 0);
}

/* `quit`: running already false -> 0, no LEAVE. */
static void test_quit_returns_0(void)
{
    static node_t n;

    make_node(&n, 1, NULL);
    n.running = false;
    CHECK_EQ_U64(node_run(&n), 0);
    CHECK_EQ_U64(n.exit_code, 0);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);
    node_shutdown(&n);
}

/* `leave` (and SIGINT/SIGTERM, which set the same flags): orderly -> 0. */
static void test_leave_returns_0(void)
{
    static node_t n;

    make_node(&n, 2, NULL);
    node_request_leave(&n);
    CHECK_EQ_U64(node_run(&n), 0);
    CHECK_EQ_U64(n.exit_code, 0);
    CHECK(n.leaving);
    node_shutdown(&n);
}

/*
 * Loop error: the UDP socket is closed under the loop, so poll() reports
 * POLLNVAL on it -> 1.  leaving is set as well to check that no LEAVE is
 * attempted after an error (exit_code != 0 suppresses gossip_leave).
 */
static void test_invalid_socket_returns_1(void)
{
    static node_t n;
    int fd;

    make_node(&n, 3, NULL);
    fd = n.fd;
    net_close(fd); /* n.fd keeps the now-invalid descriptor number */

    CHECK_EQ_U64(node_run(&n), 1);
    CHECK_EQ_U64(n.exit_code, 1);
    CHECK(!n.running);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);

    n.fd = -1; /* already closed; node_shutdown must not close a reused number */
    node_shutdown(&n);
}

/* Error wins over a pending orderly leave: still 1 and no LEAVE. */
static void test_error_beats_leave(void)
{
    static node_t n;

    make_node(&n, 4, NULL);
    net_close(n.fd);
    n.leaving = true; /* e.g. a `leave` typed right before the socket broke */

    CHECK_EQ_U64(node_run(&n), 1);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);

    n.fd = -1;
    node_shutdown(&n);
}

/* JOIN exhausted: the tick after the last attempt gives up -> 3, no LEAVE (#9). */
static void test_join_exhausted_returns_3(void)
{
    static node_t n;
    struct sockaddr_in seed;

    memset(&seed, 0, sizeof seed);
    seed.sin_family = AF_INET;
    seed.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    seed.sin_port = htons(9); /* never contacted: all attempts are already used */

    make_node(&n, 5, &seed);
    n.join_tries = JOIN_MAX_TRIES;
    n.next_join_at = now_ms();

    CHECK_EQ_U64(node_run(&n), 3);
    CHECK_EQ_U64(n.exit_code, 3);
    CHECK(!n.leaving);
    CHECK_EQ_U64(n.stats.sent[MSG_JOIN], 0);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);
    node_shutdown(&n);
}

/* ==== #37: helpers ============================================================ */

/* The descriptor number the next open() would get: equal before/after == no leak. */
static int next_fd(void)
{
    int fd = dup(STDIN_FILENO);

    if (fd >= 0) {
        close(fd);
    }
    return fd;
}

/* Waits (at most WAIT_MS) until fd is readable; true if it is. */
static bool wait_readable(int fd)
{
    struct pollfd p;

    p.fd = fd;
    p.events = POLLIN;
    p.revents = 0;
    return poll(&p, 1, WAIT_MS) == 1 && (p.revents & POLLIN);
}

/* A loopback UDP socket on an ephemeral port; *addr gets its address. */
static int open_peer(struct sockaddr_in *addr)
{
    socklen_t len = sizeof *addr;
    int fd = net_open("127.0.0.1", 0);

    CHECK(fd >= 0);
    memset(addr, 0, sizeof *addr);
    CHECK(getsockname(fd, (struct sockaddr *)addr, &len) == 0);
    return fd;
}

static member_t make_entry(uint32_t id, const struct sockaddr_in *addr)
{
    member_t m;

    memset(&m, 0, sizeof m);
    m.node_id = id;
    m.ip = addr->sin_addr;
    m.port = ntohs(addr->sin_port);
    m.role = ROLE_OVEN;
    m.state = STATE_ALIVE;
    m.incarnation = 1;
    m.heartbeat = 1;
    return m;
}

/* Sends raw bytes from peer fd to the node and waits until the node's socket is readable. */
static void send_raw(int from_fd, const node_t *n, const uint8_t *buf, size_t len)
{
    CHECK_EQ_U64(net_send(from_fd, &n->cfg.bind_addr, buf, len), len);
    CHECK(wait_readable(n->fd));
}

/* Returns everything written to f since the last call (f is emptied). */
static const char *take_output(FILE *f)
{
    static char text[4096];
    size_t got;

    fflush(f);
    rewind(f);
    got = fread(text, 1, sizeof text - 1, f);
    text[got] = '\0';
    CHECK(ftruncate(fileno(f), 0) == 0);
    rewind(f);
    return text;
}

/* ==== #37: node_init ========================================================== */

/* Port 0: the kernel's port ends up in self.port and in cfg.bind_addr. */
static void test_init_ephemeral_port(void)
{
    static node_t n;
    struct sockaddr_in bound;
    socklen_t len = sizeof bound;

    make_node(&n, 7, NULL);
    CHECK(n.fd >= 0);
    CHECK(n.self.port != 0);
    CHECK_EQ_U64(ntohs(n.cfg.bind_addr.sin_port), n.self.port);
    CHECK(getsockname(n.fd, (struct sockaddr *)&bound, &len) == 0);
    CHECK_EQ_U64(ntohs(bound.sin_port), n.self.port);
    CHECK_EQ_U64(n.self.ip.s_addr, htonl(INADDR_LOOPBACK));
    CHECK_EQ_U64(n.self.node_id, 7);
    CHECK_EQ_U64(n.self.state, STATE_ALIVE);
    CHECK_EQ_U64(n.self.heartbeat, 0);
    CHECK_EQ_U64(n.count, 0);
    CHECK(n.running);
    CHECK(n.joined); /* no seed: first node of the network */
    CHECK(!n.frozen);
    CHECK(!n.leaving);
    node_shutdown(&n);
    CHECK_EQ_U64(n.fd, (uint64_t)-1);
}

/* True if net.ipv4.ip_nonlocal_bind is on (binding to a non-local address succeeds). */
static bool nonlocal_bind_enabled(void)
{
    FILE *f = fopen("/proc/sys/net/ipv4/ip_nonlocal_bind", "r");
    int c;

    if (f == NULL) {
        return false; /* not Linux, or no /proc: assume the default (off) */
    }
    c = fgetc(f);
    fclose(f);
    return c != EOF && c != '0';
}

/* Invalid arguments: -1 and no socket is opened (the next fd number is unchanged). */
static void test_init_rejects_bad_config(void)
{
    static node_t n;
    config_t cfg;
    int before = next_fd();

    config_defaults(&cfg);
    cfg.bind_addr.sin_family = AF_INET;
    cfg.bind_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    cfg.bind_addr.sin_port = 0;

    CHECK(node_init(&n, &cfg, 1, ROLE_MAX + 1) == -1);
    CHECK_EQ_U64(next_fd(), before);

    cfg.gossip_ms = 0;
    CHECK(node_init(&n, &cfg, 1, ROLE_MIXER) == -1);
    CHECK_EQ_U64(next_fd(), before);

    CHECK(node_init(NULL, &cfg, 1, ROLE_MIXER) == -1);
    CHECK(node_init(&n, NULL, 1, ROLE_MIXER) == -1);

    /*
     * bind fails (192.0.2.1, TEST-NET-1, is not a local address): -1, fd = -1, no
     * leak.  With net.ipv4.ip_nonlocal_bind=1 the kernel accepts that bind, so the
     * case is skipped there.
     */
    if (nonlocal_bind_enabled()) {
        fputs("test_node: ip_nonlocal_bind=1, bind-failure case skipped\n", stderr);
        return;
    }
    config_defaults(&cfg);
    cfg.bind_addr.sin_family = AF_INET;
    cfg.bind_addr.sin_addr.s_addr = htonl(0xC0000201u);
    cfg.bind_addr.sin_port = 0;
    CHECK(node_init(&n, &cfg, 1, ROLE_MIXER) == -1);
    CHECK_EQ_U64(n.fd, (uint64_t)-1);
    CHECK_EQ_U64(next_fd(), before);
}

/* ==== #37: node_send (D10, D12) ================================================ */

/* Normal send: returns the length, counts sent[type] and bytes_sent, the datagram arrives. */
static void test_send_normal(void)
{
    static node_t n;
    static msg_t msg;
    struct sockaddr_in peer, from;
    uint8_t buf[MAX_DATAGRAM + 1];
    int pfd = open_peer(&peer);
    const size_t expect = PROTO_HEADER_LEN + PROTO_ENTRY_LEN;

    make_node(&n, 20, NULL);
    CHECK_EQ_U64(node_send(&n, &peer, MSG_GOSSIP, &n.self, 1), expect);
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP], 1);
    CHECK_EQ_U64(n.stats.bytes_sent, expect);
    CHECK_EQ_U64(n.stats.dropped_loss, 0);

    CHECK(wait_readable(pfd));
    CHECK_EQ_U64(net_recv(pfd, buf, sizeof buf, &from), expect);
    CHECK(proto_decode(buf, expect, &msg) == PROTO_OK);
    CHECK_EQ_U64(msg.type, MSG_GOSSIP);
    CHECK_EQ_U64(msg.sender_id, 20);
    CHECK_EQ_U64(ntohs(from.sin_port), n.self.port);

    net_close(pfd);
    node_shutdown(&n);
}

/* frozen: nothing is sent and nothing is counted - except while leaving (LEAVE wins). */
static void test_send_frozen(void)
{
    static node_t n;
    static msg_t msg;
    struct sockaddr_in peer, from;
    uint8_t buf[MAX_DATAGRAM + 1];
    int pfd = open_peer(&peer);
    member_t left;
    ssize_t len;

    make_node(&n, 21, NULL);
    n.frozen = true;
    CHECK_EQ_U64(node_send(&n, &peer, MSG_GOSSIP, &n.self, 1), 0);
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP], 0);
    CHECK_EQ_U64(n.stats.bytes_sent, 0);
    CHECK_EQ_U64(n.stats.dropped_loss, 0);

    left = n.self;
    left.state = STATE_LEFT;
    n.leaving = true;
    CHECK(node_send(&n, &peer, MSG_LEAVE, &left, 1) > 0);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 1);

    /* loopback keeps order: the first datagram is the LEAVE, so the GOSSIP never left */
    CHECK(wait_readable(pfd));
    len = net_recv(pfd, buf, sizeof buf, &from);
    CHECK(len > 0 && proto_decode(buf, (size_t)len, &msg) == PROTO_OK);
    CHECK_EQ_U64(msg.type, MSG_LEAVE);
    CHECK(net_recv(pfd, buf, sizeof buf, &from) < 0);

    net_close(pfd);
    node_shutdown(&n);
}

/* --loss 1.0: every send is dropped, counted in dropped_loss, never in sent. */
static void test_send_loss(void)
{
    static node_t n;
    static msg_t msg;
    struct sockaddr_in peer, from;
    uint8_t buf[MAX_DATAGRAM + 1];
    int pfd = open_peer(&peer);
    ssize_t len;

    make_node(&n, 22, NULL);
    n.cfg.loss = 1.0;
    for (uint8_t t = MSG_JOIN; t <= MSG_TYPE_MAX; t++) {
        member_t e = n.self;
        if (t == MSG_LEAVE) {
            e.state = STATE_LEFT;
        }
        CHECK_EQ_U64(node_send(&n, &peer, t, &e, 1), 0);
        CHECK_EQ_U64(n.stats.sent[t], 0);
    }
    CHECK_EQ_U64(n.stats.dropped_loss, MSG_TYPE_MAX);
    CHECK_EQ_U64(n.stats.bytes_sent, 0);

    /* back to loss 0: the first datagram the peer sees is this one */
    n.cfg.loss = 0.0;
    CHECK(node_send(&n, &peer, MSG_GOSSIP_REPLY, &n.self, 1) > 0);
    CHECK(wait_readable(pfd));
    len = net_recv(pfd, buf, sizeof buf, &from);
    CHECK(len > 0 && proto_decode(buf, (size_t)len, &msg) == PROTO_OK);
    CHECK_EQ_U64(msg.type, MSG_GOSSIP_REPLY);
    CHECK(net_recv(pfd, buf, sizeof buf, &from) < 0);
    CHECK_EQ_U64(n.stats.dropped_loss, MSG_TYPE_MAX);

    net_close(pfd);
    node_shutdown(&n);
}

/* An encode error (count > MAX_ENTRIES_MSG) returns -1 and counts nothing. */
static void test_send_encode_error(void)
{
    static node_t n;
    static member_t many[MAX_ENTRIES_MSG + 1];
    struct sockaddr_in to;

    /* encoding fails before anything is sent, so no receiving socket is needed */
    memset(&to, 0, sizeof to);
    to.sin_family = AF_INET;
    to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    to.sin_port = htons(9);

    make_node(&n, 23, NULL);
    CHECK(node_send(&n, &to, MSG_GOSSIP, many, MAX_ENTRIES_MSG + 1) == -1);
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP], 0);
    CHECK_EQ_U64(n.stats.bytes_sent, 0);

    node_shutdown(&n);
}

/* ==== #37: receiving (node_drain_socket) ======================================= */

/* A valid GOSSIP: recv[type]++, bytes_recv, merged into the table, answered with a REPLY. */
static void test_drain_valid(void)
{
    static node_t n;
    static msg_t reply;
    struct sockaddr_in peer, from;
    uint8_t buf[MAX_DATAGRAM + 1];
    int pfd = open_peer(&peer);
    member_t e = make_entry(99, &peer);
    size_t len;
    ssize_t got;

    make_node(&n, 30, NULL);
    len = proto_encode(buf, sizeof buf, MSG_GOSSIP, 99, &e, 1);
    CHECK(len > 0);
    send_raw(pfd, &n, buf, len);

    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.recv[MSG_GOSSIP], 1);
    CHECK_EQ_U64(n.stats.bytes_recv, len);
    CHECK_EQ_U64(n.stats.dropped_malformed, 0);
    CHECK_EQ_U64(n.count, 1);
    CHECK_EQ_U64(n.table[0].node_id, 99);
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP_REPLY], 1); /* pull answer (D6) */

    /* ... and the sender received exactly that REPLY from node 30 */
    CHECK(wait_readable(pfd));
    got = net_recv(pfd, buf, sizeof buf, &from);
    CHECK(got > 0 && proto_decode(buf, (size_t)got, &reply) == PROTO_OK);
    CHECK_EQ_U64(reply.type, MSG_GOSSIP_REPLY);
    CHECK_EQ_U64(reply.sender_id, 30);
    CHECK_EQ_U64(ntohs(from.sin_port), n.self.port);

    net_close(pfd);
    node_shutdown(&n);
}

/* Garbage and oversized datagrams: dropped_malformed++, nothing received or merged. */
static void test_drain_malformed_and_oversized(void)
{
    static node_t n;
    static uint8_t big[2 * MAX_DATAGRAM];
    struct sockaddr_in peer;
    uint8_t buf[MAX_DATAGRAM];
    const char junk[] = "not a biscuit";
    int pfd = open_peer(&peer);
    member_t e = make_entry(98, &peer);
    size_t len;

    make_node(&n, 31, NULL);

    send_raw(pfd, &n, (const uint8_t *)junk, sizeof junk - 1);
    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.dropped_malformed, 1);

    /* a valid message padded to MAX_DATAGRAM + 1 and to 2 * MAX_DATAGRAM (kernel truncates) */
    len = proto_encode(buf, sizeof buf, MSG_GOSSIP, 98, &e, 1);
    CHECK(len > 0);
    memcpy(big, buf, len);
    send_raw(pfd, &n, big, MAX_DATAGRAM + 1);
    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.dropped_malformed, 2);
    send_raw(pfd, &n, big, sizeof big);
    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.dropped_malformed, 3);

    /* exactly MAX_DATAGRAM bytes is not "oversized", but still undecodable */
    send_raw(pfd, &n, big, MAX_DATAGRAM);
    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.dropped_malformed, 4);

    for (int t = 0; t <= MSG_TYPE_MAX; t++) {
        CHECK_EQ_U64(n.stats.recv[t], 0);
    }
    CHECK_EQ_U64(n.stats.bytes_recv, 0);
    CHECK_EQ_U64(n.count, 0);
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP_REPLY], 0);

    net_close(pfd);
    node_shutdown(&n);
}

/* Several queued datagrams are all read by one call, and the socket is left empty. */
static void test_drain_reads_until_empty(void)
{
    static node_t n;
    struct sockaddr_in peer, from;
    uint8_t buf[MAX_DATAGRAM + 1];
    const uint8_t junk[3] = {1, 2, 3};
    int pfd = open_peer(&peer);

    make_node(&n, 32, NULL);
    for (int i = 0; i < 5; i++) {
        send_raw(pfd, &n, junk, sizeof junk);
    }
    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.dropped_malformed, 5);
    errno = 0;
    CHECK(net_recv(n.fd, buf, sizeof buf, &from) < 0);
    CHECK(errno == EAGAIN || errno == EWOULDBLOCK);

    node_drain_socket(&n); /* empty socket: returns at once, nothing changes */
    CHECK_EQ_U64(n.stats.dropped_malformed, 5);

    net_close(pfd);
    node_shutdown(&n);
}

/* A datagram carrying our own node_id is counted but otherwise ignored. */
static void test_drain_own_id_ignored(void)
{
    static node_t n;
    struct sockaddr_in peer;
    uint8_t buf[MAX_DATAGRAM];
    int pfd = open_peer(&peer);
    member_t e = make_entry(77, &peer);
    size_t len;

    make_node(&n, 33, NULL);
    len = proto_encode(buf, sizeof buf, MSG_GOSSIP, 33, &e, 1); /* sender_id == self */
    CHECK(len > 0);
    send_raw(pfd, &n, buf, len);

    node_drain_socket(&n);
    CHECK_EQ_U64(n.stats.recv[MSG_GOSSIP], 1);
    CHECK_EQ_U64(n.stats.dropped_malformed, 0);
    CHECK_EQ_U64(n.count, 0);                        /* 77 was not merged */
    CHECK_EQ_U64(n.stats.sent[MSG_GOSSIP_REPLY], 0); /* and not answered */

    net_close(pfd);
    node_shutdown(&n);
}

/* ==== #37: stdin line assembly ================================================= */

static void feed(node_t *n, node_line_buf_t *lb, const char *s, FILE *out)
{
    node_feed_stdin(n, lb, s, strlen(s), out);
}

/* Lines split over chunks are assembled; "\r\n" works; empty lines are ignored. */
static void test_stdin_partial_and_crlf(void)
{
    static node_t n;
    static node_line_buf_t lb;
    FILE *out = tmpfile();

    CHECK(out != NULL);
    if (out == NULL) {
        return;
    }
    make_node(&n, 40, NULL);
    memset(&lb, 0, sizeof lb);

    feed(&n, &lb, "fa", out);
    CHECK_STR_EQ(take_output(out), ""); /* nothing until the '\n' */
    CHECK(!n.frozen);
    feed(&n, &lb, "il\nreco", out);
    CHECK_STR_EQ(take_output(out), "OK frozen\n");
    CHECK(n.frozen);
    feed(&n, &lb, "ver\n", out);
    CHECK_STR_EQ(take_output(out), "OK recovered\n");
    CHECK(!n.frozen);

    feed(&n, &lb, "fail\r\n", out); /* '\r' is stripped */
    CHECK_STR_EQ(take_output(out), "OK frozen\n");
    feed(&n, &lb, "recover\r", out); /* '\r' and '\n' in different chunks */
    feed(&n, &lb, "\n", out);
    CHECK_STR_EQ(take_output(out), "OK recovered\n");

    feed(&n, &lb, "\n\r\n\n", out); /* empty lines: no answer */
    CHECK_STR_EQ(take_output(out), "");

    for (const char *p = "fail\n"; *p != '\0'; p++) { /* one byte per chunk */
        node_feed_stdin(&n, &lb, p, 1, out);
    }
    CHECK_STR_EQ(take_output(out), "OK frozen\n");

    fclose(out);
    node_shutdown(&n);
}

/* Too long: one "ERR line too long" per line, in any chunking; the next line works. */
static void test_stdin_line_too_long(void)
{
    static node_t n;
    static node_line_buf_t lb;
    static char longline[3 * CLI_MAX_LINE];
    FILE *out = tmpfile();
    const char *text;

    CHECK(out != NULL);
    if (out == NULL) {
        return;
    }
    make_node(&n, 41, NULL);
    memset(&lb, 0, sizeof lb);
    memset(longline, 'x', sizeof longline);

    /* 3 * CLI_MAX_LINE bytes, fed in 256-byte chunks like read() would */
    for (size_t off = 0; off < sizeof longline; off += 256) {
        size_t k = sizeof longline - off < 256 ? sizeof longline - off : 256;
        node_feed_stdin(&n, &lb, longline + off, k, out);
    }
    CHECK_STR_EQ(take_output(out), ""); /* answered only when the line ends */
    feed(&n, &lb, "\nfail\n", out);
    CHECK_STR_EQ(take_output(out), "ERR line too long\nOK frozen\n");

    /* CLI_MAX_LINE + 1 bytes: the first length that node.c itself discards */
    node_feed_stdin(&n, &lb, longline, CLI_MAX_LINE + 1, out);
    feed(&n, &lb, "\r\n", out);
    CHECK_STR_EQ(take_output(out), "ERR line too long\n");

    /* exactly CLI_MAX_LINE bytes: kept by node.c, refused by cli_exec - same answer */
    node_feed_stdin(&n, &lb, longline, CLI_MAX_LINE, out);
    feed(&n, &lb, "\n", out);
    CHECK_STR_EQ(take_output(out), "ERR line too long\n");

    /* CLI_MAX_LINE - 1 bytes: an ordinary (unknown) command */
    node_feed_stdin(&n, &lb, longline, CLI_MAX_LINE - 1, out);
    feed(&n, &lb, "\n", out);
    text = take_output(out);
    CHECK(strncmp(text, "ERR unknown command", 19) == 0);

    fclose(out);
    node_shutdown(&n);
}

/* Bytes after `quit` in the same chunk are not executed. */
static void test_stdin_stops_after_quit(void)
{
    static node_t n;
    static node_line_buf_t lb;
    FILE *out = tmpfile();

    CHECK(out != NULL);
    if (out == NULL) {
        return;
    }
    make_node(&n, 42, NULL);
    memset(&lb, 0, sizeof lb);

    feed(&n, &lb, "quit\nfail\n", out);
    CHECK_STR_EQ(take_output(out), "OK bye\n");
    CHECK(!n.running);
    CHECK(!n.frozen);

    fclose(out);
    node_shutdown(&n);
}

/* EOF: an unterminated last line is executed; a too-long one gets ERR; empty: nothing. */
static void test_stdin_eof(void)
{
    static node_t n;
    static node_line_buf_t lb;
    static char longline[CLI_MAX_LINE + 10];
    FILE *out = tmpfile();

    CHECK(out != NULL);
    if (out == NULL) {
        return;
    }
    make_node(&n, 43, NULL);
    memset(&lb, 0, sizeof lb);

    node_stdin_eof(&n, &lb, out); /* nothing pending */
    CHECK_STR_EQ(take_output(out), "");

    feed(&n, &lb, "fail", out);
    CHECK_STR_EQ(take_output(out), "");
    node_stdin_eof(&n, &lb, out);
    CHECK_STR_EQ(take_output(out), "OK frozen\n");
    CHECK(n.frozen);
    CHECK_EQ_U64(lb.len, 0);

    feed(&n, &lb, "recover\r", out); /* "\r" before EOF is stripped too */
    node_stdin_eof(&n, &lb, out);
    CHECK_STR_EQ(take_output(out), "OK recovered\n");

    memset(longline, 'y', sizeof longline);
    node_feed_stdin(&n, &lb, longline, sizeof longline, out);
    node_stdin_eof(&n, &lb, out);
    CHECK_STR_EQ(take_output(out), "ERR line too long\n");
    CHECK(!lb.discarding);
    CHECK_EQ_U64(lb.len, 0);
    CHECK(n.running); /* D9: EOF does not stop the node */

    fclose(out);
    node_shutdown(&n);
}

/* ==== #37: timers (D11) ======================================================== */

static void test_advance_deadline(void)
{
    /* on time or less than one period late: keep the grid */
    CHECK_EQ_U64(node_advance_deadline(1000, 1000, 100), 1100);
    CHECK_EQ_U64(node_advance_deadline(1000, 1050, 100), 1100);
    CHECK_EQ_U64(node_advance_deadline(1000, 1099, 100), 1100);
    /* exactly one period late: still deadline + period (== now, runs next iteration) */
    CHECK_EQ_U64(node_advance_deadline(1000, 1100, 100), 1100);
    /* more than one period late: restart from now, no burst of rounds (D11) */
    CHECK_EQ_U64(node_advance_deadline(1000, 1101, 100), 1201);
    CHECK_EQ_U64(node_advance_deadline(1000, 60000, 100), 60100);
    /* the result is always in the future of a late `now` by at most one period */
    for (uint64_t now = 1000; now < 1500; now += 7) {
        uint64_t next = node_advance_deadline(1000, now, 100);
        CHECK(next >= now && next <= now + 100);
    }
}

static void test_ms_until_next_timer(void)
{
    static node_t n;
    const uint64_t now = 1000000;
    struct sockaddr_in seed;

    make_node(&n, 50, NULL);

    n.next_gossip_at = now + 300;
    n.next_failure_check_at = now + 200;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 200);
    n.next_gossip_at = now + 150;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 150);

    /* overdue: 0, never negative */
    n.next_gossip_at = now - 5000;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 0);
    n.next_gossip_at = 0;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 0);
    n.next_gossip_at = now;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 0);

    /* far away: capped at 1000 ms */
    n.next_gossip_at = now + 60000;
    n.next_failure_check_at = now + 60000;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 1000);

    /* frozen (D10): overdue gossip/failure timers do not wake the loop */
    n.frozen = true;
    n.next_gossip_at = now - 10;
    n.next_failure_check_at = now - 10;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 1000);

    /* ... but a pending JOIN retry does, and only while not joined */
    memset(&seed, 0, sizeof seed);
    seed.sin_family = AF_INET;
    seed.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    seed.sin_port = htons(9);
    n.cfg.has_seed = true;
    n.cfg.seed_addr = seed;
    n.joined = false;
    n.next_join_at = now + 40;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 40);
    n.joined = true;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 1000);

    n.frozen = false;
    CHECK_EQ_U64(node_ms_until_next_timer(&n, now), 0);

    node_shutdown(&n);
}

int main(void)
{
    log_init(LOG_WARN, 0);
    rng_seed(42);
    if (freopen("/dev/null", "r", stdin) == NULL) { /* node_run polls stdin */
        CHECK(0);
    }

    test_quit_returns_0();
    test_leave_returns_0();
    test_invalid_socket_returns_1();
    test_error_beats_leave();
    test_join_exhausted_returns_3();

    test_init_ephemeral_port();
    test_init_rejects_bad_config();
    test_send_normal();
    test_send_frozen();
    test_send_loss();
    test_send_encode_error();
    test_drain_valid();
    test_drain_malformed_and_oversized();
    test_drain_reads_until_empty();
    test_drain_own_id_ignored();
    test_stdin_partial_and_crlf();
    test_stdin_line_too_long();
    test_stdin_stops_after_quit();
    test_stdin_eof();
    test_advance_deadline();
    test_ms_until_next_timer();

    TEST_MAIN_END();
}
