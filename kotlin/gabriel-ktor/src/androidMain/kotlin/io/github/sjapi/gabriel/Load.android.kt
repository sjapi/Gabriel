package io.github.sjapi.gabriel

internal actual fun loadNative(): Unit = System.loadLibrary("gabriel_jni")
