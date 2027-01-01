import org.jetbrains.kotlin.gradle.plugin.mpp.KotlinNativeTarget

plugins {
    kotlin("multiplatform") version "2.4.21"
}

group = "io.github.sjapi"
version = "0.1.0-SNAPSHOT"

val native = rootProject.layout.projectDirectory.dir("build/native") // scripts/build-apple.sh
val core = rootProject.layout.projectDirectory.dir("../Sources/CGabriel/include")
val testServer = rootProject.layout.projectDirectory.dir("../Tests/GabrielTestSupport/include")
val fixtures = rootProject.layout.projectDirectory.dir("../Tests/CGabrielTests/Fixtures").asFile.canonicalPath

kotlin {
    explicitApi()
    jvmToolchain(21)
    compilerOptions { freeCompilerArgs.add("-Xexpect-actual-classes") }

    jvm()
    val apple = listOf(iosArm64(), iosSimulatorArm64(), macosArm64())
    apple.forEach { target: KotlinNativeTarget ->
        val libraries = native.dir(target.name).asFile
        target.compilations["main"].cinterops.create("gabriel") {
            includeDirs(core)
            extraOpts("-libraryPath", libraries.path)
        }
        target.compilations["test"].cinterops.create("testserver") {
            includeDirs(testServer)
            extraOpts("-libraryPath", libraries.path)
        }
        target.binaries.all {
            // the core is built for iOS 17 and macOS 14
            freeCompilerArgs += "-Xoverride-konan-properties=osVersionMin.ios_arm64=17.0;" +
                "osVersionMin.ios_simulator_arm64=17.0;osVersionMin.macos_arm64=14.0"
        }
    }

    sourceSets {
        commonMain.dependencies {
            api("io.ktor:ktor-client-core:3.6.3")
        }
        commonTest.dependencies {
            implementation(kotlin("test"))
            implementation("io.ktor:ktor-client-encoding:3.6.3")
        }
        val appleMain by creating { dependsOn(commonMain.get()) }
        val appleTest by creating { dependsOn(commonTest.get()) }
        apple.forEach {
            getByName("${it.name}Main").dependsOn(appleMain)
            getByName("${it.name}Test").dependsOn(appleTest)
        }
        val jvmShared by creating { dependsOn(commonMain.get()) }
        jvmMain.get().dependsOn(jvmShared)
    }
}

tasks.withType<Test>().configureEach {
    systemProperty("gabriel.jni", native.file("jvm/libgabriel_jni.dylib").asFile.path)
    systemProperty("gabriel.fixtures", fixtures)
    jvmArgs("-Xcheck:jni")
}
tasks.withType<org.jetbrains.kotlin.gradle.targets.native.tasks.KotlinNativeTest>().configureEach {
    environment("GABRIEL_FIXTURES", fixtures)
    environment("SIMCTL_CHILD_GABRIEL_FIXTURES", fixtures)
    providers.environmentVariable("GABRIEL_ONLINE").orNull?.let { environment("SIMCTL_CHILD_GABRIEL_ONLINE", it) }
}
// -Pgabriel.simulator=<udid of a booted simulator>: Gradle's own way to run the tests starts no system
// services, so there is no DNS and no trust store
providers.gradleProperty("gabriel.simulator").orNull?.let { udid ->
    tasks.withType<org.jetbrains.kotlin.gradle.targets.native.tasks.KotlinNativeSimulatorTest>().configureEach {
        standalone.set(false)
        device.set(udid)
    }
}
