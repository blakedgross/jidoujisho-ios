package app.arianneorpilla.yuuna;

import android.app.Activity;
import android.content.ContentResolver;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import androidx.annotation.NonNull;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.UUID;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry.ActivityResultListener;

/** Copies a Storage Access Framework tree into app storage for the Mokuro WebView. */
final class FolderImportPlugin implements FlutterPlugin, ActivityAware, ActivityResultListener {
    private static final String CHANNEL = "app.arianneorpilla.yuuna/folder_import";
    private static final int PICK_FOLDER = 0x4D4B;
    private static final String DISPLAY_NAME = DocumentsContract.Document.COLUMN_DISPLAY_NAME;
    private static final String DOCUMENT_ID = DocumentsContract.Document.COLUMN_DOCUMENT_ID;
    private static final String MIME_TYPE = DocumentsContract.Document.COLUMN_MIME_TYPE;
    private static final String[] CHILD_COLUMNS = {DOCUMENT_ID, DISPLAY_NAME, MIME_TYPE};

    private final Handler main = new Handler(Looper.getMainLooper());
    private MethodChannel channel;
    private ContentResolver resolver;
    private ActivityPluginBinding activityBinding;
    private MethodChannel.Result pendingResult;
    private File pendingDestination;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        resolver = binding.getApplicationContext().getContentResolver();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this::onMethodCall);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        activityBinding = binding;
        binding.addActivityResultListener(this);
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        onAttachedToActivity(binding);
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        activityBinding.removeActivityResultListener(this);
        activityBinding = null;
    }

    @Override
    public void onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges();
        if (pendingDestination != null) {
            finish(null, null);
        }
    }

    private void onMethodCall(MethodCall call, MethodChannel.Result result) {
        if (!call.method.equals("importFolder")) {
            result.notImplemented();
            return;
        }
        if (pendingResult != null) {
            result.error("busy", "A folder is already being imported", null);
            return;
        }
        if (activityBinding == null) {
            result.error("no_window", "No window to present from", null);
            return;
        }
        String destination = call.argument("destination");
        if (destination == null) {
            result.error("no_destination", "No destination for the imported folder", null);
            return;
        }
        pendingResult = result;
        pendingDestination = new File(destination);
        try {
            Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE);
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
            activityBinding.getActivity().startActivityForResult(intent, PICK_FOLDER);
        } catch (RuntimeException error) {
            finish(null, error);
        }
    }

    @Override
    public boolean onActivityResult(int requestCode, int resultCode, Intent data) {
        if (requestCode != PICK_FOLDER || pendingDestination == null) {
            return false;
        }
        File destination = pendingDestination;
        pendingDestination = null;
        Uri tree = data == null ? null : data.getData();
        if (resultCode != Activity.RESULT_OK || tree == null) {
            finish(null, null);
            return true;
        }
        // Copy while the activity's temporary read grant is valid. Nothing needs
        // to be held in memory or granted permanently to open the local copy.
        new Thread(() -> {
            try {
                String path = importTree(resolver, tree, destination);
                main.post(() -> finish(path, null));
            } catch (IOException | RuntimeException error) {
                main.post(() -> finish(null, error));
            }
        }, "Mokuro folder import").start();
        return true;
    }

    private void finish(String path, Exception error) {
        MethodChannel.Result result = pendingResult;
        pendingResult = null;
        pendingDestination = null;
        if (error == null) {
            result.success(path);
        } else {
            result.error("folder_import_failed", error.getLocalizedMessage(), null);
        }
    }

    private static String importTree(ContentResolver resolver, Uri tree, File root) throws IOException {
        String treeId = DocumentsContract.getTreeDocumentId(tree);
        Uri document = DocumentsContract.buildDocumentUriUsingTree(tree, treeId);
        String name;
        try (Cursor cursor = resolver.query(document, new String[] {DISPLAY_NAME}, null, null, null)) {
            if (cursor == null || !cursor.moveToFirst()) {
                throw new IOException("Cannot open the selected folder");
            }
            name = cursor.getString(0);
        }

        String key = UUID.nameUUIDFromBytes(tree.toString().getBytes(StandardCharsets.UTF_8)).toString();
        File parent = new File(root, key);
        File target = childFile(parent, name);
        if (target.isDirectory()) {
            return target.getAbsolutePath();
        }
        if (!parent.mkdirs() && !parent.isDirectory()) {
            throw new IOException("Cannot create the Mokuro import directory");
        }
        File temporary = File.createTempFile(".import-", "", parent);
        if (!temporary.delete() || !temporary.mkdir()) {
            throw new IOException("Cannot create a temporary import directory");
        }
        try {
            copyChildren(resolver, tree, treeId, temporary, new byte[64 * 1024]);
            if (!temporary.renameTo(target)) {
                throw new IOException("Cannot finish importing the selected folder");
            }
            return target.getAbsolutePath();
        } finally {
            deleteTree(temporary);
        }
    }

    private static void copyChildren(ContentResolver resolver, Uri tree, String documentId,
                                     File directory, byte[] buffer) throws IOException {
        Uri children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, documentId);
        try (Cursor cursor = resolver.query(children, CHILD_COLUMNS, null, null, null)) {
            if (cursor == null) {
                throw new IOException("Cannot list the contents of the selected folder");
            }
            while (cursor.moveToNext()) {
                String id = cursor.getString(0);
                File target = childFile(directory, cursor.getString(1));
                if (DocumentsContract.Document.MIME_TYPE_DIR.equals(cursor.getString(2))) {
                    if (!target.mkdir()) {
                        throw new IOException("Cannot create " + target.getName());
                    }
                    copyChildren(resolver, tree, id, target, buffer);
                } else {
                    if (!target.createNewFile()) {
                        throw new IOException("Duplicate name in the selected folder: " + target.getName());
                    }
                    Uri source = DocumentsContract.buildDocumentUriUsingTree(tree, id);
                    try (InputStream input = resolver.openInputStream(source);
                         FileOutputStream output = new FileOutputStream(target)) {
                        if (input == null) {
                            throw new IOException("Cannot read " + target.getName());
                        }
                        int size;
                        while ((size = input.read(buffer)) != -1) {
                            output.write(buffer, 0, size);
                        }
                    }
                }
            }
        }
    }

    private static File childFile(File directory, String name) throws IOException {
        if (name == null || name.isEmpty() || name.equals(".") || name.equals("..")
                || name.indexOf('/') >= 0 || name.indexOf('\0') >= 0) {
            throw new IOException("The selected folder contains an invalid name");
        }
        return new File(directory, name);
    }

    private static void deleteTree(File file) {
        File[] children = file.listFiles();
        if (children != null) {
            for (File child : children) {
                deleteTree(child);
            }
        }
        file.delete();
    }
}
