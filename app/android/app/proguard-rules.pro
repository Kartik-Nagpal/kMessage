# ImeContent.kt swaps this private field by name (keyboard pictures); R8
# must not rename or remove it.
-keepclassmembers class io.flutter.embedding.android.FlutterView {
    private io.flutter.plugin.editing.TextInputPlugin textInputPlugin;
}
