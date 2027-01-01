package io.github.sjapi.gabriel

/** A desktop JVM is here only to test the JNI layer: the path of the library comes from Gradle. */
internal actual fun loadNative() {
    System.load(System.getProperty("gabriel.jni") ?: error("Set the system property gabriel.jni to libgabriel_jni"))
}
