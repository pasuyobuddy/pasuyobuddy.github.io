package com.pasuyolabs.massage;

import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.media.AudioAttributes;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;

import android.graphics.Color;
import android.view.View;
import androidx.core.graphics.Insets;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowInsetsCompat;

import com.getcapacitor.BridgeActivity;

public class MainActivity extends BridgeActivity {
  public static final String ALERT_CHANNEL = "mira_alerts2";

  @Override
  public void onCreate(Bundle savedInstanceState) {
    registerPlugin(MiraAlertPlugin.class);
    super.onCreate(savedInstanceState);
    createAlertChannel(this);
    // Android 15+ draws apps edge to edge: keep the page below the status bar and above the gesture bar
    final View root = findViewById(android.R.id.content);
    root.setBackgroundColor(Color.parseColor("#0F5A45"));
    ViewCompat.setOnApplyWindowInsetsListener(root, (v, insets) -> {
      Insets bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.displayCutout());
      v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
      return WindowInsetsCompat.CONSUMED;
    });
  }

  /** The loud booking-alert channel: custom sound, alarm volume, long vibration, shown on the lock screen. */
  public static void createAlertChannel(android.content.Context ctx) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
    NotificationManager nm = (NotificationManager) ctx.getSystemService(NOTIFICATION_SERVICE);
    if (nm == null) return;
    Uri sound = Uri.parse("android.resource://" + ctx.getPackageName() + "/raw/mira_alert");
    AudioAttributes attrs = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ALARM)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .build();
    NotificationChannel ch = new NotificationChannel(ALERT_CHANNEL, "Booking alerts (loud)", NotificationManager.IMPORTANCE_HIGH);
    ch.setDescription("New bookings and accepted bookings. Plays a loud Mira Wellness sound.");
    ch.setSound(sound, attrs);
    ch.enableVibration(true);
    ch.setVibrationPattern(new long[] {0, 600, 250, 600, 250, 900});
    ch.enableLights(true);
    ch.setLockscreenVisibility(android.app.Notification.VISIBILITY_PUBLIC);
    ch.setBypassDnd(true);   // only works once the person allows "Do Not Disturb access"
    nm.createNotificationChannel(ch);
  }
}
