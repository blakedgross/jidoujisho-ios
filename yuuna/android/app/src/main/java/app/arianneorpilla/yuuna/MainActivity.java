package app.arianneorpilla.yuuna;

import androidx.annotation.NonNull;
import com.ryanheise.audioservice.AudioServiceActivity;
import io.flutter.embedding.engine.FlutterEngine;

public class MainActivity extends AudioServiceActivity {
    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);
        if (!flutterEngine.getPlugins().has(FolderImportPlugin.class)) {
            flutterEngine.getPlugins().add(new FolderImportPlugin());
        }
        if (!flutterEngine.getPlugins().has(MokuroDownloadPlugin.class)) {
            flutterEngine.getPlugins().add(new MokuroDownloadPlugin());
        }
    }
}
