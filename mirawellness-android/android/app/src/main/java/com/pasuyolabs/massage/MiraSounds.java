package com.pasuyolabs.massage;

import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.content.SharedPreferences;
import android.media.AudioAttributes;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;

/**
 * Changeable alert sounds.
 * The app reads https://pasuyobuddy.com/mirawellness/sounds.json, downloads the 3 sound files named there,
 * saves them in the phone's Notifications sounds and makes 3 notification channels for that version:
 * mira_booking_v{N}, mira_message_v{N}, mira_general_v{N}.
 * To change a sound: upload a new MP3 to the website and raise "version" in sounds.json. No new app needed.
 * If anything fails, the built-in sounds (res/raw) keep working.
 */
public class MiraSounds {
  static final String BASE = "https://pasuyobuddy.com/mirawellness/";
  static final String[] KINDS = {"booking", "message", "general"};
  static final String[] NAMES = {"Booking alerts", "Messages", "Other notifications"};
  static final String[] DESCS = {
      "New bookings and accepted bookings.",
      "Chat messages from your therapist or customer.",
      "Reminders, refunds, wallet and other updates."};
  static final int MAX_BYTES = 2 * 1024 * 1024;

  static SharedPreferences prefs(Context c) { return c.getSharedPreferences("mira_sounds", Context.MODE_PRIVATE); }

  /** The sound version this phone has ready (0 = built-in sounds only). */
  public static int version(Context c) {
    if (Build.VERSION.SDK_INT < 29) return 0;
    return prefs(c).getInt("version", 0);
  }

  /** Channel to use for "booking", "message" or "general". */
  public static String channel(Context c, String kind) {
    int v = version(c);
    if (v > 0) return "mira_" + kind + "_v" + v;
    if ("message".equals(kind)) return MainActivity.MSG_CHANNEL;
    if ("general".equals(kind)) return MainActivity.GEN_CHANNEL;
    return MainActivity.ALERT_CHANNEL;
  }

  public static void syncAsync(final Context c) {
    new Thread(() -> { try { sync(c); } catch (Exception ignored) {} }).start();
  }

  /** Downloads a new sound version if the website has one. Returns the version ready on this phone. */
  public static int sync(Context ctx) throws Exception { return sync(ctx, null); }

  /**
   * given = the admin's choice from the website (Admin > Settings > Notification sounds), passed in by the page.
   * With no choice given the phone reads sounds.json instead (only while it has never taken the admin's choice).
   */
  public static synchronized int sync(Context ctx, JSONObject given) throws Exception {
    Context c = ctx.getApplicationContext();
    if (Build.VERSION.SDK_INT < 29) return 0;   // Android 9 and older: built-in sounds
    JSONObject cfg = given;
    if (cfg == null) {
      if ("db".equals(prefs(c).getString("src", ""))) return version(c);   // the admin's choice is already in use: do not go back to the old file
      cfg = new JSONObject(new String(get(BASE + "sounds.json?t=" + System.currentTimeMillis(), 64 * 1024), "UTF-8"));
    }
    String src = given != null ? "db" : "file";
    int v = cfg.optInt("version", 0);
    int have = prefs(c).getInt("version", 0);
    if (v <= 0 || (v == have && src.equals(prefs(c).getString("src", "file")))) return version(c);

    // 1) download all three first, so a half-finished change is never used
    byte[][] data = new byte[KINDS.length][];
    String[] files = new String[KINDS.length];
    for (int i = 0; i < KINDS.length; i++) {
      String f = cfg.optString(KINDS[i], "");
      if (!f.matches("[A-Za-z0-9._-]+\\.(mp3|ogg)")) throw new Exception("bad file name");
      files[i] = f;
      data[i] = get(BASE + f + "?v=" + v, MAX_BYTES);
    }
    // 2) save them in the phone's Notifications sounds and make the channels
    ContentResolver cr = c.getContentResolver();
    NotificationManager nm = (NotificationManager) c.getSystemService(Context.NOTIFICATION_SERVICE);
    if (nm == null) return version(c);
    AudioAttributes attrs = new AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_NOTIFICATION)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .build();
    StringBuilder saved = new StringBuilder();
    for (int i = 0; i < KINDS.length; i++) {
      boolean ogg = files[i].endsWith(".ogg");
      ContentValues cv = new ContentValues();
      cv.put(MediaStore.Audio.Media.DISPLAY_NAME, "Mira " + KINDS[i] + " v" + v + (ogg ? ".ogg" : ".mp3"));
      cv.put(MediaStore.Audio.Media.MIME_TYPE, ogg ? "audio/ogg" : "audio/mpeg");
      cv.put(MediaStore.Audio.Media.RELATIVE_PATH, Environment.DIRECTORY_NOTIFICATIONS + "/Mira Wellness");
      cv.put(MediaStore.Audio.Media.IS_NOTIFICATION, 1);
      cv.put(MediaStore.Audio.Media.IS_PENDING, 1);
      Uri item = cr.insert(MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), cv);
      if (item == null) throw new Exception("could not save sound");
      try (OutputStream os = cr.openOutputStream(item)) { os.write(data[i]); }
      ContentValues done = new ContentValues();
      done.put(MediaStore.Audio.Media.IS_PENDING, 0);
      cr.update(item, done, null, null);
      saved.append(item.toString()).append('\n');

      NotificationChannel ch = new NotificationChannel("mira_" + KINDS[i] + "_v" + v, NAMES[i], NotificationManager.IMPORTANCE_HIGH);
      ch.setDescription(DESCS[i]);
      ch.setSound(item, attrs);
      ch.enableVibration(true);
      ch.setVibrationPattern(new long[] {0, 300, 150, 300});
      ch.enableLights(true);
      ch.setLockscreenVisibility(android.app.Notification.VISIBILITY_PUBLIC);
      nm.createNotificationChannel(ch);
    }
    // 3) remove the previous version's channels and sound files
    if (have > 0) for (String k : KINDS) nm.deleteNotificationChannel("mira_" + k + "_v" + have);
    String old = prefs(c).getString("files", "");
    for (String u : old.split("\n")) {
      if (u.isEmpty()) continue;
      try { cr.delete(Uri.parse(u), null, null); } catch (Exception ignored) {}
    }
    nm.deleteNotificationChannel(MainActivity.ALERT_CHANNEL);   // built-in ones are not needed any more
    nm.deleteNotificationChannel(MainActivity.MSG_CHANNEL);
    prefs(c).edit().putInt("version", v).putString("src", src).putString("files", saved.toString()).apply();
    return v;
  }

  static byte[] get(String url, int max) throws Exception {
    HttpURLConnection h = (HttpURLConnection) new URL(url).openConnection();
    h.setConnectTimeout(15000);
    h.setReadTimeout(20000);
    h.setUseCaches(false);
    try {
      if (h.getResponseCode() != 200) throw new Exception("HTTP " + h.getResponseCode());
      try (InputStream in = h.getInputStream()) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buf = new byte[16384];
        int n;
        while ((n = in.read(buf)) > 0) {
          out.write(buf, 0, n);
          if (out.size() > max) throw new Exception("file too big");
        }
        if (out.size() == 0) throw new Exception("empty file");
        return out.toByteArray();
      }
    } finally { h.disconnect(); }
  }
}
