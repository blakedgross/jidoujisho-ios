package app.arianneorpilla.yuuna;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.util.Log;

import io.flutter.plugin.common.MethodChannel;

/** Protects a Dart-owned transfer; the service is never restarted without its Dart owner. */
public final class MokuroDownloadService extends Service {
    private static final String CHANNEL_ID = "mokuro_downloads";
    private static final int NOTIFICATION_ID = 0x4d4b;
    private static final String REQUEST_ID = "request_id";
    private static final long NOTIFICATION_INTERVAL_MS = 500;

    // Flutter channel handlers and service callbacks run on the application main thread.
    private static int nextId;
    private static Download active;

    private static final class Download {
        final int serviceRequestId = ++nextId;
        final long id;
        final MethodChannel channel;
        final String title;
        MethodChannel.Result startResult;
        MokuroDownloadService service;
        Double fraction;
        String detail = "Preparing download…";

        Download(MethodChannel channel, long id, String title, MethodChannel.Result result) {
            this.id = id;
            this.channel = channel;
            this.title = title;
            startResult = result;
        }

        void completeStart(boolean acquired) {
            MethodChannel.Result result = startResult;
            startResult = null;
            result.success(acquired);
        }
    }

    static void start(Context context, MethodChannel channel, long id, String title, MethodChannel.Result result) {
        if (active != null) {
            result.success(false);
            return;
        }
        Download download = new Download(channel, id, title, result);
        active = download;
        Intent intent = new Intent(context, MokuroDownloadService.class).putExtra(REQUEST_ID, download.serviceRequestId);
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                context.startForegroundService(intent);
            } else {
                context.startService(intent);
            }
        } catch (RuntimeException error) {
            Log.w(CHANNEL_ID, "Could not start the download service", error);
            end(download, false);
        }
    }

    static void progress(MethodChannel channel, long id, Double fraction, String detail) {
        Download download = active;
        if (download != null && download.channel == channel && download.id == id && download.service != null) {
            download.fraction = fraction;
            download.detail = detail;
            download.service.scheduleNotification();
        }
    }

    static void finish(MethodChannel channel, long id) {
        Download download = active;
        if (download != null && download.channel == channel && download.id == id) {
            end(download, false);
        }
    }

    static void detach(MethodChannel channel) {
        Download download = active;
        if (download != null && download.channel == channel) {
            end(download, false);
        }
    }

    private static void end(Download download, boolean expired) {
        active = null;
        if (download.service != null) {
            download.service.stopDownload();
        }
        if (download.startResult != null) {
            download.completeStart(false);
        } else if (expired) {
            download.channel.invokeMethod("expired", download.id);
        }
    }

    private final Handler main = new Handler(Looper.getMainLooper());
    private NotificationManager notifications;
    private Notification.Builder notification;
    private PowerManager.WakeLock wakeLock;
    private boolean notificationScheduled;
    private final Runnable updateNotification = () -> {
        notificationScheduled = false;
        Download download = active;
        if (download != null && download.service == this) {
            notifications.notify(NOTIFICATION_ID, buildNotification(download));
        }
    };

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        Download download = active;
        if (download == null) {
            stopSelf(startId);
        } else if (intent != null && intent.getIntExtra(REQUEST_ID, 0) == download.serviceRequestId
                && download.service == null) {
            download.service = this;
            try {
                prepareNotification(download.title);
                Notification initial = buildNotification(download);
                if (Build.VERSION.SDK_INT >= 29) {
                    startForeground(NOTIFICATION_ID, initial, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC);
                } else {
                    startForeground(NOTIFICATION_ID, initial);
                }
                PowerManager power = getSystemService(PowerManager.class);
                wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, getPackageName() + ":mokuro-download");
                wakeLock.acquire();
            } catch (RuntimeException error) {
                Log.w(CHANNEL_ID, "Could not protect the download", error);
                end(download, false);
                return START_NOT_STICKY;
            }
            download.completeStart(true);
        }
        return START_NOT_STICKY;
    }

    private void prepareNotification(String title) {
        notifications = getSystemService(NotificationManager.class);
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(new NotificationChannel(
                    CHANNEL_ID, "Mokuro downloads", NotificationManager.IMPORTANCE_LOW));
            notification = new Notification.Builder(this, CHANNEL_ID);
        } else {
            notification = new Notification.Builder(this).setPriority(Notification.PRIORITY_LOW);
        }
        Intent launch = getPackageManager().getLaunchIntentForPackage(getPackageName());
        if (launch != null) {
            notification.setContentIntent(PendingIntent.getActivity(this, 0, launch, PendingIntent.FLAG_IMMUTABLE));
        }
        notification.setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle(title)
                .setCategory(Notification.CATEGORY_PROGRESS)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setOngoing(true);
        if (Build.VERSION.SDK_INT >= 31) {
            notification.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
    }

    private Notification buildNotification(Download download) {
        Double fraction = download.fraction;
        boolean indeterminate = fraction == null || !Double.isFinite(fraction);
        int percent = indeterminate ? 0 : (int) Math.round(Math.max(0, Math.min(1, fraction)) * 100);
        return notification.setContentText(download.detail)
                .setProgress(100, percent, indeterminate)
                .build();
    }

    private void scheduleNotification() {
        if (!notificationScheduled) {
            notificationScheduled = true;
            main.postDelayed(updateNotification, NOTIFICATION_INTERVAL_MS);
        }
    }

    // Android 15+ calls this when the dataSync foreground time budget is exhausted.
    public void onTimeout(int startId, int foregroundServiceType) {
        Download download = active;
        if (download != null && download.service == this) {
            end(download, true);
        } else {
            stopDownload();
        }
    }

    private void stopDownload() {
        clearResources();
        stopSelf();
    }

    private void clearResources() {
        main.removeCallbacks(updateNotification);
        notificationScheduled = false;
        if (wakeLock != null && wakeLock.isHeld()) {
            wakeLock.release();
        }
        wakeLock = null;
        stopForeground(STOP_FOREGROUND_REMOVE);
    }

    @Override
    public void onDestroy() {
        Download download = active;
        if (download != null && download.service == this) {
            active = null;
            if (download.startResult != null) {
                download.completeStart(false);
            } else {
                download.channel.invokeMethod("expired", download.id);
            }
        }
        clearResources();
        super.onDestroy();
    }
}
