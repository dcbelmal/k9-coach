# ML Kit (odczyt etykiety): używamy tylko alfabetu łacińskiego,
# pozostałe moduły językowe nie są dołączone do aplikacji.
-dontwarn com.google.mlkit.vision.text.chinese.**
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**

# 0.28.1: aktualizacja firmware obroży (Nordic Android-DFU-Library + wtyczka
# nordic_dfu) – bez zmiany nazw i usuwania klas usług DFU.
-keep class no.nordicsemi.android.dfu.** { *; }
-keep class dev.steenbakker.nordicdfu.** { *; }
