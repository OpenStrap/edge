# Picked up by the Flutter Gradle plugin for release builds.
# flutter_local_notifications stores scheduled reminders as Gson JSON and reads
# them back through a generic TypeToken. Field names must also stay the same
# from one release to the next, or pending reminders are lost on update.
-keepattributes Signature
-keepattributes *Annotation*
-keep class com.dexterous.flutterlocalnotifications.** { *; }
-keep class com.google.gson.reflect.TypeToken { *; }
-keep class * extends com.google.gson.reflect.TypeToken
-dontwarn sun.misc.**
