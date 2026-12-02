plugins {
    id("com.android.application") version "9.3.1" apply false
}

allprojects {
    // Bump AGP's built-in Kotlin compiler classpath to match libghostty-android (2.4.10).
    configurations.matching { it.name in setOf("kotlinCompilerClasspath", "kotlinBuildToolsApiClasspath") }
        .configureEach {
            resolutionStrategy.eachDependency {
                if (requested.group == "org.jetbrains.kotlin") {
                    useVersion("2.4.10")
                }
            }
        }
}
