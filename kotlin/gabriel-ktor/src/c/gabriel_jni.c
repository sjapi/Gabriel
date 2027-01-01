/*
 * JNI layer between io.github.sjapi.gabriel.Jni (Kotlin) and the C core, for Android
 * and for tests on a desktop JVM.
 *
 * Text crosses as UTF-8 bytes in byte[], never as jstring: header bytes need not be
 * valid UTF-8, and JNI strings use a modified UTF-8. Lists are NUL-terminated fields one
 * after the other: "name\0value\0name\0value\0". Kotlin refuses a NUL inside a field.
 */
#include "gabriel.h"

#include <jni.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define API(type, name) JNIEXPORT type JNICALL Java_io_github_sjapi_gabriel_Jni_##name

static JavaVM *vm;
static pthread_key_t attached;
static jmethodID m_response, m_data, m_body_wanted, m_complete, m_open, m_message, m_close;

static void detach(void *env) { (*vm)->DetachCurrentThread(vm); }

/* The client's network thread is not a Java thread: it is attached on its first
 * callback and detached when it ends. */
static JNIEnv *env_of_thread(void) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK) return env;
#ifdef __ANDROID__
    if ((*vm)->AttachCurrentThreadAsDaemon(vm, &env, NULL) != JNI_OK) return NULL;
#else
    if ((*vm)->AttachCurrentThreadAsDaemon(vm, (void **)&env, NULL) != JNI_OK) return NULL;
#endif
    pthread_setspecific(attached, env);
    return env;
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *java, void *reserved) {
    JNIEnv *env;
    vm = java;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    if (pthread_key_create(&attached, detach)) return JNI_ERR;
    jclass http = (*env)->FindClass(env, "io/github/sjapi/gabriel/NativeListener");
    if (!http) return JNI_ERR;
    m_response = (*env)->GetMethodID(env, http, "onResponse", "(II[B)V");
    m_data = (*env)->GetMethodID(env, http, "onData", "([B)V");
    m_body_wanted = (*env)->GetMethodID(env, http, "onBodyWanted", "(JJ)V");
    m_complete = (*env)->GetMethodID(env, http, "onComplete", "(I[B)V");
    jclass ws = (*env)->FindClass(env, "io/github/sjapi/gabriel/NativeSocketListener");
    if (!ws) return JNI_ERR;
    m_open = (*env)->GetMethodID(env, ws, "onOpen", "(II[B)V");
    m_message = (*env)->GetMethodID(env, ws, "onMessage", "(Z[B)V");
    m_close = (*env)->GetMethodID(env, ws, "onClose", "(II[B)V");
    bool all = m_response && m_data && m_body_wanted && m_complete && m_open && m_message && m_close;
    return all ? JNI_VERSION_1_6 : JNI_ERR;
}

/* ---- callbacks ---------------------------------------------------------- */

static jbyteArray bytes_of(JNIEnv *env, const void *data, size_t length) {
    jbyteArray array = (*env)->NewByteArray(env, (jsize)length);
    if (array && length) (*env)->SetByteArrayRegion(env, array, 0, (jsize)length, data);
    return array;
}

/* A callback that throws must not leave the exception pending: the network thread goes on
 * with the other requests. */
static void done(JNIEnv *env) {
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
    (*env)->PopLocalFrame(env, NULL);
}

static jbyteArray head_of(JNIEnv *env, const gab_response *r) {
    size_t size = 0;
    for (size_t i = 0; i < r->header_count; i++) size += strlen(r->headers[i].name) + strlen(r->headers[i].value) + 2;
    char *buffer = malloc(size ? size : 1), *p = buffer;
    if (!buffer) return NULL;
    for (size_t i = 0; i < r->header_count; i++) {
        p = stpcpy(p, r->headers[i].name) + 1;
        p = stpcpy(p, r->headers[i].value) + 1;
    }
    jbyteArray array = bytes_of(env, buffer, size);
    free(buffer);
    return array;
}

static void on_response(void *listener, const gab_response *r) {
    JNIEnv *env = env_of_thread();
    if (!env || (*env)->PushLocalFrame(env, 4)) return;
    jbyteArray head = head_of(env, r);
    if (head) (*env)->CallVoidMethod(env, listener, m_response, (jint)r->status, (jint)r->http_version, head);
    done(env);
}

static void on_data(void *listener, const void *data, size_t length) {
    JNIEnv *env = env_of_thread();
    if (!env || (*env)->PushLocalFrame(env, 4)) return;
    jbyteArray bytes = bytes_of(env, data, length);
    if (bytes) (*env)->CallVoidMethod(env, listener, m_data, bytes);
    done(env);
}

static void on_body_wanted(void *listener, gab_task task, uint64_t offset) {
    JNIEnv *env = env_of_thread();
    if (!env || (*env)->PushLocalFrame(env, 4)) return;
    (*env)->CallVoidMethod(env, listener, m_body_wanted, (jlong)task, (jlong)offset);
    done(env);
}

static void on_complete(void *listener, gab_error error, const char *message, const gab_metrics *metrics) {
    JNIEnv *env = env_of_thread();
    if (!env) return;
    if (!(*env)->PushLocalFrame(env, 4)) {
        jbyteArray text = bytes_of(env, message, strlen(message));
        if (!text) (*env)->ExceptionClear(env); /* no memory for the message: still complete */
        (*env)->CallVoidMethod(env, listener, m_complete, (jint)error, text);
        done(env);
    }
    (*env)->DeleteGlobalRef(env, listener);
}

static void on_open(void *listener, const gab_response *r) {
    JNIEnv *env = env_of_thread();
    if (!env || (*env)->PushLocalFrame(env, 4)) return;
    jbyteArray head = head_of(env, r);
    if (head) (*env)->CallVoidMethod(env, listener, m_open, (jint)r->status, (jint)r->http_version, head);
    done(env);
}

static void on_message(void *listener, gab_ws_type type, const void *data, size_t length) {
    JNIEnv *env = env_of_thread();
    if (!env || (*env)->PushLocalFrame(env, 4)) return;
    jbyteArray bytes = bytes_of(env, data, length);
    if (bytes) (*env)->CallVoidMethod(env, listener, m_message, (jboolean)(type == GAB_WS_TEXT), bytes);
    done(env);
}

static void on_close(void *listener, gab_error error, int code, const char *reason) {
    JNIEnv *env = env_of_thread();
    if (!env) return;
    if (!(*env)->PushLocalFrame(env, 4)) {
        jbyteArray text = bytes_of(env, reason, strlen(reason));
        if (!text) (*env)->ExceptionClear(env);
        (*env)->CallVoidMethod(env, listener, m_close, (jint)error, (jint)code, text);
        done(env);
    }
    (*env)->DeleteGlobalRef(env, listener);
}

/* ---- calls -------------------------------------------------------------- */

/* A copy of a byte[] with a NUL after it; NULL for null or without memory. */
static char *copy_of(JNIEnv *env, jbyteArray array, size_t *length) {
    if (!array) return NULL;
    jsize n = (*env)->GetArrayLength(env, array);
    char *copy = malloc((size_t)n + 1);
    if (!copy) return NULL;
    (*env)->GetByteArrayRegion(env, array, 0, n, (jbyte *)copy);
    copy[n] = 0;
    if (length) *length = (size_t)n;
    return copy;
}

/* "name\0value\0..." to headers that point into it; NULL for none or without memory. */
static gab_header *split(char *fields, size_t length, size_t *count) {
    size_t nuls = 0;
    for (size_t i = 0; i < length; i++) nuls += !fields[i];
    *count = nuls / 2;
    gab_header *headers = *count ? calloc(*count, sizeof *headers) : NULL;
    if (!headers) return NULL;
    char *p = fields;
    for (size_t i = 0; i < *count; i++) {
        headers[i].name = p;
        p += strlen(p) + 1;
        headers[i].value = p;
        p += strlen(p) + 1;
    }
    return headers;
}

static gab_client *client_of(jlong handle) { return (gab_client *)(intptr_t)handle; }

API(jlong, create)(JNIEnv *env, jclass c, jbyteArray ca_file, jbyteArray pins, jdouble connect_timeout,
                   jint max_connections, jint http_version, jdouble ping_interval) {
    gab_config config = gab_config_default();
    char *ca = copy_of(env, ca_file, NULL), *pin = copy_of(env, pins, NULL);
    gab_client *client = NULL;
    /* a setting that was given but not copied must not be dropped: it decides who is trusted */
    if ((ca || !ca_file) && (pin || !pins)) {
        config.ca_file = ca;
        config.pinned_public_key = pin;
        config.connect_timeout = connect_timeout;
        config.max_connections_per_host = (uint32_t)max_connections;
        config.http_version = (gab_http_version)http_version;
        config.ws_ping_interval = ping_interval;
        client = gab_client_create(&config);
    }
    free(ca);
    free(pin);
    return (jlong)(intptr_t)client;
}

API(void, destroy)(JNIEnv *env, jclass c, jlong client) { gab_client_destroy(client_of(client)); }

/* body: the whole body or null; streamed: it is written later, length its size or 0 */
API(jlong, start)(JNIEnv *env, jclass c, jlong client, jbyteArray method, jbyteArray url, jbyteArray headers,
                  jbyteArray body, jboolean streamed, jlong length, jobject listener) {
    size_t header_bytes = 0, body_bytes = 0, count = 0;
    char *m = copy_of(env, method, NULL), *u = copy_of(env, url, NULL);
    char *h = copy_of(env, headers, &header_bytes), *b = copy_of(env, body, &body_bytes);
    gab_header *list = h ? split(h, header_bytes, &count) : NULL;
    gab_task task = 0;
    jobject ref = (*env)->NewGlobalRef(env, listener);
    if (m && u && h && ref && (b || !body) && (list || !count)) {
        gab_request request = gab_request_make(m, u);
        request.headers = list;
        request.header_count = count;
        request.body = b;
        request.body_length = streamed ? (size_t)length : body_bytes;
        request.body_stream = streamed;
        request.timeout = 0;       /* Ktor's HttpTimeout cancels the call */
        request.max_redirects = 0; /* Ktor's HttpRedirect follows them */
        gab_callbacks callbacks = {.context = ref, .on_response = on_response, .on_data = on_data,
                                   .on_complete = on_complete, .on_body_wanted = on_body_wanted};
        task = gab_client_start(client_of(client), &request, &callbacks);
    }
    if (!task && ref) (*env)->DeleteGlobalRef(env, ref);
    free(list);
    free(m);
    free(u);
    free(h);
    free(b);
    return (jlong)task;
}

API(jboolean, writeBody)(JNIEnv *env, jclass c, jlong client, jlong task, jlong offset, jbyteArray data, jint length) {
    jbyte *bytes = (*env)->GetByteArrayElements(env, data, NULL);
    if (!bytes) return JNI_FALSE;
    bool ok = gab_client_write_body(client_of(client), (gab_task)task, (uint64_t)offset, bytes, (size_t)length);
    (*env)->ReleaseByteArrayElements(env, data, bytes, JNI_ABORT);
    return ok;
}

API(jboolean, endBody)(JNIEnv *env, jclass c, jlong client, jlong task, jlong offset) {
    return gab_client_end_body(client_of(client), (gab_task)task, (uint64_t)offset, NULL, 0);
}

API(jboolean, cancel)(JNIEnv *env, jclass c, jlong client, jlong task) {
    return gab_client_cancel(client_of(client), (gab_task)task);
}

API(jboolean, pause)(JNIEnv *env, jclass c, jlong client, jlong task, jboolean paused) {
    return gab_client_pause_response(client_of(client), (gab_task)task, paused);
}

API(void, resetConnections)(JNIEnv *env, jclass c, jlong client) { gab_client_reset_connections(client_of(client)); }

API(jlong, openSocket)(JNIEnv *env, jclass c, jlong client, jbyteArray url, jbyteArray headers, jobject listener) {
    size_t header_bytes = 0, count = 0;
    char *u = copy_of(env, url, NULL), *h = copy_of(env, headers, &header_bytes);
    gab_header *list = h ? split(h, header_bytes, &count) : NULL;
    gab_task task = 0;
    jobject ref = (*env)->NewGlobalRef(env, listener);
    if (u && h && ref && (list || !count)) {
        gab_request request = gab_request_make("GET", u);
        request.headers = list;
        request.header_count = count;
        request.timeout = 0;
        gab_ws_callbacks callbacks = {.context = ref, .on_open = on_open, .on_message = on_message,
                                      .on_close = on_close};
        task = gab_ws_open(client_of(client), &request, &callbacks);
    }
    if (!task && ref) (*env)->DeleteGlobalRef(env, ref);
    free(list);
    free(u);
    free(h);
    return (jlong)task;
}

API(jboolean, sendMessage)(JNIEnv *env, jclass c, jlong client, jlong socket, jboolean text, jbyteArray data) {
    jsize length = (*env)->GetArrayLength(env, data);
    jbyte *bytes = (*env)->GetByteArrayElements(env, data, NULL);
    if (!bytes) return JNI_FALSE;
    bool ok = gab_ws_send(client_of(client), (gab_task)socket, text ? GAB_WS_TEXT : GAB_WS_BINARY, bytes, (size_t)length);
    (*env)->ReleaseByteArrayElements(env, data, bytes, JNI_ABORT);
    return ok;
}

API(jboolean, closeSocket)(JNIEnv *env, jclass c, jlong client, jlong socket, jint code, jbyteArray reason) {
    char *text = copy_of(env, reason, NULL);
    bool ok = gab_ws_close(client_of(client), (gab_task)socket, code, text);
    free(text);
    return ok;
}

API(jbyteArray, version)(JNIEnv *env, jclass c) {
    const char *version = gab_version();
    return bytes_of(env, version, strlen(version));
}
