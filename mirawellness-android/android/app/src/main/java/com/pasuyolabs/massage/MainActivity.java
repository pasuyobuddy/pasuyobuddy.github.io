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
  public static final String ALERT_CHANNEL = "mira_alerts3";
  public static final String MSG_CHANNEL = "mira_messages1";
  public static final String GEN_CHANNEL = "mira_general1";

  @Override
  public void onCreate(Bundle savedInstanceState) {
    registerPlugin(MiraAlertPlugin.class);
    super.onCreate(savedInstanceState);
    createAlertChannel(this);
    MiraSounds.syncAsync(this);   // get the latest alert sounds from the website
    // Android 15+ draws apps edge to edge: keep the page below the status bar and above the gesture bar
    final View root = findViewById(android.R.id.content);
    root.setBackgroundColor(Color.parseColor("#0F5A45"));
    ViewCompat.setOnApplyWindowInsetsListener(root, (v, insets) -> {
      Insets bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.displayCutout());
      v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
      return WindowInsetsCompat.CONSUMED;
    });
  }

  /** Three channels, three different soft 10-second tunes: new bookings, chat messages, everything else. */
  public static void createAlertChannel(android.content.Context ctx) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return;
    NotificationManager nm = (NotificationManager) ctx.getSystemService(NOTIFICATION_SERVICE);
    if (nm == null) return;
    nm.deleteNotificationChannel("mira_alerts2");   // the old loud channel
    makeChannel(ctx, nm, GEN_CHANNEL, "Notifications", "Reminders, refunds, wallet and other updates.", "mira_general");
    if (MiraSounds.version(ctx) > 0) return;        // sounds from the website are ready: built-in booking/message channels not needed
    makeChannel(ctx, nm, ALERT_CHANNEL, "Booking alerts", "New bookings and accepted bookings. Plays the Mira Jingle (10 seconds).", "mira_jingle");
    makeChannel(ctx, nm, MSG_CHANNEL, "Messages", "Chat messages from your therapist or customer.", "mira_message");
  }

  private static void makeChannel(android.content.Context ctx, NotificationManager nm, String id, String name, String desc, String rawName) {
    Uri sound = Uri.parse("android.resource://" + ctx.getPackageName() + "/raw/" + rawName);
    AudioAttributes attrs = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_NOTIFICATION)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .build();
    NotificationChannel ch = new NotificationChannel(id, name, NotificationManager.IMPORTANCE_HIGH);
    ch.setDescription(desc);
    ch.setSound(sound, attrs);
    ch.enableVibration(true);
    ch.setVibrationPattern(new long[] {0, 300, 150, 300});
    ch.enableLights(true);
    ch.setLockscreenVisibility(android.app.Notification.VISIBILITY_PUBLIC);
    nm.createNotificationChannel(ch);
  }
}
