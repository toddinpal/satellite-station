import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('satellite_station/announcements');

Future<void> announcePass(String message) async {
  try {
    await _channel.invokeMethod<void>('speak', message);
  } on MissingPluginException {
    if (Platform.isLinux) {
      try {
        await Process.run('spd-say', ['--', message]);
      } on ProcessException {
        // Speech Dispatcher is optional on Linux.
      }
    }
  } on PlatformException {
    // An unavailable voice must not interrupt tracking.
  }
}
