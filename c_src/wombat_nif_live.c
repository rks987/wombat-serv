/* c_src/wombat_nif_live.c -- Zero-Pipe Pinned-Thread BEAM NIF Host Bridge for Wombat4 LiveView
 *
 * Links against any pure `%^secure` Wombat4 LiveView module compiled with `emit-c --secure`
 * + `-DWOMBAT_NO_MAIN` whose final expression returns `makeMuxLiveHost(MyLiveApp)` (from
 * `wlib/serv/transport.wh`).
 *
 * Architecture & Thread-Safety Guarantees:
 *   - `w_program_init(0, NULL)` runs once in `nif_load`, initializing immutable top-level
 *     Wombat4 closures/constants (shared safely across threads via `wombat_rt.c` atomic CAS RC).
 *   - Each `NifShard` Erlang Resource owns ONE dedicated `enif_thread_create` worker thread.
 *   - Every `LiveSession` allocation & free for shard `i` executes strictly on shard `i`'s
 *     pinned thread, preserving 100% lock-free thread-local Perceus slab reuse (`owner_tid == h->tid`)
 *     with zero OS pipes, zero `fork/exec`, and zero blocking of BEAM schedulers (`enif_send` replies).
 *
 * Compile:
 *   cc -std=c99 -O2 -fPIC -shared -pthread -Wall -Wextra -Werror \
 *     -DWOMBAT_NO_MAIN -I../wombat/runtime -I"$(ERTS_INCLUDE)" \
 *     build/counter_nif.c c_src/wombat_nif_live.c ../wombat/runtime/wombat_rt.c \
 *     -lm -o build/counter_nif.so
 */

#include "wombat_rt.h"
#include <erl_nif.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern WRes w_program_init(int argc, char **argv);

static bool g_host_ready = false;
static WVal g_host_val;
static WVal g_init_fn;
static WVal g_step_fn;

static ErlNifResourceType *g_shard_res_type = NULL;

typedef struct NifJob {
    char *req_data;
    size_t req_len;
    ErlNifPid reply_pid;
    ErlNifEnv *ref_env;
    ERL_NIF_TERM ref_term;
    bool want_reply;
    struct NifJob *next;
} NifJob;

typedef struct {
    ErlNifMutex *mu;
    ErlNifCond *cv;
    ErlNifTid tid;
    bool thread_started;
    bool stop;
    NifJob *head;
    NifJob *tail;
    size_t queue_len;
} NifShard;

static void free_job(NifJob *job) {
    if (!job) return;
    if (job->ref_env) enif_free_env(job->ref_env);
    free(job->req_data);
    free(job);
}

static void send_reply_ok(NifJob *job, const char *data, size_t len) {
    if (!job->want_reply || !job->ref_env) return;
    ERL_NIF_TERM bin_term;
    unsigned char *buf = enif_make_new_binary(job->ref_env, len, &bin_term);
    if (len > 0 && buf) memcpy(buf, data, len);
    ERL_NIF_TERM ok_atom = enif_make_atom(job->ref_env, "ok");
    ERL_NIF_TERM payload = enif_make_tuple2(job->ref_env, ok_atom, bin_term);
    ERL_NIF_TERM msg = enif_make_tuple2(job->ref_env, job->ref_term, payload);
    enif_send(NULL, &job->reply_pid, job->ref_env, msg);
    enif_free_env(job->ref_env);
    job->ref_env = NULL;
}

static void send_reply_err(NifJob *job, const char *err_msg) {
    if (!job->want_reply || !job->ref_env) return;
    const char *m = err_msg ? err_msg : "wombat nif error";
    size_t n = strlen(m);
    ERL_NIF_TERM bin_term;
    unsigned char *buf = enif_make_new_binary(job->ref_env, n, &bin_term);
    if (n > 0 && buf) memcpy(buf, m, n);
    ERL_NIF_TERM err_atom = enif_make_atom(job->ref_env, "error");
    ERL_NIF_TERM payload = enif_make_tuple2(job->ref_env, err_atom, bin_term);
    ERL_NIF_TERM msg = enif_make_tuple2(job->ref_env, job->ref_term, payload);
    enif_send(NULL, &job->reply_pid, job->ref_env, msg);
    enif_free_env(job->ref_env);
    job->ref_env = NULL;
}

static void *shard_thread_main(void *arg) {
    NifShard *s = (NifShard *)arg;

    /* Initialize this shard's session map strictly on this thread (100% thread-local slab!) */
    WRes init_r = w_call(g_init_fn, w_unit());
    bool has_sessions = init_r.ok;
    WVal sessions = has_sessions ? init_r.val : w_unit();
    if (has_sessions) w_rc_inc(sessions);

    for (;;) {
        enif_mutex_lock(s->mu);
        while (!s->head && !s->stop) {
            enif_cond_wait(s->cv, s->mu);
        }
        if (!s->head && s->stop) {
            enif_mutex_unlock(s->mu);
            break;
        }
        NifJob *job = s->head;
        s->head = job->next;
        if (!s->head) s->tail = NULL;
        if (s->queue_len > 0) s->queue_len--;
        enif_mutex_unlock(s->mu);

        if (!has_sessions) {
            send_reply_err(job, "shard session map init failed");
            free_job(job);
            continue;
        }

        WVal lstr = w_str_new(job->req_data ? job->req_data : "", job->req_len);
        WVal pair = w_pair(sessions, lstr);
        WRes r = w_call(g_step_fn, pair);
        w_rc_dec(pair);
        w_rc_dec(lstr);

        if (!r.ok) {
            send_reply_err(job, r.err ? r.err : "wombat stepLine failed");
            free_job(job);
            continue;
        }

        WRes dr = w_deref(r.val);
        if (!dr.ok || dr.val.tag != W_TUPLE || dr.val.as.tup->len != 2) {
            send_reply_err(job, "stepLine did not return (Map, String)");
            free_job(job);
            continue;
        }

        WVal next_sessions = dr.val.as.tup->items[0];
        WVal resp_val = dr.val.as.tup->items[1];
        if (resp_val.tag != W_STR) {
            send_reply_err(job, "stepLine response is not String");
            free_job(job);
            continue;
        }

        w_rc_inc(next_sessions);
        w_rc_dec(sessions);
        sessions = next_sessions;

        send_reply_ok(job, resp_val.as.str->data, resp_val.as.str->len);
        free_job(job);
    }

    if (has_sessions) w_rc_dec(sessions);
    return NULL;
}

static void stop_shard_locked_join(NifShard *s) {
    if (!s || !s->mu) return;
    enif_mutex_lock(s->mu);
    bool join_needed = s->thread_started;
    s->stop = true;
    s->thread_started = false;
    enif_cond_signal(s->cv);
    enif_mutex_unlock(s->mu);

    if (join_needed) {
        enif_thread_join(s->tid, NULL);
    }

    enif_mutex_lock(s->mu);
    NifJob *cur = s->head;
    s->head = NULL;
    s->tail = NULL;
    s->queue_len = 0;
    enif_mutex_unlock(s->mu);

    while (cur) {
        NifJob *nxt = cur->next;
        send_reply_err(cur, "shard closed");
        free_job(cur);
        cur = nxt;
    }
}

static void shard_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    NifShard *s = (NifShard *)obj;
    stop_shard_locked_join(s);
    if (s->cv) {
        enif_cond_destroy(s->cv);
        s->cv = NULL;
    }
    if (s->mu) {
        enif_mutex_destroy(s->mu);
        s->mu = NULL;
    }
}

static int nif_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    g_shard_res_type = enif_open_resource_type(
        env, NULL, "WombatNifShard", shard_dtor,
        ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL
    );
    if (!g_shard_res_type) return -1;

    if (!g_host_ready) {
        WRes r = w_program_init(0, NULL);
        if (!r.ok) return -2;
        g_host_val = r.val;
        w_rc_inc(g_host_val);

        WRes ifn = w_field_get(g_host_val, ".initSessions");
        if (!ifn.ok) return -3;
        g_init_fn = ifn.val;
        w_rc_inc(g_init_fn);

        WRes sfn = w_field_get(g_host_val, ".stepLine");
        if (!sfn.ok) return -4;
        g_step_fn = sfn.val;
        w_rc_inc(g_step_fn);

        g_host_ready = true;
    }
    return 0;
}

static ERL_NIF_TERM nif_new_shard(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    if (!g_host_ready) {
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "not_initialized"));
    }

    NifShard *s = (NifShard *)enif_alloc_resource(g_shard_res_type, sizeof(NifShard));
    if (!s) return enif_make_badarg(env);
    memset(s, 0, sizeof(*s));
    s->mu = enif_mutex_create("wombat_nif_shard_mu");
    s->cv = enif_cond_create("wombat_nif_shard_cv");
    if (!s->mu || !s->cv) {
        enif_release_resource(s);
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "alloc_failed"));
    }

    ErlNifThreadOpts *topts = enif_thread_opts_create("wombat_nif_opts");
    if (topts) topts->suggested_stack_size = 512; /* 512 KiB stack for deep VDom trees */
    int rc = enif_thread_create("wombat_nif_shard", &s->tid, shard_thread_main, s, topts);
    if (topts) enif_thread_opts_destroy(topts);

    if (rc != 0) {
        enif_release_resource(s);
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "thread_create_failed"));
    }
    s->thread_started = true;

    ERL_NIF_TERM res_term = enif_make_resource(env, s);
    enif_release_resource(s);
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), res_term);
}

static ERL_NIF_TERM enqueue_job(ErlNifEnv *env, NifShard *s, ErlNifBinary *req_bin, bool want_reply, ErlNifPid pid, ERL_NIF_TERM ref_term) {
    NifJob *job = (NifJob *)calloc(1, sizeof(NifJob));
    if (!job) return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "oom"));

    job->req_len = req_bin->size;
    job->req_data = (char *)malloc(req_bin->size + 1);
    if (!job->req_data) {
        free(job);
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "oom"));
    }
    if (req_bin->size > 0) memcpy(job->req_data, req_bin->data, req_bin->size);
    job->req_data[req_bin->size] = '\0';

    job->want_reply = want_reply;
    if (want_reply) {
        job->reply_pid = pid;
        job->ref_env = enif_alloc_env();
        if (!job->ref_env) {
            free_job(job);
            return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "oom"));
        }
        job->ref_term = enif_make_copy(job->ref_env, ref_term);
    }

    enif_mutex_lock(s->mu);
    if (s->stop) {
        enif_mutex_unlock(s->mu);
        free_job(job);
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "shard_closed"));
    }
    if (s->tail) {
        s->tail->next = job;
        s->tail = job;
    } else {
        s->head = job;
        s->tail = job;
    }
    s->queue_len++;
    enif_cond_signal(s->cv);
    enif_mutex_unlock(s->mu);
    return enif_make_atom(env, "ok");
}

static ERL_NIF_TERM nif_cast_async(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 4) return enif_make_badarg(env);
    NifShard *s = NULL;
    ErlNifBinary req_bin;
    ErlNifPid pid;
    if (!enif_get_resource(env, argv[0], g_shard_res_type, (void **)&s)) return enif_make_badarg(env);
    if (!enif_inspect_iolist_as_binary(env, argv[1], &req_bin)) return enif_make_badarg(env);
    if (!enif_get_local_pid(env, argv[2], &pid)) return enif_make_badarg(env);
    return enqueue_job(env, s, &req_bin, true, pid, argv[3]);
}

static ERL_NIF_TERM nif_cast_noreply(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 2) return enif_make_badarg(env);
    NifShard *s = NULL;
    ErlNifBinary req_bin;
    ErlNifPid dummy_pid;
    memset(&dummy_pid, 0, sizeof(dummy_pid));
    if (!enif_get_resource(env, argv[0], g_shard_res_type, (void **)&s)) return enif_make_badarg(env);
    if (!enif_inspect_iolist_as_binary(env, argv[1], &req_bin)) return enif_make_badarg(env);
    return enqueue_job(env, s, &req_bin, false, dummy_pid, 0);
}

static ERL_NIF_TERM nif_queue_depth(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) return enif_make_badarg(env);
    NifShard *s = NULL;
    if (!enif_get_resource(env, argv[0], g_shard_res_type, (void **)&s)) return enif_make_badarg(env);
    enif_mutex_lock(s->mu);
    size_t q = s->queue_len;
    enif_mutex_unlock(s->mu);
    return enif_make_uint64(env, (uint64_t)q);
}

static ERL_NIF_TERM nif_close_shard(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    if (argc != 1) return enif_make_badarg(env);
    NifShard *s = NULL;
    if (!enif_get_resource(env, argv[0], g_shard_res_type, (void **)&s)) return enif_make_badarg(env);
    stop_shard_locked_join(s);
    return enif_make_atom(env, "ok");
}

static ErlNifFunc nif_funcs[] = {
    {"new_shard", 0, nif_new_shard, 0},
    {"cast_async", 4, nif_cast_async, 0},
    {"cast_noreply", 2, nif_cast_noreply, 0},
    {"queue_depth", 1, nif_queue_depth, 0},
    {"close_shard", 1, nif_close_shard, 0}
};

ERL_NIF_INIT(Elixir.WombatLive.NifBridge, nif_funcs, nif_load, NULL, NULL, NULL)
