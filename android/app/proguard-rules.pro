# Read by the Flutter Gradle plugin for release builds, which run R8.

# libtor.so reaches into TorService by name: it looks up the fields
# `torConfiguration` and `torControlFd`, and the native methods. Renamed or
# removed, tor crashes the app the first time it is switched on, and only in a
# release build. The library ships no rules of its own.
-keep class org.torproject.jni.TorService { *; }
