/* c_src/wombat_pg.c -- Zero-UB C99 PostgreSQL (`libpq`) OTP Port & CLI Driver for wombat-serv
 *
 * Compiles cleanly with:
 *   cc -std=c99 -O2 -Wall -Wextra -Werror c_src/wombat_pg.c -lpq -o build/wombat_pg
 *
 * Modes:
 *   1. Persistent OTP Port (newline-delimited JSON on stdin/stdout):
 *        wombat_pg --dsn "postgres://..."
 *      Ops: "ping", "query", "tx", "notify", "listen_once", "quit"
 *   2. Continuous LISTEN/NOTIFY OTP Port (poll() on PQsocket + stdin EOF):
 *        wombat_pg --dsn "postgres://..." --listen channel1,channel2
 *      Emits: {"type":"listening",...} then {"type":"notify","channel":...,"payload":...}
 *   3. One-shot request/response files (for standalone Wombat4 programs):
 *        wombat_pg --dsn "postgres://..." --req-file in.json --out-file out.json
 *
 * Security & Zero-UB invariants:
 *   - All query parameters pass through `PQexecParams` ($1, $2, ...) — zero SQL string interpolation.
 *   - `LISTEN` channel names are strictly validated against `[a-zA-Z_][a-zA-Z0-9_]*`.
 *   - Transactions execute inside `BEGIN` / `COMMIT` with guaranteed `ROLLBACK` on any error.
 */

#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <errno.h>
#include <libpq-fe.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* -------------------------------------------------------------------------
 * Growable Byte Buffer & JSON String Escaper
 * ------------------------------------------------------------------------- */

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} SBuf;

static void *xmalloc(size_t n) {
    void *p = malloc(n ? n : 1);
    if (!p) { fprintf(stderr, "wombat_pg: out of memory\n"); exit(2); }
    return p;
}

static void *xrealloc(void *ptr, size_t n) {
    void *p = realloc(ptr, n ? n : 1);
    if (!p) { fprintf(stderr, "wombat_pg: out of memory\n"); exit(2); }
    return p;
}

static void sbuf_init(SBuf *b) {
    b->cap = 256;
    b->len = 0;
    b->data = (char *)xmalloc(b->cap);
    b->data[0] = '\0';
}

static void sbuf_free(SBuf *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void sbuf_reserve(SBuf *b, size_t extra) {
    if (b->len + extra + 1 <= b->cap) return;
    while (b->len + extra + 1 > b->cap) b->cap *= 2;
    b->data = (char *)xrealloc(b->data, b->cap);
}

static void sbuf_append_n(SBuf *b, const char *s, size_t n) {
    sbuf_reserve(b, n);
    if (n > 0) memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void sbuf_append(SBuf *b, const char *s) {
    sbuf_append_n(b, s, strlen(s));
}

static void sbuf_putc(SBuf *b, char c) {
    sbuf_reserve(b, 1);
    b->data[b->len++] = c;
    b->data[b->len] = '\0';
}

static void sbuf_append_json_str(SBuf *b, const char *s) {
    sbuf_putc(b, '"');
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"') sbuf_append(b, "\\\"");
            else if (c == '\\') sbuf_append(b, "\\\\");
            else if (c == '\n') sbuf_append(b, "\\n");
            else if (c == '\r') sbuf_append(b, "\\r");
            else if (c == '\t') sbuf_append(b, "\\t");
            else if (c == '\b') sbuf_append(b, "\\b");
            else if (c == '\f') sbuf_append(b, "\\f");
            else if (c < 32) {
                char tmp[8];
                snprintf(tmp, sizeof(tmp), "\\u%04x", (unsigned)c);
                sbuf_append(b, tmp);
            } else {
                sbuf_putc(b, (char)c);
            }
        }
    }
    sbuf_putc(b, '"');
}

/* -------------------------------------------------------------------------
 * Minimal Zero-UB JSON Parser
 * ------------------------------------------------------------------------- */

typedef enum { J_NULL, J_BOOL, J_INT, J_STR, J_ARR, J_OBJ } JKind;

typedef struct JVal JVal;
typedef struct { char *key; JVal *val; } JField;

struct JVal {
    JKind kind;
    union {
        bool b;
        int64_t i;
        char *s;
        struct { JVal **items; size_t len; } arr;
        struct { JField *fields; size_t len; } obj;
    } as;
};

static void jfree(JVal *v) {
    if (!v) return;
    switch (v->kind) {
        case J_STR: free(v->as.s); break;
        case J_ARR:
            for (size_t i = 0; i < v->as.arr.len; i++) jfree(v->as.arr.items[i]);
            free(v->as.arr.items);
            break;
        case J_OBJ:
            for (size_t i = 0; i < v->as.obj.len; i++) {
                free(v->as.obj.fields[i].key);
                jfree(v->as.obj.fields[i].val);
            }
            free(v->as.obj.fields);
            break;
        default: break;
    }
    free(v);
}

typedef struct {
    const char *src;
    size_t len;
    size_t pos;
} JParser;

static void jp_ws(JParser *p) {
    while (p->pos < p->len) {
        char c = p->src[p->pos];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') p->pos++;
        else break;
    }
}

static JVal *jp_val(JParser *p);

static char *jp_raw_str(JParser *p) {
    jp_ws(p);
    if (p->pos >= p->len || p->src[p->pos] != '"') return NULL;
    p->pos++;
    SBuf b;
    sbuf_init(&b);
    while (p->pos < p->len) {
        char c = p->src[p->pos++];
        if (c == '"') return b.data;
        if (c == '\\') {
            if (p->pos >= p->len) { sbuf_free(&b); return NULL; }
            char e = p->src[p->pos++];
            if (e == '"' || e == '\\' || e == '/') sbuf_putc(&b, e);
            else if (e == 'n') sbuf_putc(&b, '\n');
            else if (e == 'r') sbuf_putc(&b, '\r');
            else if (e == 't') sbuf_putc(&b, '\t');
            else if (e == 'b') sbuf_putc(&b, '\b');
            else if (e == 'f') sbuf_putc(&b, '\f');
            else if (e == 'u' && p->pos + 4 <= p->len) {
                unsigned code = 0;
                for (int k = 0; k < 4; k++) {
                    char h = p->src[p->pos++];
                    code <<= 4;
                    if (h >= '0' && h <= '9') code |= (unsigned)(h - '0');
                    else if (h >= 'a' && h <= 'f') code |= (unsigned)(h - 'a' + 10);
                    else if (h >= 'A' && h <= 'F') code |= (unsigned)(h - 'A' + 10);
                    else { sbuf_free(&b); return NULL; }
                }
                if (code < 0x80) {
                    sbuf_putc(&b, (char)code);
                } else if (code < 0x800) {
                    sbuf_putc(&b, (char)(0xC0 | (code >> 6)));
                    sbuf_putc(&b, (char)(0x80 | (code & 0x3F)));
                } else {
                    sbuf_putc(&b, (char)(0xE0 | (code >> 12)));
                    sbuf_putc(&b, (char)(0x80 | ((code >> 6) & 0x3F)));
                    sbuf_putc(&b, (char)(0x80 | (code & 0x3F)));
                }
            } else {
                sbuf_free(&b);
                return NULL;
            }
        } else {
            sbuf_putc(&b, c);
        }
    }
    sbuf_free(&b);
    return NULL;
}

static JVal *jp_val(JParser *p) {
    jp_ws(p);
    if (p->pos >= p->len) return NULL;
    char c = p->src[p->pos];
    if (c == '"') {
        char *s = jp_raw_str(p);
        if (!s) return NULL;
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_STR;
        v->as.s = s;
        return v;
    }
    if (c == '[') {
        p->pos++;
        jp_ws(p);
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_ARR;
        v->as.arr.items = NULL;
        v->as.arr.len = 0;
        if (p->pos < p->len && p->src[p->pos] == ']') { p->pos++; return v; }
        size_t cap = 4;
        v->as.arr.items = (JVal **)xmalloc(cap * sizeof(JVal *));
        for (;;) {
            JVal *it = jp_val(p);
            if (!it) { jfree(v); return NULL; }
            if (v->as.arr.len >= cap) {
                cap *= 2;
                v->as.arr.items = (JVal **)xrealloc(v->as.arr.items, cap * sizeof(JVal *));
            }
            v->as.arr.items[v->as.arr.len++] = it;
            jp_ws(p);
            if (p->pos < p->len && p->src[p->pos] == ',') { p->pos++; continue; }
            if (p->pos < p->len && p->src[p->pos] == ']') { p->pos++; return v; }
            jfree(v);
            return NULL;
        }
    }
    if (c == '{') {
        p->pos++;
        jp_ws(p);
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_OBJ;
        v->as.obj.fields = NULL;
        v->as.obj.len = 0;
        if (p->pos < p->len && p->src[p->pos] == '}') { p->pos++; return v; }
        size_t cap = 4;
        v->as.obj.fields = (JField *)xmalloc(cap * sizeof(JField));
        for (;;) {
            char *k = jp_raw_str(p);
            if (!k) { jfree(v); return NULL; }
            jp_ws(p);
            if (p->pos >= p->len || p->src[p->pos] != ':') { free(k); jfree(v); return NULL; }
            p->pos++;
            JVal *fv = jp_val(p);
            if (!fv) { free(k); jfree(v); return NULL; }
            if (v->as.obj.len >= cap) {
                cap *= 2;
                v->as.obj.fields = (JField *)xrealloc(v->as.obj.fields, cap * sizeof(JField));
            }
            v->as.obj.fields[v->as.obj.len].key = k;
            v->as.obj.fields[v->as.obj.len].val = fv;
            v->as.obj.len++;
            jp_ws(p);
            if (p->pos < p->len && p->src[p->pos] == ',') { p->pos++; continue; }
            if (p->pos < p->len && p->src[p->pos] == '}') { p->pos++; return v; }
            jfree(v);
            return NULL;
        }
    }
    if (p->pos + 4 <= p->len && memcmp(p->src + p->pos, "true", 4) == 0) {
        p->pos += 4;
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_BOOL; v->as.b = true;
        return v;
    }
    if (p->pos + 5 <= p->len && memcmp(p->src + p->pos, "false", 5) == 0) {
        p->pos += 5;
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_BOOL; v->as.b = false;
        return v;
    }
    if (p->pos + 4 <= p->len && memcmp(p->src + p->pos, "null", 4) == 0) {
        p->pos += 4;
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_NULL;
        return v;
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
        bool neg = false;
        if (c == '-') { neg = true; p->pos++; }
        if (p->pos >= p->len || p->src[p->pos] < '0' || p->src[p->pos] > '9') return NULL;
        int64_t acc = 0;
        while (p->pos < p->len && p->src[p->pos] >= '0' && p->src[p->pos] <= '9') {
            acc = acc * 10 + (p->src[p->pos++] - '0');
        }
        /* skip optional fraction/exponent */
        if (p->pos < p->len && p->src[p->pos] == '.') {
            p->pos++;
            while (p->pos < p->len && p->src[p->pos] >= '0' && p->src[p->pos] <= '9') p->pos++;
        }
        if (p->pos < p->len && (p->src[p->pos] == 'e' || p->src[p->pos] == 'E')) {
            p->pos++;
            if (p->pos < p->len && (p->src[p->pos] == '+' || p->src[p->pos] == '-')) p->pos++;
            while (p->pos < p->len && p->src[p->pos] >= '0' && p->src[p->pos] <= '9') p->pos++;
        }
        JVal *v = (JVal *)xmalloc(sizeof(JVal));
        v->kind = J_INT;
        v->as.i = neg ? -acc : acc;
        return v;
    }
    return NULL;
}

static JVal *jparse(const char *s, size_t len) {
    JParser p = { s, len, 0 };
    return jp_val(&p);
}

static const JVal *jget(const JVal *obj, const char *key) {
    if (!obj || obj->kind != J_OBJ) return NULL;
    for (size_t i = 0; i < obj->as.obj.len; i++) {
        if (strcmp(obj->as.obj.fields[i].key, key) == 0) return obj->as.obj.fields[i].val;
    }
    return NULL;
}

static const char *jstr(const JVal *v) {
    return (v && v->kind == J_STR) ? v->as.s : NULL;
}

/* -------------------------------------------------------------------------
 * PostgreSQL Helpers (`PQexecParams`, Transactions, `LISTEN`/`NOTIFY`)
 * ------------------------------------------------------------------------- */

static bool is_valid_pg_ident(const char *s) {
    if (!s || !s[0]) return false;
    if (!(isalpha((unsigned char)s[0]) || s[0] == '_')) return false;
    for (size_t i = 1; s[i]; i++) {
        if (!(isalnum((unsigned char)s[i]) || s[i] == '_')) return false;
    }
    return strlen(s) <= 63;
}

static void emit_pg_error(SBuf *out, const char *msg, bool rolled_back) {
    sbuf_append(out, "{\"ok\":false,\"err\":");
    /* Strip trailing newline from libpq error message */
    size_t n = msg ? strlen(msg) : 0;
    while (n > 0 && (msg[n - 1] == '\n' || msg[n - 1] == '\r')) n--;
    char *clean = (char *)xmalloc(n + 1);
    if (n > 0) memcpy(clean, msg, n);
    clean[n] = '\0';
    sbuf_append_json_str(out, clean);
    free(clean);
    if (rolled_back) sbuf_append(out, ",\"rolledBack\":true");
    sbuf_putc(out, '}');
}

/* -------------------------------------------------------------------------
 * Prepared Statement Cache (`PQprepare` / `PQexecPrepared`)
 * ------------------------------------------------------------------------- */

#define WPG_PREP_CAP 64

typedef struct {
    uint64_t hash;
    char *sql;
    int nparams;
    char name[24];
} PrepEntry;

typedef struct {
    PrepEntry entries[WPG_PREP_CAP];
    size_t count;
    uint64_t hits;
    uint64_t misses;
} PrepCache;

static void prep_cache_init(PrepCache *pc) {
    memset(pc, 0, sizeof(*pc));
}

static void prep_cache_free(PrepCache *pc) {
    if (!pc) return;
    for (size_t i = 0; i < pc->count; i++) {
        free(pc->entries[i].sql);
        pc->entries[i].sql = NULL;
    }
    pc->count = 0;
}

static uint64_t fnv1a_64(const char *s) {
    uint64_t h = 14695981039346656037ULL;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        h ^= (uint64_t)(*p);
        h *= 1099511628211ULL;
    }
    return h;
}

static bool has_ci_prefix_word(const char *s, const char *kw) {
    size_t n = strlen(kw);
    for (size_t i = 0; i < n; i++) {
        if (!s[i] || tolower((unsigned char)s[i]) != kw[i]) return false;
    }
    char next = s[n];
    return next == ' ' || next == '\t' || next == '\n' || next == '\r' || next == '(';
}

static bool is_cacheable_sql(const char *sql) {
    if (!sql) return false;
    if (strchr(sql, ';') != NULL) return false;
    while (*sql && isspace((unsigned char)*sql)) sql++;
    return has_ci_prefix_word(sql, "select")
        || has_ci_prefix_word(sql, "insert")
        || has_ci_prefix_word(sql, "update")
        || has_ci_prefix_word(sql, "delete")
        || has_ci_prefix_word(sql, "with");
}

/* Execute one parameterized SQL statement and append JSON object to `out`.
 * Uses per-connection `PQprepare`/`PQexecPrepared` caching for single DML/SELECT statements.
 * Returns true on success, false on failure (in which case `err_out` receives error text). */
static bool run_param_stmt(PGconn *conn, PrepCache *pc, bool in_tx, const char *sql, const JVal *params_arr, SBuf *out, char **err_out) {
    int nparams = 0;
    const char **values = NULL;
    char **owned_strs = NULL;
    if (params_arr && params_arr->kind == J_ARR && params_arr->as.arr.len > 0) {
        nparams = (int)params_arr->as.arr.len;
        values = (const char **)calloc((size_t)nparams, sizeof(const char *));
        owned_strs = (char **)calloc((size_t)nparams, sizeof(char *));
        if (!values || !owned_strs) { fprintf(stderr, "wombat_pg: out of memory\n"); exit(2); }
        for (int i = 0; i < nparams; i++) {
            const JVal *pv = params_arr->as.arr.items[i];
            if (!pv || pv->kind == J_NULL) {
                values[i] = NULL;
            } else if (pv->kind == J_STR) {
                values[i] = pv->as.s;
            } else if (pv->kind == J_INT) {
                char tmp[32];
                snprintf(tmp, sizeof(tmp), "%lld", (long long)pv->as.i);
                owned_strs[i] = (char *)xmalloc(strlen(tmp) + 1);
                strcpy(owned_strs[i], tmp);
                values[i] = owned_strs[i];
            } else if (pv->kind == J_BOOL) {
                values[i] = pv->as.b ? "true" : "false";
            } else {
                values[i] = "";
            }
        }
    }

    PGresult *res = NULL;
    bool used_prepared = false;
    if (pc && is_cacheable_sql(sql)) {
        uint64_t h = fnv1a_64(sql);
        const char *stmt_name = NULL;
        for (size_t i = 0; i < pc->count; i++) {
            if (pc->entries[i].hash == h && pc->entries[i].nparams == nparams
                && strcmp(pc->entries[i].sql, sql) == 0) {
                stmt_name = pc->entries[i].name;
                pc->hits++;
                break;
            }
        }
        if (!stmt_name) {
            if (pc->count >= WPG_PREP_CAP && !in_tx) {
                PGresult *dr = PQexec(conn, "DEALLOCATE ALL");
                if (dr) PQclear(dr);
                prep_cache_free(pc);
            }
            if (pc->count < WPG_PREP_CAP) {
                PrepEntry *slot = &pc->entries[pc->count];
                snprintf(slot->name, sizeof(slot->name), "wpg_s_%zu", pc->count);
                PGresult *pr = PQprepare(conn, slot->name, sql, nparams, NULL);
                if (!pr || PQresultStatus(pr) != PGRES_COMMAND_OK) {
                    const char *m = pr ? PQresultErrorMessage(pr) : PQerrorMessage(conn);
                    *err_out = (char *)xmalloc(strlen(m) + 1);
                    strcpy(*err_out, m);
                    if (pr) PQclear(pr);
                    if (owned_strs) {
                        for (int i = 0; i < nparams; i++) free(owned_strs[i]);
                        free(owned_strs);
                    }
                    free(values);
                    return false;
                }
                PQclear(pr);
                slot->hash = h;
                slot->nparams = nparams;
                slot->sql = (char *)xmalloc(strlen(sql) + 1);
                strcpy(slot->sql, sql);
                pc->count++;
                pc->misses++;
                stmt_name = slot->name;
            }
        }
        if (stmt_name) {
            res = PQexecPrepared(conn, stmt_name, nparams, values, NULL, NULL, 0);
            used_prepared = true;
            /* If schema changed beneath a cached plan (SQLSTATE 0A000), flush and retry once. */
            if (res && PQresultStatus(res) == PGRES_FATAL_ERROR && !in_tx) {
                const char *sqlstate = PQresultErrorField(res, PG_DIAG_SQLSTATE);
                if (sqlstate && strcmp(sqlstate, "0A000") == 0) {
                    PQclear(res);
                    PGresult *dr = PQexec(conn, "DEALLOCATE ALL");
                    if (dr) PQclear(dr);
                    prep_cache_free(pc);
                    res = PQexecParams(conn, sql, nparams, NULL, values, NULL, NULL, 0);
                }
            }
        }
    }
    if (!used_prepared) {
        res = PQexecParams(conn, sql, nparams, NULL, values, NULL, NULL, 0);
    }

    if (owned_strs) {
        for (int i = 0; i < nparams; i++) free(owned_strs[i]);
        free(owned_strs);
    }
    free(values);

    if (!res) {
        const char *m = PQerrorMessage(conn);
        *err_out = (char *)xmalloc(strlen(m) + 1);
        strcpy(*err_out, m);
        return false;
    }

    ExecStatusType st = PQresultStatus(res);
    if (st != PGRES_TUPLES_OK && st != PGRES_COMMAND_OK) {
        const char *m = PQresultErrorMessage(res);
        *err_out = (char *)xmalloc(strlen(m) + 1);
        strcpy(*err_out, m);
        PQclear(res);
        return false;
    }

    int ncols = (st == PGRES_TUPLES_OK) ? PQnfields(res) : 0;
    int nrows = (st == PGRES_TUPLES_OK) ? PQntuples(res) : 0;
    const char *aff_s = PQcmdTuples(res);
    long long aff = (aff_s && aff_s[0]) ? strtoll(aff_s, NULL, 10) : (long long)nrows;

    sbuf_append(out, "{\"ok\":true,\"cols\":[");
    for (int c = 0; c < ncols; c++) {
        if (c > 0) sbuf_putc(out, ',');
        sbuf_append_json_str(out, PQfname(res, c));
    }
    sbuf_append(out, "],\"rows\":[");
    for (int r = 0; r < nrows; r++) {
        if (r > 0) sbuf_putc(out, ',');
        sbuf_putc(out, '[');
        for (int c = 0; c < ncols; c++) {
            if (c > 0) sbuf_putc(out, ',');
            if (PQgetisnull(res, r, c)) {
                sbuf_append(out, "null");
            } else {
                sbuf_append_json_str(out, PQgetvalue(res, r, c));
            }
        }
        sbuf_putc(out, ']');
    }
    char aff_buf[64];
    snprintf(aff_buf, sizeof(aff_buf), "],\"affected\":%lld}", aff);
    sbuf_append(out, aff_buf);

    PQclear(res);
    return true;
}

static bool handle_request(PGconn *conn, PrepCache *pc, const char *line, size_t len, SBuf *out) {
    JVal *req = jparse(line, len);
    if (!req || req->kind != J_OBJ) {
        jfree(req);
        emit_pg_error(out, "invalid JSON request", false);
        return true;
    }
    const char *op = jstr(jget(req, "op"));
    if (!op) {
        jfree(req);
        emit_pg_error(out, "missing 'op' field", false);
        return true;
    }

    if (strcmp(op, "quit") == 0) {
        sbuf_append(out, "{\"ok\":true,\"type\":\"bye\"}");
        jfree(req);
        return false;
    }

    if (strcmp(op, "ping") == 0) {
        sbuf_append(out, "{\"ok\":true,\"type\":\"pong\"}");
        jfree(req);
        return true;
    }

    if (strcmp(op, "stats") == 0) {
        char buf[128];
        snprintf(buf, sizeof(buf),
                 "{\"ok\":true,\"prepared\":%zu,\"prepHits\":%llu,\"prepMisses\":%llu}",
                 pc ? pc->count : (size_t)0,
                 (unsigned long long)(pc ? pc->hits : 0ULL),
                 (unsigned long long)(pc ? pc->misses : 0ULL));
        sbuf_append(out, buf);
        jfree(req);
        return true;
    }

    if (strcmp(op, "query") == 0) {
        const char *sql = jstr(jget(req, "sql"));
        if (!sql) {
            emit_pg_error(out, "query requires 'sql'", false);
            jfree(req);
            return true;
        }
        char *err = NULL;
        if (!run_param_stmt(conn, pc, false, sql, jget(req, "params"), out, &err)) {
            emit_pg_error(out, err, false);
            free(err);
        }
        jfree(req);
        return true;
    }

    if (strcmp(op, "tx") == 0) {
        const JVal *stmts = jget(req, "stmts");
        if (!stmts || stmts->kind != J_ARR) {
            emit_pg_error(out, "tx requires 'stmts' array", false);
            jfree(req);
            return true;
        }
        PGresult *br = PQexec(conn, "BEGIN");
        if (!br || PQresultStatus(br) != PGRES_COMMAND_OK) {
            emit_pg_error(out, br ? PQresultErrorMessage(br) : PQerrorMessage(conn), false);
            if (br) PQclear(br);
            jfree(req);
            return true;
        }
        PQclear(br);

        SBuf results;
        sbuf_init(&results);
        sbuf_append(&results, "{\"ok\":true,\"results\":[");
        bool failed = false;
        char *err = NULL;

        for (size_t i = 0; i < stmts->as.arr.len; i++) {
            const JVal *st = stmts->as.arr.items[i];
            const char *sql = jstr(jget(st, "sql"));
            if (!sql) {
                err = (char *)xmalloc(32);
                strcpy(err, "tx stmt missing 'sql'");
                failed = true;
                break;
            }
            if (i > 0) sbuf_putc(&results, ',');
            if (!run_param_stmt(conn, pc, true, sql, jget(st, "params"), &results, &err)) {
                failed = true;
                break;
            }
        }

        if (failed) {
            PGresult *rr = PQexec(conn, "ROLLBACK");
            if (rr) PQclear(rr);
            sbuf_free(&results);
            emit_pg_error(out, err ? err : "transaction failed", true);
            free(err);
            jfree(req);
            return true;
        }

        PGresult *cr = PQexec(conn, "COMMIT");
        if (!cr || PQresultStatus(cr) != PGRES_COMMAND_OK) {
            const char *cm = cr ? PQresultErrorMessage(cr) : PQerrorMessage(conn);
            emit_pg_error(out, cm, true);
            if (cr) PQclear(cr);
            PGresult *rr = PQexec(conn, "ROLLBACK");
            if (rr) PQclear(rr);
            sbuf_free(&results);
            jfree(req);
            return true;
        }
        PQclear(cr);

        sbuf_append(&results, "]}");
        sbuf_append_n(out, results.data, results.len);
        sbuf_free(&results);
        jfree(req);
        return true;
    }

    if (strcmp(op, "notify") == 0) {
        const char *ch = jstr(jget(req, "channel"));
        const char *pl = jstr(jget(req, "payload"));
        if (!ch || !is_valid_pg_ident(ch)) {
            emit_pg_error(out, "notify requires valid identifier 'channel'", false);
            jfree(req);
            return true;
        }
        const char *vals[2] = { ch, pl ? pl : "" };
        PGresult *r = PQexecParams(conn, "SELECT pg_notify($1, $2)", 2, NULL, vals, NULL, NULL, 0);
        if (!r || PQresultStatus(r) != PGRES_TUPLES_OK) {
            emit_pg_error(out, r ? PQresultErrorMessage(r) : PQerrorMessage(conn), false);
        } else {
            sbuf_append(out, "{\"ok\":true}");
        }
        if (r) PQclear(r);
        jfree(req);
        return true;
    }

    if (strcmp(op, "listen_once") == 0) {
        const char *ch = jstr(jget(req, "channel"));
        const JVal *tv = jget(req, "timeoutMs");
        int timeout_ms = (tv && tv->kind == J_INT && tv->as.i >= 0) ? (int)tv->as.i : 1000;
        if (!ch || !is_valid_pg_ident(ch)) {
            emit_pg_error(out, "listen_once requires valid identifier 'channel'", false);
            jfree(req);
            return true;
        }
        char lsql[128];
        snprintf(lsql, sizeof(lsql), "LISTEN %s", ch);
        PGresult *lr = PQexec(conn, lsql);
        if (!lr || PQresultStatus(lr) != PGRES_COMMAND_OK) {
            emit_pg_error(out, lr ? PQresultErrorMessage(lr) : PQerrorMessage(conn), false);
            if (lr) PQclear(lr);
            jfree(req);
            return true;
        }
        PQclear(lr);

        /* Optional self-trigger notify for deterministic testing */
        const char *self_pl = jstr(jget(req, "selfNotifyPayload"));
        if (self_pl) {
            const char *vals[2] = { ch, self_pl };
            PGresult *nr = PQexecParams(conn, "SELECT pg_notify($1, $2)", 2, NULL, vals, NULL, NULL, 0);
            if (nr) PQclear(nr);
        }

        PGnotify *nt = PQnotifies(conn);
        if (!nt) {
            int sock = PQsocket(conn);
            if (sock >= 0) {
                struct pollfd pfd;
                pfd.fd = sock;
                pfd.events = POLLIN;
                pfd.revents = 0;
                if (poll(&pfd, 1, timeout_ms) > 0) {
                    PQconsumeInput(conn);
                    nt = PQnotifies(conn);
                }
            }
        }
        if (nt) {
            sbuf_append(out, "{\"ok\":true,\"received\":true,\"channel\":");
            sbuf_append_json_str(out, nt->relname);
            sbuf_append(out, ",\"payload\":");
            sbuf_append_json_str(out, nt->extra ? nt->extra : "");
            sbuf_putc(out, '}');
            PQfreemem(nt);
        } else {
            sbuf_append(out, "{\"ok\":true,\"received\":false}");
        }
        jfree(req);
        return true;
    }

    emit_pg_error(out, "unknown op", false);
    jfree(req);
    return true;
}

static int run_listen_loop(PGconn *conn, const char *channels_csv) {
    SBuf hdr;
    sbuf_init(&hdr);
    sbuf_append(&hdr, "{\"type\":\"listening\",\"channels\":[");
    char *copy = (char *)xmalloc(strlen(channels_csv) + 1);
    strcpy(copy, channels_csv);
    bool first = true;
    char *tok = copy;
    while (tok && *tok) {
        char *comma = strchr(tok, ',');
        if (comma) *comma = '\0';
        if (!is_valid_pg_ident(tok)) {
            fprintf(stderr, "wombat_pg: invalid channel name '%s'\n", tok);
            free(copy);
            sbuf_free(&hdr);
            return 1;
        }
        char lsql[128];
        snprintf(lsql, sizeof(lsql), "LISTEN %s", tok);
        PGresult *lr = PQexec(conn, lsql);
        if (!lr || PQresultStatus(lr) != PGRES_COMMAND_OK) {
            fprintf(stderr, "wombat_pg: LISTEN %s failed: %s\n", tok, lr ? PQresultErrorMessage(lr) : PQerrorMessage(conn));
            if (lr) PQclear(lr);
            free(copy);
            sbuf_free(&hdr);
            return 1;
        }
        PQclear(lr);
        if (!first) sbuf_putc(&hdr, ',');
        first = false;
        sbuf_append_json_str(&hdr, tok);
        tok = comma ? comma + 1 : NULL;
    }
    free(copy);
    sbuf_append(&hdr, "]}\n");
    fwrite(hdr.data, 1, hdr.len, stdout);
    fflush(stdout);
    sbuf_free(&hdr);

    int pg_sock = PQsocket(conn);
    if (pg_sock < 0) return 1;

    for (;;) {
        struct pollfd pfds[2];
        pfds[0].fd = pg_sock;
        pfds[0].events = POLLIN;
        pfds[0].revents = 0;
        pfds[1].fd = STDIN_FILENO;
        pfds[1].events = POLLIN | POLLHUP;
        pfds[1].revents = 0;

        int pr = poll(pfds, 2, 1000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            char drain[64];
            ssize_t r = read(STDIN_FILENO, drain, sizeof(drain));
            if (r <= 0) break; /* BEAM Port closed stdin -> clean exit */
        }
        if (pfds[0].revents & POLLIN) {
            if (PQconsumeInput(conn) == 0) break;
            PGnotify *nt;
            while ((nt = PQnotifies(conn)) != NULL) {
                SBuf msg;
                sbuf_init(&msg);
                sbuf_append(&msg, "{\"type\":\"notify\",\"channel\":");
                sbuf_append_json_str(&msg, nt->relname);
                sbuf_append(&msg, ",\"payload\":");
                sbuf_append_json_str(&msg, nt->extra ? nt->extra : "");
                sbuf_append(&msg, "}\n");
                fwrite(msg.data, 1, msg.len, stdout);
                fflush(stdout);
                sbuf_free(&msg);
                PQfreemem(nt);
            }
        }
    }
    return 0;
}

static char *read_whole_file(const char *path, size_t *out_len) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    SBuf b;
    sbuf_init(&b);
    char chunk[4096];
    size_t n;
    while ((n = fread(chunk, 1, sizeof(chunk), fp)) > 0) sbuf_append_n(&b, chunk, n);
    fclose(fp);
    *out_len = b.len;
    return b.data;
}

int main(int argc, char **argv) {
    const char *dsn = getenv("DATABASE_URL");
    const char *listen_chs = NULL;
    const char *req_file = NULL;
    const char *out_file = NULL;
    bool disable_prepare = false;
    const char *env_noprep = getenv("WOMBAT_PG_NO_PREPARE");
    if (env_noprep && (strcmp(env_noprep, "1") == 0 || strcmp(env_noprep, "true") == 0)) {
        disable_prepare = true;
    }
    long stmt_timeout_ms = 10000;
    const char *env_timeout = getenv("WOMBAT_PG_STATEMENT_TIMEOUT_MS");
    if (env_timeout && env_timeout[0]) {
        long parsed = strtol(env_timeout, NULL, 10);
        if (parsed >= 0) stmt_timeout_ms = parsed;
    }

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--dsn") == 0 && i + 1 < argc) dsn = argv[++i];
        else if (strcmp(argv[i], "--listen") == 0 && i + 1 < argc) listen_chs = argv[++i];
        else if (strcmp(argv[i], "--req-file") == 0 && i + 1 < argc) req_file = argv[++i];
        else if (strcmp(argv[i], "--out-file") == 0 && i + 1 < argc) out_file = argv[++i];
        else if (strcmp(argv[i], "--no-prepare") == 0) disable_prepare = true;
        else if (strcmp(argv[i], "--statement-timeout") == 0 && i + 1 < argc) {
            long parsed = strtol(argv[++i], NULL, 10);
            if (parsed >= 0) stmt_timeout_ms = parsed;
        }
    }

    if (!dsn || !dsn[0]) {
        fprintf(stderr, "wombat_pg: missing --dsn (or DATABASE_URL)\n");
        return 2;
    }

    PGconn *conn = PQconnectdb(dsn);
    if (PQstatus(conn) != CONNECTION_OK) {
        SBuf errb;
        sbuf_init(&errb);
        emit_pg_error(&errb, PQerrorMessage(conn), false);
        sbuf_putc(&errb, '\n');
        if (out_file) {
            FILE *fp = fopen(out_file, "wb");
            if (fp) { fwrite(errb.data, 1, errb.len, fp); fclose(fp); }
        } else {
            fwrite(errb.data, 1, errb.len, stdout);
            fflush(stdout);
        }
        sbuf_free(&errb);
        PQfinish(conn);
        return 1;
    }

    if (!listen_chs && stmt_timeout_ms > 0) {
        char tsql[64];
        snprintf(tsql, sizeof(tsql), "SET statement_timeout = %ld", stmt_timeout_ms);
        PGresult *tr = PQexec(conn, tsql);
        if (tr) PQclear(tr);
    }

    PrepCache prep_cache;
    prep_cache_init(&prep_cache);
    PrepCache *active_pc = disable_prepare ? NULL : &prep_cache;

    int rc = 0;
    if (listen_chs) {
        rc = run_listen_loop(conn, listen_chs);
    } else if (req_file) {
        size_t rlen = 0;
        char *rbuf = read_whole_file(req_file, &rlen);
        SBuf out;
        sbuf_init(&out);
        if (!rbuf) {
            emit_pg_error(&out, "cannot read req-file", false);
        } else {
            (void)handle_request(conn, active_pc, rbuf, rlen, &out);
            free(rbuf);
        }
        sbuf_putc(&out, '\n');
        if (out_file) {
            FILE *fp = fopen(out_file, "wb");
            if (fp) { fwrite(out.data, 1, out.len, fp); fclose(fp); }
        } else {
            fwrite(out.data, 1, out.len, stdout);
            fflush(stdout);
        }
        sbuf_free(&out);
    } else {
        /* Persistent newline-delimited OTP Port loop */
        SBuf line;
        sbuf_init(&line);
        for (;;) {
            line.len = 0;
            line.data[0] = '\0';
            int c;
            while ((c = fgetc(stdin)) != EOF) {
                if (c == '\n') break;
                sbuf_putc(&line, (char)c);
            }
            if (c == EOF && line.len == 0) break;
            if (line.len == 0) continue;
            SBuf out;
            sbuf_init(&out);
            bool keep = handle_request(conn, active_pc, line.data, line.len, &out);
            sbuf_putc(&out, '\n');
            fwrite(out.data, 1, out.len, stdout);
            fflush(stdout);
            sbuf_free(&out);
            if (!keep) break;
        }
        sbuf_free(&line);
    }

    prep_cache_free(&prep_cache);
    PQfinish(conn);
    return rc;
}
