/*
 * main.c - command line (spec 8, issue #12; D8, D9, D17).
 *
 * Parses and validates every argument BEFORE anything is opened, so a bad
 * invocation never creates a socket.  Order: config_defaults -> getopt_long ->
 * validation -> log_init -> node_init -> node_run (installs the signal
 * handlers) -> node_shutdown -> exit status.
 *
 * Exit status (D17): 0 orderly, 1 error during operation (node_init or the
 * loop), 2 bad arguments, 3 seed unreachable after JOIN_MAX_TRIES (#9).
 * Only main decides the exit status; no module calls exit().
 */
#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "common.h"
#include "membership.h"
#include "net.h"
#include "node.h"
#include "util.h"

#define EXIT_ARGS 2 /* D17 */

/*
 * Valid ids are 1 .. 0xFFFFFFFE: 0 and 0xFFFFFFFF are kept free as "no node"
 * sentinels (an unset uint32_t is 0, and ~0 is the usual "invalid" marker),
 * so neither can ever be mistaken for a real station.
 */
#define ID_MIN 1u
#define ID_MAX 0xFFFFFFFEu

#define GOSSIP_MS_MIN 10u /* below this the loop would mostly spin on timers */

enum {
    OPT_ID = 256,
    OPT_ROLE,
    OPT_BIND,
    OPT_SEED,
    OPT_GOSSIP_MS,
    OPT_FANOUT,
    OPT_SUSPECT_MS,
    OPT_FAIL_MS,
    OPT_CLEANUP_MS,
    OPT_LOSS,
    OPT_VERBOSE,
    OPT_RNG_SEED,
    OPT_HELP,
    OPT_END_
};

static const struct option g_long_opts[] = {
    {"id", required_argument, NULL, OPT_ID},
    {"role", required_argument, NULL, OPT_ROLE},
    {"bind", required_argument, NULL, OPT_BIND},
    {"seed", required_argument, NULL, OPT_SEED},
    {"gossip-ms", required_argument, NULL, OPT_GOSSIP_MS},
    {"fanout", required_argument, NULL, OPT_FANOUT},
    {"suspect-ms", required_argument, NULL, OPT_SUSPECT_MS},
    {"fail-ms", required_argument, NULL, OPT_FAIL_MS},
    {"cleanup-ms", required_argument, NULL, OPT_CLEANUP_MS},
    {"loss", required_argument, NULL, OPT_LOSS},
    {"verbose", no_argument, NULL, OPT_VERBOSE},
    {"rng-seed", required_argument, NULL, OPT_RNG_SEED},
    {"help", no_argument, NULL, OPT_HELP},
    {NULL, 0, NULL, 0},
};

typedef struct {
    config_t cfg;
    uint32_t id;
    uint8_t role;
    bool has_rng_seed;
    uint64_t rng_seed;
} args_t;

/* ---- usage / errors ------------------------------------------------------------ */

static void print_usage(FILE *out, const char *prog)
{
    fprintf(out,
            "Usage: %s --id N --role ROLE --bind IP:PORT [--seed IP:PORT] [options]\n"
            "\n"
            "Biscuit factory station: one node of a P2P gossip membership network.\n"
            "\n"
            "Required:\n"
            "  --id N            unique node id, decimal, %u..%u\n"
            "  --role ROLE       station role (case-insensitive): mixer, roller, cutter,\n"
            "                    oven, cooler, packer, monitor\n"
            "  --bind IP:PORT    concrete IPv4 address and UDP port to listen on\n"
            "                    (0.0.0.0 is not allowed: the address is published)\n"
            "\n"
            "Optional:\n"
            "  --seed IP:PORT    a known node to JOIN through; omit for the first node.\n"
            "                    Must differ from --bind\n"
            "  --gossip-ms N     gossip round period, >= %u (default %u)\n"
            "  --fanout N        peers contacted per round, 1..%u (default %u)\n"
            "  --suspect-ms N    silence before a member is marked SUSPECT (default %u)\n"
            "  --fail-ms N       silence before a member is marked DEAD (default %u)\n"
            "  --cleanup-ms N    silence before a DEAD/LEFT record is removed (default %u)\n"
            "                    (suspect-ms < fail-ms < cleanup-ms is required)\n"
            "  --loss P          probability 0.0..1.0 that an outgoing datagram is dropped,\n"
            "                    to simulate a lossy network (default 0.0)\n"
            "  --rng-seed N      seed the random generator for reproducible runs\n"
            "                    (default: seeded from pid and time)\n"
            "  --verbose         also log DEBUG messages (logs go to stderr)\n"
            "  --help            show this text and exit\n"
            "\n"
            "Commands on stdin: list, stats, fail, recover, leave, quit, help.\n"
            "Exit status: 0 ok, 1 runtime error, 2 bad arguments, 3 seed unreachable.\n",
            prog, ID_MIN, ID_MAX, GOSSIP_MS_MIN, (unsigned)DEF_GOSSIP_MS,
            (unsigned)(MAX_NODES - 1), (unsigned)DEF_FANOUT, (unsigned)DEF_SUSPECT_MS,
            (unsigned)DEF_FAIL_MS, (unsigned)DEF_CLEANUP_MS);
}

/* "<prog>: error: <message>" on stderr, then the usage (D17: the caller exits with 2). */
static void arg_error(const char *prog, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void arg_error(const char *prog, const char *fmt, ...)
{
    va_list ap;

    fprintf(stderr, "%s: error: ", prog);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputs("\n\n", stderr);
    print_usage(stderr, prog);
}

/* ---- value parsers ----------------------------------------------------------------- */

/*
 * Strict unsigned decimal: digits only (no sign, no spaces, no "0x"), no trailing
 * garbage, no overflow, value in [min, max].  Returns 0 or -1.
 */
static int parse_uint(const char *s, uint64_t min, uint64_t max, uint64_t *out)
{
    char *end = NULL;
    unsigned long long v;

    if (s == NULL || s[0] < '0' || s[0] > '9') {
        return -1; /* empty, '-', '+', whitespace, letters */
    }
    errno = 0;
    v = strtoull(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') {
        return -1;
    }
    if ((uint64_t)v < min || (uint64_t)v > max) {
        return -1;
    }
    *out = (uint64_t)v;
    return 0;
}

/* Finite decimal number in [0.0, 1.0]; rejects nan, inf, hex floats and garbage. */
static int parse_loss(const char *s, double *out)
{
    char *end = NULL;
    double v;

    if (s == NULL || s[0] == '\0') {
        return -1;
    }
    for (const char *p = s; *p != '\0'; p++) {
        if ((*p < '0' || *p > '9') && *p != '.') {
            return -1; /* only plain "0.25" style; no sign, exponent, nan, inf, 0x */
        }
    }
    errno = 0;
    v = strtod(s, &end);
    if (errno != 0 || end == s || *end != '\0' || !isfinite(v) || v < 0.0 || v > 1.0) {
        return -1;
    }
    *out = v;
    return 0;
}

/* Role name, case-insensitive, matched against role_name() (#3). */
static int parse_role(const char *s, uint8_t *out)
{
    for (int r = ROLE_MIXER; r <= ROLE_MONITOR; r++) {
        if (strcasecmp(s, role_name((uint8_t)r)) == 0) {
            *out = (uint8_t)r;
            return 0;
        }
    }
    return -1;
}

static bool same_addr(const struct sockaddr_in *a, const struct sockaddr_in *b)
{
    return a->sin_addr.s_addr == b->sin_addr.s_addr && a->sin_port == b->sin_port;
}

/* ---- argument parsing ---------------------------------------------------------------- */

typedef enum { PARSE_OK, PARSE_HELP, PARSE_ERROR } parse_result_t;

/* Stores a validated millisecond option; name is for the message. */
static bool set_ms(const char *prog, const char *name, const char *val, uint64_t min, uint32_t *dst)
{
    uint64_t v;

    if (parse_uint(val, min, UINT32_MAX, &v) != 0) {
        arg_error(prog, "invalid %s '%s' (expected an integer %llu..%u)", name, val,
                  (unsigned long long)min, (unsigned)UINT32_MAX);
        return false;
    }
    *dst = (uint32_t)v;
    return true;
}

static parse_result_t parse_args(int argc, char **argv, const char *prog, args_t *a)
{
    bool seen[OPT_END_] = {false};
    uint64_t v;

    memset(a, 0, sizeof *a);
    config_defaults(&a->cfg);

    opterr = 0; /* our own messages, not getopt's */
    optind = 1;
    /* '+': stop at the first non-option (reported below); ':': tell "missing value" apart */
    for (;;) {
        int li = -1;

        int c = getopt_long(argc, argv, "+:h", g_long_opts, &li);
        if (c == -1) {
            break;
        }
        /* The option as typed: argv[optind - 1] is right for errors (getopt has not
         * consumed a value then); after a good "--id 5" it would be "5", so use li. */
        const char *opt = argv[optind - 1];
        char name[32];

        if (li >= 0) {
            snprintf(name, sizeof name, "--%s", g_long_opts[li].name);
        } else {
            snprintf(name, sizeof name, "-%c", (c > 0 && c < 128) ? c : '?');
        }

        if (c == '?') {
            if (optopt > 0 && optopt < 128) { /* an unknown short option such as -x */
                arg_error(prog, "unknown option '-%c'", optopt);
            } else { /* unknown/ambiguous long option, or --flag=value for a flag */
                arg_error(prog, "unknown or invalid option '%s'", opt);
            }
            return PARSE_ERROR;
        }
        if (c == ':') {
            arg_error(prog, "option '%s' requires a value", opt);
            return PARSE_ERROR;
        }
        if (c == 'h') {
            c = OPT_HELP;
        }
        if (c == OPT_HELP) {
            print_usage(stdout, prog);
            return PARSE_HELP;
        }
        if (c < OPT_ID || c >= OPT_END_) {
            arg_error(prog, "unexpected option '%s'", name);
            return PARSE_ERROR;
        }
        if (seen[c]) {
            arg_error(prog, "option '%s' given more than once", name);
            return PARSE_ERROR;
        }
        seen[c] = true;

        switch (c) {
        case OPT_ID:
            if (parse_uint(optarg, ID_MIN, ID_MAX, &v) != 0) {
                arg_error(prog, "invalid --id '%s' (expected an integer %u..%u)", optarg, ID_MIN,
                          ID_MAX);
                return PARSE_ERROR;
            }
            a->id = (uint32_t)v;
            break;
        case OPT_ROLE:
            if (parse_role(optarg, &a->role) != 0) {
                arg_error(prog,
                          "invalid --role '%s' (expected mixer, roller, cutter, oven, cooler, "
                          "packer or monitor)",
                          optarg);
                return PARSE_ERROR;
            }
            break;
        case OPT_BIND:
            if (net_parse_addr(optarg, &a->cfg.bind_addr) != 0) {
                arg_error(prog, "invalid --bind '%s' (expected a.b.c.d:port, port 1..65535)",
                          optarg);
                return PARSE_ERROR;
            }
            if (a->cfg.bind_addr.sin_addr.s_addr == htonl(INADDR_ANY)) {
                arg_error(prog, "invalid --bind '%s': 0.0.0.0 is not allowed, use a concrete "
                                "address (D8)",
                          optarg);
                return PARSE_ERROR;
            }
            break;
        case OPT_SEED:
            if (net_parse_addr(optarg, &a->cfg.seed_addr) != 0) {
                arg_error(prog, "invalid --seed '%s' (expected a.b.c.d:port, port 1..65535)",
                          optarg);
                return PARSE_ERROR;
            }
            if (a->cfg.seed_addr.sin_addr.s_addr == htonl(INADDR_ANY)) {
                arg_error(prog, "invalid --seed '%s': 0.0.0.0 is not a node address", optarg);
                return PARSE_ERROR;
            }
            a->cfg.has_seed = true;
            break;
        case OPT_GOSSIP_MS:
            if (!set_ms(prog, "--gossip-ms", optarg, GOSSIP_MS_MIN, &a->cfg.gossip_ms)) {
                return PARSE_ERROR;
            }
            break;
        case OPT_FANOUT:
            if (parse_uint(optarg, 1, MAX_NODES - 1, &v) != 0) {
                arg_error(prog, "invalid --fanout '%s' (expected an integer 1..%u)", optarg,
                          (unsigned)(MAX_NODES - 1));
                return PARSE_ERROR;
            }
            a->cfg.fanout = (uint32_t)v;
            break;
        case OPT_SUSPECT_MS:
            if (!set_ms(prog, "--suspect-ms", optarg, 1, &a->cfg.suspect_ms)) {
                return PARSE_ERROR;
            }
            break;
        case OPT_FAIL_MS:
            if (!set_ms(prog, "--fail-ms", optarg, 1, &a->cfg.fail_ms)) {
                return PARSE_ERROR;
            }
            break;
        case OPT_CLEANUP_MS:
            if (!set_ms(prog, "--cleanup-ms", optarg, 1, &a->cfg.cleanup_ms)) {
                return PARSE_ERROR;
            }
            break;
        case OPT_LOSS:
            if (parse_loss(optarg, &a->cfg.loss) != 0) {
                arg_error(prog, "invalid --loss '%s' (expected a number 0.0..1.0)", optarg);
                return PARSE_ERROR;
            }
            break;
        case OPT_VERBOSE:
            a->cfg.verbose = true;
            break;
        case OPT_RNG_SEED:
            if (parse_uint(optarg, 0, UINT64_MAX, &a->rng_seed) != 0) {
                arg_error(prog, "invalid --rng-seed '%s' (expected an unsigned integer)", optarg);
                return PARSE_ERROR;
            }
            a->has_rng_seed = true;
            break;
        default:
            arg_error(prog, "unexpected option '%s'", name);
            return PARSE_ERROR;
        }
    }

    if (optind < argc) {
        arg_error(prog, "unexpected argument '%s'", argv[optind]);
        return PARSE_ERROR;
    }

    /* ---- required options and cross-checks ---- */
    if (!seen[OPT_ID]) {
        arg_error(prog, "--id is required");
        return PARSE_ERROR;
    }
    if (!seen[OPT_ROLE]) {
        arg_error(prog, "--role is required");
        return PARSE_ERROR;
    }
    if (!seen[OPT_BIND]) {
        arg_error(prog, "--bind is required");
        return PARSE_ERROR;
    }
    if (a->cfg.has_seed && same_addr(&a->cfg.seed_addr, &a->cfg.bind_addr)) {
        arg_error(prog, "--seed must not be the node's own --bind address");
        return PARSE_ERROR;
    }
    if (!(a->cfg.suspect_ms < a->cfg.fail_ms && a->cfg.fail_ms < a->cfg.cleanup_ms)) {
        arg_error(prog,
                  "timeouts must satisfy suspect-ms < fail-ms < cleanup-ms "
                  "(got %u, %u, %u)",
                  (unsigned)a->cfg.suspect_ms, (unsigned)a->cfg.fail_ms,
                  (unsigned)a->cfg.cleanup_ms);
        return PARSE_ERROR;
    }
    return PARSE_OK;
}

/* ---- main ----------------------------------------------------------------------------- */

int main(int argc, char **argv)
{
    static node_t node; /* large (table of MAX_NODES records): not on the stack */
    args_t a;
    const char *prog = (argc > 0 && argv[0] != NULL && argv[0][0] != '\0') ? argv[0] : "biscuitd";

    switch (parse_args(argc, argv, prog, &a)) {
    case PARSE_HELP:
        return 0;
    case PARSE_ERROR:
        return EXIT_ARGS;
    case PARSE_OK:
    default:
        break;
    }

    log_init(a.cfg.verbose ? LOG_DEBUG : LOG_INFO, a.id);
    if (a.has_rng_seed) {
        rng_seed(a.rng_seed);
    }

    /* A legal but fragile setting: one lost round already looks like silence. */
    if ((uint64_t)a.cfg.suspect_ms < 2u * (uint64_t)a.cfg.gossip_ms) {
        LOG_W("suspect-ms %u is less than 2 x gossip-ms %u: expect false SUSPECTs",
              (unsigned)a.cfg.suspect_ms, (unsigned)a.cfg.gossip_ms);
    }
    LOG_D("config: gossip %ums, fanout %u, suspect %ums, fail %ums, cleanup %ums, loss %.3f%s",
          (unsigned)a.cfg.gossip_ms, (unsigned)a.cfg.fanout, (unsigned)a.cfg.suspect_ms,
          (unsigned)a.cfg.fail_ms, (unsigned)a.cfg.cleanup_ms, a.cfg.loss,
          a.cfg.has_seed ? "" : ", no seed (first node)");

    if (node_init(&node, &a.cfg, a.id, a.role) != 0) {
        return 1; /* reason logged by node_init / net_open */
    }

    int rc = node_run(&node); /* installs SIGINT/SIGTERM/SIGPIPE handling; D17: 0, 1 or 3 */
    node_shutdown(&node);
    return rc;
}
