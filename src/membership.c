#include "membership.h"

#include <string.h>

#include "util.h"

#define TABLE_CAP (MAX_NODES - 1) /* D1: self is kept outside the table */

/* First index whose node_id is >= id (the insertion point when id is absent). */
static size_t lower_bound(const node_t *n, uint32_t id)
{
    size_t lo = 0, hi = n->count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (n->table[mid].node_id < id)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

static removed_t *find_removed(node_t *n, uint32_t id)
{
    for (size_t i = 0; i < n->removed_count; i++)
        if (n->removed[i].node_id == id)
            return &n->removed[i];
    return NULL;
}

/*
 * D19: a removed DEAD/LEFT record is remembered (id, incarnation), so that a peer
 * that has not removed it yet cannot gossip it back in.  Bounded: a ring of the
 * last MAX_NODES removals; one entry per id.
 */
static void remember_removed(node_t *n, const member_t *m)
{
    if (m->state != STATE_DEAD && m->state != STATE_LEFT)
        return;
    removed_t *r = find_removed(n, m->node_id);
    if (r == NULL) {
        r = &n->removed[n->removed_next];
        n->removed_next = (n->removed_next + 1) % MAX_NODES;
        if (n->removed_count < MAX_NODES)
            n->removed_count++;
        r->node_id = m->node_id;
        r->incarnation = m->incarnation;
    } else if (m->incarnation > r->incarnation) {
        r->incarnation = m->incarnation;
    }
}

static void remove_at(node_t *n, size_t idx)
{
    remember_removed(n, &n->table[idx]);
    memmove(&n->table[idx], &n->table[idx + 1], (n->count - idx - 1) * sizeof n->table[0]);
    n->count--;
    memset(&n->table[n->count], 0, sizeof n->table[0]); /* no stale record past count */
}

void mem_init(node_t *n, const member_t *self)
{
    memset(n->table, 0, sizeof n->table);
    n->count = 0;
    memset(n->removed, 0, sizeof n->removed);
    n->removed_count = 0;
    n->removed_next = 0;
    n->self = *self;
}

member_t *mem_find(node_t *n, uint32_t id)
{
    size_t i = lower_bound(n, id);
    if (i < n->count && n->table[i].node_id == id)
        return &n->table[i];
    return NULL;
}

int mem_insert(node_t *n, const member_t *e)
{
    if (e->node_id == n->self.node_id)
        return -1; /* D1: self never lives in the table */

    size_t pos = lower_bound(n, e->node_id);
    if (pos < n->count && n->table[pos].node_id == e->node_id)
        return -1; /* already present */

    if (n->count >= TABLE_CAP) { /* D14 */
        size_t victim = n->count;
        for (size_t i = 0; i < n->count; i++) {
            uint8_t st = n->table[i].state;
            if ((st == STATE_DEAD || st == STATE_LEFT) &&
                (victim == n->count || n->table[i].last_update_ms < n->table[victim].last_update_ms))
                victim = i;
        }
        if (victim == n->count) {
            LOG_W("membership: table full (%zu members), dropping record of node %u", n->count,
                  (unsigned)e->node_id);
            n->stats.dropped_table_full++;
            return -1;
        }
        const member_t *v = &n->table[victim];
        uint64_t silence = e->last_update_ms >= v->last_update_ms ? e->last_update_ms - v->last_update_ms : 0;
        mem_log_transition(v, state_name(v->state), "REMOVED", silence);
        remove_at(n, victim);
        pos = lower_bound(n, e->node_id); /* indices may have shifted */
    }

    memmove(&n->table[pos + 1], &n->table[pos], (n->count - pos) * sizeof n->table[0]);
    n->table[pos] = *e;
    n->count++;
    return 0;
}

void mem_remove(node_t *n, uint32_t id)
{
    size_t i = lower_bound(n, id);
    if (i < n->count && n->table[i].node_id == id)
        remove_at(n, i);
}

/* Time since the last progress, guarded against a clock that appears to go back. */
static uint64_t silence_since(const member_t *m, uint64_t now_ms)
{
    return now_ms >= m->last_update_ms ? now_ms - m->last_update_ms : 0;
}

/* Lexicographic order: incarnation first, then heartbeat (spec 7.2). */
static bool is_newer(const member_t *e, const member_t *m)
{
    return e->incarnation > m->incarnation ||
           (e->incarnation == m->incarnation && e->heartbeat > m->heartbeat);
}

/*
 * Diagnostics (#51): the record of a known member arrived without progress.  Only
 * the counters change; the state and last_update_ms stay as they are.
 */
static void note_stale(member_t *m, const member_t *e, uint64_t now_ms)
{
    m->last_seen_ms = now_ms;
    m->stale_seen++;
    m->stale_lag = e->incarnation == m->incarnation && e->heartbeat <= m->heartbeat
                       ? m->heartbeat - e->heartbeat
                       : 0;
}

/*
 * Merge rule, D3 (e = received record, m = our record).  Only *progress* is
 * adopted from the network, never the remote opinion about liveness: SUSPECT
 * is a purely local judgement and DEAD revives only with a new incarnation.
 * Every state change goes through mem_log_transition (D18).
 */
int mem_upsert(node_t *n, const member_t *e, uint64_t now_ms)
{
    /* 1. Records about ourselves: "I decide about myself". */
    if (e->node_id == n->self.node_id)
        return MEM_IGNORED;

    member_t *m = mem_find(n, e->node_id);

    /* 2. Unknown member: insert; DEAD/LEFT are kept as tombstones, the rest is ALIVE.
     * D19: not an incarnation whose tombstone we already removed (only a restart,
     * i.e. a greater incarnation, brings the id back). */
    if (m == NULL) {
        const removed_t *r = find_removed(n, e->node_id);
        if (r != NULL && e->incarnation <= r->incarnation)
            return MEM_IGNORED;
        member_t rec = *e;
        rec.state = (e->state == STATE_DEAD || e->state == STATE_LEFT) ? e->state : STATE_ALIVE;
        rec.last_update_ms = now_ms;
        rec.last_seen_ms = now_ms;
        rec.stale_seen = 0;
        rec.stale_lag = 0;
        if (mem_insert(n, &rec) != 0)
            return MEM_REJECTED;
        mem_log_transition(&rec, "NEW", state_name(rec.state), 0);
        return MEM_ADDED;
    }

    if (is_newer(e, m)) {
        /*
         * 3a. DEAD/LEFT are terminal within one incarnation: a late heartbeat must not revive.
         * The one exception is the owner's own LEFT over our DEAD (note 3 of #7: LEFT is true
         * whatever the heartbeat), so the outcome does not depend on the heartbeat value.
         */
        if ((m->state == STATE_DEAD || m->state == STATE_LEFT) &&
            e->incarnation == m->incarnation &&
            !(m->state == STATE_DEAD && e->state == STATE_LEFT)) {
            note_stale(m, e, now_ms);
            return MEM_IGNORED;
        }

        /* 3b. New evidence of life: adopt the progress (and a possibly new address). */
        uint8_t old_state = m->state;
        uint64_t silence = silence_since(m, now_ms);
        m->incarnation = e->incarnation;
        m->heartbeat = e->heartbeat;
        m->role = e->role;
        m->ip = e->ip;
        m->port = e->port;
        m->state = e->state == STATE_LEFT ? STATE_LEFT : STATE_ALIVE;
        m->last_update_ms = now_ms;
        m->last_seen_ms = now_ms;
        m->stale_seen = 0;
        m->stale_lag = 0;
        if (old_state != m->state)
            mem_log_transition(m, state_name(old_state), state_name(m->state), silence);
        return m->state == STATE_LEFT ? MEM_LEFT : MEM_UPDATED;
    }

    /* 4. Same incarnation, the owner says LEFT: true whatever the heartbeat (only the owner creates it). */
    if (e->incarnation == m->incarnation && e->state == STATE_LEFT && m->state != STATE_LEFT) {
        uint8_t old_state = m->state;
        uint64_t silence = silence_since(m, now_ms);
        m->state = STATE_LEFT;
        m->last_update_ms = now_ms; /* D4: the cleanup timer starts now */
        mem_log_transition(m, state_name(old_state), "LEFT", silence);
        return MEM_LEFT;
    }

    /* 5. Older or identical information: nothing changes, last_update_ms stays. */
    note_stale(m, e, now_ms);
    return MEM_IGNORED;
}

/*
 * Copies up to `room` of the table entries listed in idx[0..cnt) into out.  If
 * they all fit, table order is kept; otherwise a random subset is chosen with a
 * partial Fisher-Yates shuffle (idx is permuted in place).  Returns the count.
 */
static size_t take(const node_t *n, size_t *idx, size_t cnt, size_t room, member_t *out)
{
    size_t k = cnt <= room ? cnt : room;
    if (cnt > room) {
        for (size_t i = 0; i < k; i++) {
            size_t j = i + rng_below((uint32_t)(cnt - i));
            size_t tmp = idx[i];
            idx[i] = idx[j];
            idx[j] = tmp;
        }
    }
    for (size_t i = 0; i < k; i++)
        out[i] = n->table[idx[i]];
    return k;
}

size_t mem_sample(const node_t *n, member_t *out, size_t max, bool include_dead)
{
    if (max == 0)
        return 0;
    if (max > MAX_ENTRIES_MSG)
        max = MAX_ENTRIES_MSG;

    out[0] = n->self;
    size_t written = 1;

    size_t first[MAX_NODES], last[MAX_NODES]; /* non-DEAD first, DEAD only as filler */
    size_t nfirst = 0, nlast = 0;
    for (size_t i = 0; i < n->count; i++) {
        if (n->table[i].state != STATE_DEAD)
            first[nfirst++] = i;
        else if (include_dead)
            last[nlast++] = i;
    }

    /* #51: a priority for the freshest records (by last_update_ms) was measured and
     * rejected (fewer SUSPECT, but 2-3x more false DEAD with FANOUT = 1, docs/RESULTS.md):
     * members we have not heard from lately are starved further.  D15 stays random. */
    written += take(n, first, nfirst, max - written, out + written);
    written += take(n, last, nlast, max - written, out + written);
    return written;
}

size_t mem_pick_peers(const node_t *n, member_t *out, size_t k)
{
    size_t cand[MAX_NODES];
    size_t nc = 0;
    for (size_t i = 0; i < n->count; i++) {
        if (n->table[i].state == STATE_ALIVE || n->table[i].state == STATE_SUSPECT)
            cand[nc++] = i;
    }
    return take(n, cand, nc, k, out);
}

const char *state_name(uint8_t state)
{
    static const char *const names[] = {"ALIVE", "SUSPECT", "DEAD", "LEFT"};
    return state < sizeof names / sizeof names[0] ? names[state] : "?";
}

const char *role_name(uint8_t role)
{
    static const char *const names[] = {"MIXER", "ROLLER", "CUTTER", "OVEN",
                                        "COOLER", "PACKER", "MONITOR"};
    return role < sizeof names / sizeof names[0] ? names[role] : "?";
}

void mem_log_transition(const member_t *m, const char *from, const char *to, uint64_t silence_ms)
{
    /* #14: losing a member (-> SUSPECT / DEAD) is a WARN, every other change an INFO.
     * The text is the same at both levels, so one grep still catches all of them (D18). */
    bool bad = strcmp(to, "SUSPECT") == 0 || strcmp(to, "DEAD") == 0;

    log_write(bad ? LOG_WARN : LOG_INFO, "member %u %s: %s -> %s (silence %.1fs)",
              (unsigned)m->node_id, role_name(m->role), from, to, (double)silence_ms / 1000.0);
}
