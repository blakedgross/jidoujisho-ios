package app.arianneorpilla.yuuna;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Build;

import androidx.annotation.NonNull;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

final class MokuroDownloadPlugin implements FlutterPlugin, ActivityAware {
    private static final String CHANNEL = "app.arianneorpilla.yuuna/mokuro_download_background";
    private static final String NOTIFICATION_ASKED = "notification_permission_asked";
    private static final int NOTIFICATION_PERMISSION_REQUEST = 0x4d4e;

    private Context context;
    private MethodChannel channel;
    private Activity activity;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this::onMethodCall);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        MokuroDownloadService.detach(channel);
        channel.setMethodCallHandler(null);
        channel = null;
        context = null;
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        activity = binding.getActivity();
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        onAttachedToActivity(binding);
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        activity = null;
    }

    @Override
    public void onDetachedFromActivity() {
        activity = null;
    }

    private void onMethodCall(MethodCall call, MethodChannel.Result result) {
        Number id = call.argument("id");
        switch (call.method) {
            case "start":
                if (id == null) {
                    result.success(false);
                    break;
                }
                MokuroDownloadService.start(context, channel, id.longValue(), call.argument("title"), result);
                requestNotificationPermission();
                break;
            case "progress":
                if (id != null) {
                    MokuroDownloadService.progress(channel, id.longValue(), call.argument("fraction"), call.argument("detail"));
                }
                result.success(null);
                break;
            case "finish":
                // Completion or failure is shown in Dart; neither leaves an ongoing notification.
                if (id != null) {
                    MokuroDownloadService.finish(channel, id.longValue());
                }
                result.success(null);
                break;
            default:
                result.notImplemented();
        }
    }

    private void requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < 33 || activity == null || activity.isFinishing()
                || activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            return;
        }
        SharedPreferences preferences = context.getSharedPreferences(CHANNEL, Context.MODE_PRIVATE);
        if (!preferences.getBoolean(NOTIFICATION_ASKED, false)) {
            activity.requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, NOTIFICATION_PERMISSION_REQUEST);
            preferences.edit().putBoolean(NOTIFICATION_ASKED, true).apply();
        }
    }
}
