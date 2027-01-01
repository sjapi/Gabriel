/* The tests' server (Tests/GabrielTestSupport) for tests on a JVM. Not part of the library. */
#include "test_server.h"

#include <jni.h>

#define API(type, name) JNIEXPORT type JNICALL Java_io_github_sjapi_gabriel_TestServerJni_##name

static ts_server *server_of(jlong handle) { return (ts_server *)(intptr_t)handle; }

/* cert null: plain HTTP; else HTTP/1.1, HTTP/2 and HTTP/3 with TLS */
API(jlong, start)(JNIEnv *env, jclass c, jstring cert, jstring key) {
    if (!cert) return (jlong)(intptr_t)ts_server_start(NULL, NULL);
    const char *cert_path = (*env)->GetStringUTFChars(env, cert, NULL);
    const char *key_path = (*env)->GetStringUTFChars(env, key, NULL);
    ts_server *server = cert_path && key_path ? ts_server_start_http3(cert_path, key_path, false, false) : NULL;
    if (cert_path) (*env)->ReleaseStringUTFChars(env, cert, cert_path);
    if (key_path) (*env)->ReleaseStringUTFChars(env, key, key_path);
    return (jlong)(intptr_t)server;
}

API(jint, port)(JNIEnv *env, jclass c, jlong server) { return ts_server_port(server_of(server)); }
API(jint, endless)(JNIEnv *env, jclass c, jlong server) { return ts_server_endless_open(server_of(server)); }
API(jint, closeCode)(JNIEnv *env, jclass c, jlong server) { return ts_server_ws_close_code(server_of(server)); }
API(void, stop)(JNIEnv *env, jclass c, jlong server) { ts_server_stop(server_of(server)); }
