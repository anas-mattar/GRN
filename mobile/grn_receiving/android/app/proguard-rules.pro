# google_mlkit_text_recognition references the Chinese, Devanagari, Japanese and Korean recognizers,
# which are optional dependencies this app does not include (it reads Latin script only).
# Without these rules R8 stops the release build with "Missing class ...TextRecognizerOptions".
-dontwarn com.google.mlkit.vision.text.chinese.**
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**
