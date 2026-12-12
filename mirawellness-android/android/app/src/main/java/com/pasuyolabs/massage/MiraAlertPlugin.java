package com.pasuyolabs.massage;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;

import androidx.core.app.NotificationCompat;
import androidx.core.app.NotificationManagerCompat;

import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

/** Lets the web app read and open the Android settings that decide whether a booking alert can wake the phone. */
@CapacitorPlugin(name = "MiraAlert")
public class MiraAlertPlugin extends Plugin {

  private void open(PluginCall call, Intent i) {
    try {
      i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
      getContext().startActivity(i);
      call.resolve();
    } catch (Exception e) {
      try {
        Intent f = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + getContext().getPackageName()));
        f.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        getContext().startActivity(f);
        call.resolve();
      } catch (Exception e2) { call.reject("Could not open settings"); }
    }
  }

  @PluginMethod
  public void status(PluginCall call) {
    Context c = getContext();
    JSObject o = new JSObject();
    o.put("notifications", NotificationManagerCompat.from(c).areNotificationsEnabled());
    PowerManager pm = (PowerManager) c.getSystemService(Context.POWER_SERVICE);
    o.put("battery", pm != null && pm.isIgnoringBatteryOptimizations(c.getPackageName()));
    NotificationManager nm = (NotificationManager) c.getSystemService(Context.NOTIFICATION_SERVICE);
    o.put("dnd", nm != null && nm.isNotificationPolicyAccessGranted());
    boolean channelOk = true;
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && nm != null) {
      android.app.NotificationChannel ch = nm.getNotificationChannel(MiraSounds.channel(c, "booking"));
      channelOk = ch != null && ch.getImportance() >= NotificationManager.IMPORTANCE_HIGH;
    }
    o.put("channel", channelOk);
    boolean fs = true;
    o.put("fullScreen", fs);
    o.put("sdk", Build.VERSION.SDK_INT);
    call.resolve(o);
  }

  @PluginMethod
  public void openBattery(PluginCall call) {
    open(call, new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS));
  }

  @PluginMethod
  public void openAppSettings(PluginCall call) {
    open(call, new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + getContext().getPackageName())));
  }

  @PluginMethod
  public void openNotificationSettings(PluginCall call) {
    Intent i = new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, getContext().getPackageName());
    open(call, i);
  }

  @PluginMethod
  public void openChannelSettings(PluginCall call) {
    Intent i = new Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
        .putExtra(Settings.EXTRA_APP_PACKAGE, getContext().getPackageName())
        .putExtra(Settings.EXTRA_CHANNEL_ID, MiraSounds.channel(getContext(), "booking"));
    open(call, i);
  }

  @PluginMethod
  public void openDnd(PluginCall call) {
    open(call, new Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS));
  }

  @PluginMethod
  public void openFullScreen(PluginCall call) {
    if (Build.VERSION.SDK_INT >= 34) {
      open(call, new Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:" + getContext().getPackageName())));
    } else { call.resolve(); }
  }

  /** Downloads new alert sounds from the website if there are any; returns the sound version ready on this phone. */
  @PluginMethod
  public void syncSounds(final PluginCall call) {
    final Context c = getContext();
    new Thread(() -> {
      int v;
      try {
        org.json.JSONObject given = null;
        if (call.hasOption("version")) {            // the admin's choice, sent by the page
          given = new org.json.JSONObject();
          given.put("version", call.getInt("version", 0));
          String[] kinds = {"booking", "message", "general"};
          for (String k : kinds) given.put(k, call.getString(k, ""));
        }
        v = MiraSounds.sync(c, given);
      } catch (Exception e) { v = MiraSounds.version(c); }
      JSObject o = new JSObject();
      o.put("version", v);
      call.resolve(o);
    }).start();
  }

  /** Rings the real alert right now so the person can check the sound and volume. */
  @PluginMethod
  public void testAlert(PluginCall call) {
    Context c = getContext();
    MainActivity.createAlertChannel(c);
    NotificationCompat.Builder b = new NotificationCompat.Builder(c, MiraSounds.channel(c, "booking"))
        .setSmallIcon(c.getApplicationInfo().icon)
        .setContentTitle("Mira Wellness test alert")
        .setContentText("If you can hear this, new bookings will ring like this.")
        .setPriority(NotificationCompat.PRIORITY_HIGH)
        .setCategory(NotificationCompat.CATEGORY_MESSAGE)
        .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        .setAutoCancel(true);
    try { NotificationManagerCompat.from(c).notify(9001, b.build()); call.resolve(); }
    catch (SecurityException e) { call.reject("Notifications are not allowed"); }
  }
}
