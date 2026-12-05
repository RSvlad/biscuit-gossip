/*
 * failure.c - failure detector (issue #10, spec 7.3).  See failure.h.
 * No now_ms()/time() here: time arrives only through the parameter.
 */
#include "failure.h"

#include "membership.h"
#include "util.h"

/* Guarded: last_update_ms <= now_ms always holds, but never underflow. */
static uint64_t silence_of(const member_t *m, uint64_t now_ms)
{
    return now_ms >= m->last_update_ms ? now_ms - m->last_update_ms : 0;
}

/*
 * #51: why the member became SUSPECT, at DEBUG level.  "unheard" = its record did
 * not arrive in any message since the last progress (not in the samples we got);
 * "stale" = it arrived, but never with a greater heartbeat (the copies in the
 * network were old).  scripts/measure.sh counts both kinds.
 *   member 4 suspect cause: stale, seen 7x without progress, last 1.2s ago, 2 heartbeats behind
 *   member 4 suspect cause: unheard for 5.1s
 */
static void log_suspect_cause(const member_t *m, uint64_t now_ms)
{
    if (!log_enabled(LOG_DEBUG))
        return;
    if (m->stale_seen == 0) {
        LOG_D("member %u suspect cause: unheard for %.1fs", (unsigned)m->node_id,
              (double)silence_of(m, now_ms) / 1000.0);
        return;
    }
    uint64_t ago = now_ms >= m->last_seen_ms ? now_ms - m->last_seen_ms : 0;
    LOG_D("member %u suspect cause: stale, seen %ux without progress, last %.1fs ago, %u heartbeats behind",
          (unsigned)m->node_id, (unsigned)m->stale_seen, (double)ago / 1000.0, (unsigned)m->stale_lag);
}

void failure_check(node_t *n, uint64_t now_ms)
{
    /*
     * Walk backwards: mem_remove shifts the tail down, so the members that are
     * still to be visited (lower indices) never move and none is skipped.
     */
    for (size_t i = n->count; i-- > 0;) {
        member_t *m = &n->table[i];
        uint64_t silence = silence_of(m, now_ms);

        if (m->state == STATE_ALIVE && silence > n->cfg.suspect_ms) {
            mem_log_transition(m, "ALIVE", "SUSPECT", silence);
            log_suspect_cause(m, now_ms);
            m->state = STATE_SUSPECT;
        }
        if (m->state == STATE_SUSPECT && silence > n->cfg.fail_ms) {
            mem_log_transition(m, "SUSPECT", "DEAD", silence);
            m->state = STATE_DEAD;
        }
        if ((m->state == STATE_DEAD || m->state == STATE_LEFT) && silence > n->cfg.cleanup_ms) {
            mem_log_transition(m, state_name(m->state), "REMOVED", silence);
            mem_remove(n, m->node_id);
        }
    }
}
