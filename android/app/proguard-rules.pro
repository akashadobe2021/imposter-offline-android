# Minimal keep rules for mobile_scanner ML Kit barcode models (CameraX ships its own consumer rules)
-keep class com.google.mlkit.vision.barcode.** { *; }
-dontwarn com.google.mlkit.**
-dontwarn com.google.android.odml.**
