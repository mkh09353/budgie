// Flat C wrapper around transcribe.cpp for Budgie.
//
// Budgie loads speech engines with dlopen and calls a handful of plain C
// functions (see ParakeetLibrary in StreamingTranscriber.swift). This file
// gives transcribe.cpp the same shape: an opaque handle, strings in and out,
// no structs to mirror in Swift. It is linked together with transcribe.cpp's
// static libraries into one libbudgie_transcribe.dylib that exports only the
// btc_* functions, so its ggml copy never meets parakeet.cpp's.
//
// Build: tools/build-transcribe.sh. One handle is used from one thread at a
// time (Budgie's engine queue); separate handles are independent.

#include "transcribe.h"
#include "transcribe/parakeet.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BTC_API __attribute__((visibility("default")))

enum { BTC_ABI_VERSION = 1, BTC_MAX_TERMS = 256 };

typedef struct btc_handle {
    struct transcribe_session * session;
    char error[512];
    bool streaming;
} btc_handle;

static void set_error(btc_handle * h, const char * format, ...) {
    if (h == NULL) return;
    va_list args;
    va_start(args, format);
    vsnprintf(h->error, sizeof h->error, format, args);
    va_end(args);
}

static char * copy_string(const char * text) {
    const char * source = text ? text : "";
    size_t n = strlen(source);
    char * out = malloc(n + 1);
    if (out) memcpy(out, source, n + 1);
    return out;
}

/// Splits newline-separated terms into `terms`, pointing into `storage`
/// (a copy the caller frees). Blank lines are skipped.
static int split_terms(const char * vocabulary, char ** storage, const char ** terms) {
    *storage = NULL;
    if (vocabulary == NULL || vocabulary[0] == '\0') return 0;
    *storage = copy_string(vocabulary);
    if (*storage == NULL) return 0;
    int count = 0;
    char * cursor = *storage;
    while (cursor && *cursor && count < BTC_MAX_TERMS) {
        char * line = cursor;
        char * newline = strchr(cursor, '\n');
        if (newline) {
            *newline = '\0';
            cursor = newline + 1;
        } else {
            cursor = NULL;
        }
        while (*line == ' ' || *line == '\t') line++;
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == ' ' || line[n - 1] == '\t' || line[n - 1] == '\r')) line[--n] = '\0';
        if (n > 0) terms[count++] = line;
    }
    return count;
}

static void quiet_log(transcribe_log_level level, const char * msg, void * userdata) {
    (void) userdata;
    if (level == TRANSCRIBE_LOG_LEVEL_ERROR && msg) fprintf(stderr, "transcribe.cpp: %s", msg);
}

BTC_API int btc_abi_version(void) { return BTC_ABI_VERSION; }

BTC_API const char * btc_version(void) { return transcribe_version(); }

/// Loads `path` on the best device (Metal on Apple silicon). Returns NULL
/// and writes a message into `error` (if given) on failure.
BTC_API btc_handle * btc_load(const char * path, char * error, int error_size) {
    static bool configured = false;
    if (!configured) {
        transcribe_log_set(quiet_log, NULL);
        // Keep GPU memory resident for a minute after each use (upstream: 3),
        // so the Metal heartbeat goes back to sleep soon after dictation.
        setenv("GGML_METAL_RESIDENCY_KEEP_ALIVE_S", "60", 0);
        configured = true;
    }
    btc_handle * h = calloc(1, sizeof *h);
    if (h == NULL) {
        if (error && error_size > 0) snprintf(error, (size_t) error_size, "out of memory");
        return NULL;
    }
    transcribe_status status = transcribe_open(path, NULL, NULL, &h->session);
    if (status != TRANSCRIBE_OK || h->session == NULL) {
        if (error && error_size > 0) {
            snprintf(error, (size_t) error_size, "%s", transcribe_status_string(status));
        }
        free(h);
        return NULL;
    }
    return h;
}

BTC_API void btc_free(btc_handle * h) {
    if (h == NULL) return;
    if (h->session) transcribe_session_free(h->session);
    free(h);
}

BTC_API const char * btc_last_error(btc_handle * h) { return h ? h->error : "no handle"; }

/// The compute backend the model landed on, e.g. "MTL0" or "CPU".
BTC_API const char * btc_backend(btc_handle * h) {
    if (h == NULL || h->session == NULL) return "";
    const char * backend = transcribe_model_backend(transcribe_get_model(h->session));
    return backend ? backend : "";
}

BTC_API void btc_free_string(char * text) { free(text); }

static void fill_run_params(struct transcribe_run_params * params, const char ** terms, int n_terms) {
    transcribe_run_params_init(params);
    params->language = "en";
    params->timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    if (n_terms > 0) {
        params->vocabulary = terms;
        params->n_vocabulary = n_terms;
    }
}

/// One-shot transcription of 16 kHz mono float PCM. `vocabulary` is
/// newline-separated custom terms (or NULL). Returns a malloc'd string to
/// free with btc_free_string, or NULL on failure.
BTC_API char * btc_transcribe(btc_handle * h, const float * pcm, int n_samples, const char * vocabulary) {
    if (h == NULL || h->session == NULL) return NULL;
    if (h->streaming) {
        transcribe_stream_reset(h->session);
        h->streaming = false;
    }
    if (pcm == NULL || n_samples <= 0) return copy_string("");
    const char * terms[BTC_MAX_TERMS];
    char * storage = NULL;
    int n_terms = split_terms(vocabulary, &storage, terms);
    struct transcribe_run_params params;
    fill_run_params(&params, terms, n_terms);
    transcribe_status status = transcribe_run(h->session, pcm, n_samples, &params);
    free(storage);
    if (status != TRANSCRIBE_OK) {
        set_error(h, "transcribe_run: %s", transcribe_status_string(status));
        return NULL;
    }
    return copy_string(transcribe_full_text(h->session));
}

/// Starts a buffered stream. `chunk_ms` / `right_ms` are multiples of 80 ms
/// (or -1 for the model default); the left context is the model default.
/// Returns 0 on success.
BTC_API int btc_stream_begin(btc_handle * h, int chunk_ms, int right_ms, const char * vocabulary) {
    if (h == NULL || h->session == NULL) return -1;
    if (h->streaming) {
        transcribe_stream_reset(h->session);
        h->streaming = false;
    }
    const char * terms[BTC_MAX_TERMS];
    char * storage = NULL;
    int n_terms = split_terms(vocabulary, &storage, terms);
    struct transcribe_run_params params;
    fill_run_params(&params, terms, n_terms);

    struct transcribe_parakeet_buffered_stream_ext buffered;
    transcribe_parakeet_buffered_stream_ext_init(&buffered);
    buffered.chunk_ms = chunk_ms;
    buffered.right_ms = right_ms;
    struct transcribe_stream_params stream;
    transcribe_stream_params_init(&stream);
    const struct transcribe_model * model = transcribe_get_model(h->session);
    if (transcribe_model_accepts_ext_kind(model, TRANSCRIBE_EXT_SLOT_STREAM, buffered.ext.kind)) {
        stream.family = &buffered.ext;
    }

    transcribe_status status = transcribe_stream_begin(h->session, &params, &stream);
    free(storage);
    if (status != TRANSCRIBE_OK) {
        set_error(h, "stream_begin: %s", transcribe_status_string(status));
        return (int) status;
    }
    h->streaming = true;
    return 0;
}

static char * current_text(btc_handle * h) {
    struct transcribe_stream_text text;
    transcribe_stream_text_init(&text);
    if (transcribe_stream_get_text(h->session, &text) != TRANSCRIBE_OK) {
        return copy_string(transcribe_full_text(h->session));
    }
    return copy_string(text.full_text);
}

/// Feeds 16 kHz mono float PCM and returns the whole transcript so far
/// (malloc'd), or NULL on failure.
BTC_API char * btc_stream_feed(btc_handle * h, const float * pcm, int n_samples) {
    if (h == NULL || h->session == NULL || !h->streaming) {
        set_error(h, "no active stream");
        return NULL;
    }
    if (pcm != NULL && n_samples > 0) {
        struct transcribe_stream_update update;
        transcribe_stream_update_init(&update);
        transcribe_status status = transcribe_stream_feed(h->session, pcm, n_samples, &update);
        if (status != TRANSCRIBE_OK) {
            set_error(h, "stream_feed: %s", transcribe_status_string(status));
            h->streaming = false;
            return NULL;
        }
    }
    return current_text(h);
}

/// Flushes the stream and returns the final transcript (malloc'd), or NULL.
BTC_API char * btc_stream_finalize(btc_handle * h) {
    if (h == NULL || h->session == NULL || !h->streaming) {
        set_error(h, "no active stream");
        return NULL;
    }
    struct transcribe_stream_update update;
    transcribe_stream_update_init(&update);
    transcribe_status status = transcribe_stream_finalize(h->session, &update);
    h->streaming = false;
    if (status != TRANSCRIBE_OK) {
        set_error(h, "stream_finalize: %s", transcribe_status_string(status));
        return NULL;
    }
    return current_text(h);
}

/// Drops an active stream without finishing it.
BTC_API void btc_stream_cancel(btc_handle * h) {
    if (h == NULL || h->session == NULL || !h->streaming) return;
    transcribe_stream_reset(h->session);
    h->streaming = false;
}
