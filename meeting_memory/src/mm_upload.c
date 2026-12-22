/*
 * mm_upload - streaming multipart HTTP(S) uploader for the HoloCubic
 * "Meeting Memory" app.
 *
 * Lua builds the multipart preamble/epilogue and passes the SD-card file path;
 * this module streams the file through the firmware Host ABI HTTP client on a
 * worker task. The Lua task polls status() and never holds the audio file in
 * RAM. Optional ca_pem supports self-signed HTTPS servers.
 */

#include <stdint.h>
#include <stddef.h>
#include "module_abi.h"

#define EXPORT __attribute__((visibility("default")))
#define MM_UPLOAD_VERSION "1.0.0"

#define MM_READ_CHUNK 8192u
#define MM_BODY_MAX 4096u
#define MM_ERR_MAX 192u
#define MM_MAX_URL 2048u
#define MM_MAX_CA_PEM 12288u
#define MM_MAX_COOKIE 4096u
#define MM_MAX_CTYPE 256u
#define MM_MAX_PREAMBLE 16384u
#define MM_MAX_EPILOGUE 2048u
#define MM_MAX_PATH 256u
#define MM_STACK_BYTES 16384u
#define MM_TASK_PRIORITY 2
#define MM_TASK_CORE 0

enum {
    MM_STATE_IDLE = 0,
    MM_STATE_RUNNING = 1,
    MM_STATE_DONE = 2,
    MM_STATE_ERROR = 3,
};

typedef struct {
    module_host_api_v2 host;
    uint32_t owner;

    char *url;
    char *cookie;
    char *content_type;
    char *preamble;
    uint32_t preamble_len;
    char *file_path;
    char *epilogue;
    uint32_t epilogue_len;
    char *ca_pem;
    uint32_t timeout_ms;

    void *task;
    volatile int state;
    volatile int finished;
    volatile int stop_requested;
    volatile uint64_t sent;
    volatile uint64_t total;
    volatile int32_t http_status;
    volatile uint32_t body_len;
    char body[MM_BODY_MAX];
    char error[MM_ERR_MAX];
} mm_upload_instance_t;

static mm_upload_instance_t *g_instance;

static void *mm_memcpy(void *dst, const void *src, size_t n)
{
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    while (n--) *d++ = *s++;
    return dst;
}

static void mm_memset(void *dst, int value, size_t n)
{
    uint8_t *d = (uint8_t *)dst;
    while (n--) *d++ = (uint8_t)value;
}

static size_t mm_strlen(const char *s)
{
    size_t n = 0;
    if (!s) return 0;
    while (s[n]) n++;
    return n;
}

/* -nostdlib module: satisfy compiler-emitted libc calls locally. */
__attribute__((visibility("hidden"))) void *memcpy(void *dst, const void *src, size_t n)
{
    return mm_memcpy(dst, src, n);
}

__attribute__((visibility("hidden"))) void *memset(void *dst, int value, size_t n)
{
    mm_memset(dst, value, n);
    return dst;
}

__attribute__((visibility("hidden"))) size_t strlen(const char *s)
{
    return mm_strlen(s);
}

static void mm_barrier(void)
{
    __asm__ __volatile__("" ::: "memory");
}

static void set_error(mm_upload_instance_t *inst, const char *msg, int32_t code)
{
    size_t pos = 0;
    char digits[16];
    size_t dlen = 0;
    int negative = code < 0;
    uint32_t v = negative ? (uint32_t)(-code) : (uint32_t)code;
    if (!msg) msg = "upload failed";
    while (msg[pos] && pos + 1 < MM_ERR_MAX) {
        inst->error[pos] = msg[pos];
        pos++;
    }
    if (code != 0 && pos + 4 < MM_ERR_MAX) {
        inst->error[pos++] = ' ';
        inst->error[pos++] = '(';
        if (negative) inst->error[pos++] = '-';
        if (v == 0) {
            digits[dlen++] = '0';
        } else {
            while (v > 0 && dlen < sizeof(digits)) {
                digits[dlen++] = (char)('0' + (v % 10u));
                v /= 10u;
            }
        }
        while (dlen > 0 && pos + 2 < MM_ERR_MAX) {
            inst->error[pos++] = digits[--dlen];
        }
        inst->error[pos++] = ')';
    }
    inst->error[pos] = '\0';
}

static char *alloc_str(mm_upload_instance_t *inst, const char *src, size_t len)
{
    char *p;
    module_host_api_v2 *h = &inst->host;
    if (!src) return NULL;
    p = (char *)h->heap.malloc(len + 1, MODULE_HEAP_DEFAULT);
    if (!p) return NULL;
    mm_memcpy(p, src, len);
    p[len] = '\0';
    return p;
}

static int copy_lua_string(mm_upload_instance_t *inst, lua_State *L, int table_idx,
                           const char *key, size_t max_len, int required,
                           char **out, uint32_t *out_len)
{
    module_lua_api_t *lua = &inst->host.lua;
    int top = lua->gettop(L);
    const char *src = NULL;
    size_t len = 0;
    char *copy = NULL;

    *out = NULL;
    if (out_len) *out_len = 0;
    lua->getfield(L, table_idx, key);
    if (lua->isstring(L, -1)) {
        src = lua->tolstring(L, -1, &len);
    } else if (lua->isnumber(L, -1)) {
        src = lua->tostring(L, -1);
        len = src ? mm_strlen(src) : 0;
    }
    if (!src) {
        lua->settop(L, top);
        if (required) return MODULE_ERR_INVALID_ARG;
        return MODULE_OK;
    }
    if (len > max_len) {
        lua->settop(L, top);
        return MODULE_ERR_INVALID_ARG;
    }
    copy = alloc_str(inst, src, len);
    lua->settop(L, top);
    if (!copy) return MODULE_ERR_NO_MEMORY;
    *out = copy;
    if (out_len) *out_len = (uint32_t)len;
    return MODULE_OK;
}

static int32_t read_lua_integer(mm_upload_instance_t *inst, lua_State *L, int table_idx,
                                const char *key, int64_t def_value, int64_t min_value,
                                int64_t max_value)
{
    module_lua_api_t *lua = &inst->host.lua;
    int top = lua->gettop(L);
    int64_t value = def_value;
    lua->getfield(L, table_idx, key);
    if (lua->isnumber(L, -1)) value = lua->tointeger(L, -1);
    lua->settop(L, top);
    if (value < min_value) value = min_value;
    if (value > max_value) value = max_value;
    return (int32_t)value;
}

static void reset_config(mm_upload_instance_t *inst)
{
    module_host_api_v2 *h = &inst->host;
    if (inst->url) h->heap.free(inst->url);
    if (inst->cookie) h->heap.free(inst->cookie);
    if (inst->content_type) h->heap.free(inst->content_type);
    if (inst->preamble) h->heap.free(inst->preamble);
    if (inst->file_path) h->heap.free(inst->file_path);
    if (inst->epilogue) h->heap.free(inst->epilogue);
    if (inst->ca_pem) h->heap.free(inst->ca_pem);
    inst->url = NULL;
    inst->cookie = NULL;
    inst->content_type = NULL;
    inst->preamble = NULL;
    inst->preamble_len = 0;
    inst->file_path = NULL;
    inst->epilogue = NULL;
    inst->epilogue_len = 0;
    inst->ca_pem = NULL;
    inst->timeout_ms = 10000;
}

static void reap_finished(mm_upload_instance_t *inst)
{
    /* The host task trampoline deletes a worker task when its entry returns.
     * Never call task.remove() on an already-finished (auto-deleted) task. */
    if (inst->task && inst->finished) {
        inst->task = NULL;
        inst->finished = 0;
    }
}

static void *alloc_io_buffer(mm_upload_instance_t *inst, size_t size)
{
    module_host_api_v2 *h = &inst->host;
    void *buf = h->heap.malloc(size, MODULE_HEAP_PSRAM | MODULE_HEAP_8BIT);
    if (!buf) buf = h->heap.malloc(size, MODULE_HEAP_DEFAULT);
    return buf;
}

static int32_t write_all(mm_upload_instance_t *inst, module_http_client_v1_t client,
                         const void *data, uint32_t len)
{
    module_host_api_v2 *h = &inst->host;
    int32_t err;
    int retries = 0;
    if (len == 0) return MODULE_OK;
    for (;;) {
        if (inst->stop_requested) return MODULE_ERR_FAILED;
        err = h->http.write(inst->owner, client, data, len);
        /* write returns the number of bytes written, or a negative MODULE_ERR_*. */
        if (err >= 0) {
            inst->sent += (uint32_t)err;
            return err == (int32_t)len ? MODULE_OK : MODULE_ERR_IO;
        }
        if (err == MODULE_ERR_BUSY && retries++ < 500) {
            h->task.delay(20);
            continue;
        }
        return err;
    }
}

static void upload_worker(void *arg)
{
    mm_upload_instance_t *inst = (mm_upload_instance_t *)arg;
    module_host_api_v2 *h = &inst->host;
    void *file = NULL;
    module_http_client_v1_t client = 0;
    int has_client = 0;
    uint8_t *buf = NULL;
    int32_t err = MODULE_OK;
    const char *fail_msg = NULL;
    int cancelled = 0;

    if (!h->sd.open || !h->file.read || !h->file.size_bytes || !h->file.close ||
        !h->http.create || !h->http.set_header || !h->http.open || !h->http.write ||
        !h->http.fetch_headers || !h->http.read || !h->http.close) {
        fail_msg = "HTTP/file API unavailable";
        err = MODULE_ERR_UNSUPPORTED;
        goto done;
    }

    err = h->sd.open(inst->file_path, MODULE_FILE_READ, &file);
    if (err != MODULE_OK || !file) {
        file = NULL;
        fail_msg = "open file failed";
        goto done;
    }

    {
        uint64_t file_size = 0;
        uint64_t total = 0;
        err = h->file.size_bytes(file, &file_size);
        if (err != MODULE_OK) {
            fail_msg = "file size failed";
            goto done;
        }
        total = (uint64_t)inst->preamble_len + file_size + (uint64_t)inst->epilogue_len;
        if (total > 2147483647ULL) {
            fail_msg = "file too large";
            err = MODULE_ERR_INVALID_ARG;
            goto done;
        }
        inst->total = total;
    }

    {
        module_http_config_v1_t cfg;
        mm_memset(&cfg, 0, sizeof(cfg));
        cfg.url = inst->url;
        cfg.ca_pem = (inst->ca_pem && inst->ca_pem[0]) ? inst->ca_pem : NULL;
        cfg.timeout_ms = inst->timeout_ms;
        err = h->http.create(inst->owner, &cfg, &client);
        if (err != MODULE_OK) {
            fail_msg = "HTTP create failed";
            goto done;
        }
        has_client = 1;
    }

    if (inst->cookie && inst->cookie[0]) {
        err = h->http.set_header(inst->owner, client, "Cookie", inst->cookie);
        if (err != MODULE_OK) { fail_msg = "set cookie failed"; goto done; }
    }
    err = h->http.set_header(inst->owner, client, "Content-Type", inst->content_type);
    if (err != MODULE_OK) { fail_msg = "set content-type failed"; goto done; }
    err = h->http.set_header(inst->owner, client, "Accept", "application/json");
    if (err != MODULE_OK) { fail_msg = "set accept failed"; goto done; }
    err = h->http.set_header(inst->owner, client, "User-Agent", "HoloCubic-MeetingMemory/1.0");
    if (err != MODULE_OK) { fail_msg = "set user-agent failed"; goto done; }

    err = h->http.open(inst->owner, client, MODULE_HTTP_POST, (int32_t)inst->total);
    if (err != MODULE_OK) {
        fail_msg = "HTTP open failed";
        goto done;
    }

    if (inst->preamble_len > 0) {
        err = write_all(inst, client, inst->preamble, inst->preamble_len);
        if (err != MODULE_OK) {
            fail_msg = "upload preamble failed";
            if (inst->stop_requested) cancelled = 1;
            goto done;
        }
    }

    buf = (uint8_t *)alloc_io_buffer(inst, MM_READ_CHUNK);
    if (!buf) {
        err = MODULE_ERR_NO_MEMORY;
        fail_msg = "no memory";
        goto done;
    }

    for (;;) {
        size_t got = 0;
        if (inst->stop_requested) {
            cancelled = 1;
            err = MODULE_ERR_FAILED;
            goto done;
        }
        err = h->file.read(file, buf, MM_READ_CHUNK, &got);
        if (err != MODULE_OK) {
            fail_msg = "read file failed";
            goto done;
        }
        if (got == 0) break;
        err = write_all(inst, client, buf, (uint32_t)got);
        if (err != MODULE_OK) {
            fail_msg = "upload data failed";
            if (inst->stop_requested) cancelled = 1;
            goto done;
        }
    }

    if (inst->epilogue_len > 0) {
        err = write_all(inst, client, inst->epilogue, inst->epilogue_len);
        if (err != MODULE_OK) {
            fail_msg = "upload epilogue failed";
            if (inst->stop_requested) cancelled = 1;
            goto done;
        }
    }

    {
        module_http_response_v1_t resp;
        mm_memset(&resp, 0, sizeof(resp));
        err = h->http.fetch_headers(inst->owner, client, &resp);
        if (err != MODULE_OK) {
            fail_msg = "HTTP response failed";
            goto done;
        }
        inst->http_status = resp.status;
    }

    {
        uint8_t rbuf[512];
        uint32_t stored = 0;
        for (;;) {
            int32_t r = h->http.read(inst->owner, client, rbuf, (uint32_t)sizeof(rbuf));
            if (r == MODULE_ERR_BUSY) {
                h->task.delay(10);
                continue;
            }
            if (r == 0) break;
            if (r < 0) {
                err = r;
                fail_msg = "HTTP body read failed";
                goto done;
            }
            {
                uint32_t n = (uint32_t)r;
                uint32_t room = stored + 1 < MM_BODY_MAX ? (MM_BODY_MAX - 1 - stored) : 0;
                uint32_t take = n < room ? n : room;
                if (take > 0) {
                    mm_memcpy(inst->body + stored, rbuf, take);
                    stored += take;
                }
            }
        }
        inst->body[stored] = '\0';
        inst->body_len = stored;
    }

    err = MODULE_OK;
    fail_msg = NULL;

done:
    if (buf) h->heap.free(buf);
    if (file && h->file.close) h->file.close(file);
    if (has_client && h->http.close) h->http.close(inst->owner, client);
    if (cancelled) {
        inst->error[0] = '\0';
        inst->state = MM_STATE_IDLE;
    } else if (fail_msg || err != MODULE_OK) {
        set_error(inst, fail_msg ? fail_msg : "upload failed", err);
        inst->state = MM_STATE_ERROR;
    } else {
        inst->error[0] = '\0';
        inst->state = MM_STATE_DONE;
    }
    mm_barrier();
    inst->finished = 1;
}

static int l_start(lua_State *L)
{
    mm_upload_instance_t *inst = g_instance;
    module_lua_api_t *lua = &inst->host.lua;
    module_host_api_v2 *h = &inst->host;
    int32_t err;

    if (!inst) {
        lua->pushboolean(L, 0);
        lua->pushstring(L, "module not initialized");
        return 2;
    }
    reap_finished(inst);
    if (inst->task) {
        lua->pushboolean(L, 0);
        lua->pushstring(L, "busy");
        return 2;
    }
    reset_config(inst);
    inst->state = MM_STATE_RUNNING;
    inst->finished = 0;
    inst->stop_requested = 0;
    inst->sent = 0;
    inst->total = 0;
    inst->http_status = 0;
    inst->body_len = 0;
    inst->body[0] = '\0';
    inst->error[0] = '\0';

    err = copy_lua_string(inst, L, 1, "url", MM_MAX_URL, 1, &inst->url, NULL);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "content_type", MM_MAX_CTYPE, 1, &inst->content_type, NULL);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "preamble", MM_MAX_PREAMBLE, 1, &inst->preamble, &inst->preamble_len);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "file_path", MM_MAX_PATH, 1, &inst->file_path, NULL);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "epilogue", MM_MAX_EPILOGUE, 1, &inst->epilogue, &inst->epilogue_len);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "cookie", MM_MAX_COOKIE, 0, &inst->cookie, NULL);
    if (err == MODULE_OK) err = copy_lua_string(inst, L, 1, "ca_pem", MM_MAX_CA_PEM, 0, &inst->ca_pem, NULL);
    inst->timeout_ms = (uint32_t)read_lua_integer(inst, L, 1, "timeout_ms", 10000, 1000, 60000);

    if (err != MODULE_OK || !inst->url || !inst->content_type || !inst->preamble ||
        !inst->file_path || !inst->epilogue) {
        reset_config(inst);
        inst->error[0] = '\0';
        inst->state = MM_STATE_IDLE;
        lua->pushboolean(L, 0);
        lua->pushstring(L, "invalid arguments");
        return 2;
    }

    err = h->task.create_ex("mm_upload", upload_worker, inst, MM_STACK_BYTES,
                            MM_TASK_PRIORITY, MM_TASK_CORE, MODULE_HEAP_DEFAULT, &inst->task);
    if (err != MODULE_OK) {
        err = h->task.create_ex("mm_upload", upload_worker, inst, MM_STACK_BYTES,
                                MM_TASK_PRIORITY, MM_TASK_CORE,
                                MODULE_HEAP_PSRAM | MODULE_HEAP_8BIT, &inst->task);
    }
    if (err != MODULE_OK) {
        reset_config(inst);
        inst->state = MM_STATE_IDLE;
        lua->pushboolean(L, 0);
        lua->pushstring(L, "start worker failed");
        return 2;
    }
    lua->pushboolean(L, 1);
    return 1;
}

static int l_status(lua_State *L)
{
    mm_upload_instance_t *inst = g_instance;
    module_lua_api_t *lua = &inst->host.lua;
    int state = inst->state;
    const char *state_name = "idle";
    uint32_t body_len;

    if (state == MM_STATE_RUNNING) state_name = "running";
    else if (state == MM_STATE_DONE) state_name = "done";
    else if (state == MM_STATE_ERROR) state_name = "error";

    body_len = (state == MM_STATE_DONE) ? inst->body_len : 0;
    if (body_len > MM_BODY_MAX - 1) body_len = MM_BODY_MAX - 1;

    lua->newtable(L);
    lua->pushstring(L, state_name);
    lua->setfield(L, -2, "state");
    lua->pushinteger(L, (int64_t)inst->sent);
    lua->setfield(L, -2, "sent");
    lua->pushinteger(L, (int64_t)inst->total);
    lua->setfield(L, -2, "total");
    lua->pushinteger(L, (int64_t)inst->http_status);
    lua->setfield(L, -2, "http_status");
    lua->pushlstring(L, inst->body, body_len);
    lua->setfield(L, -2, "body");
    lua->pushstring(L, inst->error);
    lua->setfield(L, -2, "error");
    return 1;
}

static int l_cancel(lua_State *L)
{
    mm_upload_instance_t *inst = g_instance;
    if (inst && inst->task && !inst->finished) {
        inst->stop_requested = 1;
    }
    if (inst) inst->host.lua.pushboolean(L, 1);
    return 1;
}

static int l_reset(lua_State *L)
{
    mm_upload_instance_t *inst = g_instance;
    module_lua_api_t *lua = &inst->host.lua;
    if (!inst) {
        lua->pushboolean(L, 0);
        lua->pushstring(L, "module not initialized");
        return 2;
    }
    reap_finished(inst);
    if (inst->task) {
        lua->pushboolean(L, 0);
        lua->pushstring(L, "busy");
        return 2;
    }
    reset_config(inst);
    inst->state = MM_STATE_IDLE;
    inst->finished = 0;
    inst->stop_requested = 0;
    inst->sent = 0;
    inst->total = 0;
    inst->http_status = 0;
    inst->body_len = 0;
    inst->error[0] = '\0';
    lua->pushboolean(L, 1);
    return 1;
}

static int l_version(lua_State *L)
{
    g_instance->host.lua.pushstring(L, MM_UPLOAD_VERSION);
    return 1;
}

static const module_manifest_t g_manifest = {
    MODULE_MANIFEST_MAGIC,
    MODULE_SDK_VERSION,
    sizeof(module_manifest_t),
    "mm_upload",
    MM_UPLOAD_VERSION,
    "Streaming multipart HTTP(S) uploader for HoloCubic",
    0,
    MODULE_BOOTSTRAP_ABI_VERSION,
};

EXPORT const module_manifest_t *module_query_v1(void)
{
    return &g_manifest;
}

EXPORT int32_t module_create_v2(module_host_resolve_v2_fn resolve,
                                void *resolve_ctx,
                                const module_open_info_t *info,
                                void **out_instance)
{
    module_host_api_v2 host;
    int32_t err;
    mm_upload_instance_t *inst;

    if (!resolve || !out_instance) return MODULE_ERR_INVALID_ARG;
    *out_instance = NULL;
    err = module_sdk_resolve_host_v2(resolve, resolve_ctx, &host);
    if (err != MODULE_OK) return err;

    inst = (mm_upload_instance_t *)host.heap.calloc(1, sizeof(*inst),
                                                    MODULE_HEAP_INTERNAL | MODULE_HEAP_8BIT);
    if (!inst) return MODULE_ERR_NO_MEMORY;
    inst->host = host;
    inst->timeout_ms = 10000;
    if (info && info->size >= offsetof(module_open_info_t, owner_token) + sizeof(info->owner_token)) {
        inst->owner = info->owner_token;
    }
    g_instance = inst;
    *out_instance = inst;
    return MODULE_OK;
}

EXPORT int32_t module_luaopen_v1(void *instance, lua_State *L)
{
    mm_upload_instance_t *inst = (mm_upload_instance_t *)instance;
    module_host_api_v2 *h;
    g_instance = inst;
    h = &inst->host;

    h->lua.newtable(L);
    h->lua.pushcclosure(L, l_start, 0);
    h->lua.setfield(L, -2, "start");
    h->lua.pushcclosure(L, l_status, 0);
    h->lua.setfield(L, -2, "status");
    h->lua.pushcclosure(L, l_cancel, 0);
    h->lua.setfield(L, -2, "cancel");
    h->lua.pushcclosure(L, l_reset, 0);
    h->lua.setfield(L, -2, "reset");
    h->lua.pushcclosure(L, l_version, 0);
    h->lua.setfield(L, -2, "version");
    return MODULE_OK;
}

EXPORT void module_destroy_v1(void *instance)
{
    mm_upload_instance_t *inst = (mm_upload_instance_t *)instance;
    if (!inst) return;
    if (inst->task) {
        module_host_api_v2 *h = &inst->host;
        uint32_t start = h->time.millis ? h->time.millis() : 0;
        inst->stop_requested = 1;
        while (!inst->finished) {
            uint32_t now = h->time.millis ? h->time.millis() : start + 1000;
            if ((now - start) > 1500U) {
                if (h->task.remove) h->task.remove(inst->task);
                break;
            }
            if (h->task.delay) h->task.delay(10);
            else break;
        }
        inst->task = NULL;
    }
    reset_config(inst);
    if (g_instance == inst) g_instance = NULL;
    inst->host.heap.free(inst);
}
