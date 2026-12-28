# Don't obfuscate code
-dontobfuscate

# Rust constructs these results by class name and constructor descriptor in
# crates/client/src/android_session.rs. Java has no matching "new" calls.
-keep class com.limelight.FlashLinkSession$Snapshot {
    <init>(java.lang.String, java.lang.String, java.lang.String, java.lang.String, long, int, long, boolean, boolean, boolean);
}
-keep class com.limelight.FlashLinkSession$DiscoveredHost {
    <init>(java.lang.String, java.lang.String, java.lang.String, int);
}
-keep class com.limelight.FlashLinkSession$DesktopChoice {
    <init>(int, int);
}

# Called by the Rust QUIC signer in crates/client/src/quic.rs.
-keepclassmembers class com.limelight.FlashLinkQuicSigner {
    byte[] sign(byte[]);
}
-keep class com.limelight.binding.input.evdev.* {*;}

# Moonlight common
-keep class com.limelight.nvstream.jni.* {*;}

# Okio
-keep class sun.misc.Unsafe {*;}
-dontwarn java.nio.file.*
-dontwarn org.codehaus.mojo.animal_sniffer.IgnoreJRERequirement
-dontwarn okio.**

# BouncyCastle
-keep class org.bouncycastle.jcajce.provider.asymmetric.* {*;}
-keep class org.bouncycastle.jcajce.provider.asymmetric.util.* {*;}
-keep class org.bouncycastle.jcajce.provider.asymmetric.rsa.* {*;}
-keep class org.bouncycastle.jcajce.provider.digest.** {*;}
-keep class org.bouncycastle.jcajce.provider.symmetric.** {*;}
-keep class org.bouncycastle.jcajce.spec.* {*;}
-keep class org.bouncycastle.jce.** {*;}
-dontwarn javax.naming.**

# jMDNS
-dontwarn javax.jmdns.impl.DNSCache
-dontwarn org.slf4j.**
