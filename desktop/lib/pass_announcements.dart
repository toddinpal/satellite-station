import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';

const _channel = MethodChannel('satellite_station/announcements');
const announcementPreferencePrefix = 'passAnnouncements.';

enum PassAnnouncement { approaching, aos, los }

class PassAnnouncementRule {
  const PassAnnouncementRule({
    this.leadMinutes = 0,
    this.aos = true,
    this.los = true,
  });

  final int leadMinutes;
  final bool aos;
  final bool los;

  bool get enabled => leadMinutes > 0 || aos || los;

  String encode() => jsonEncode([leadMinutes, aos, los]);

  static PassAnnouncementRule? decode(String? value) {
    if (value == null) return null;
    try {
      return switch (jsonDecode(value)) {
        [final int lead, final bool aos, final bool los]
            when lead >= 0 && lead <= 120 =>
          PassAnnouncementRule(leadMinutes: lead, aos: aos, los: los),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }
}

typedef AnnouncementPass = ({
  int id,
  String name,
  DateTime? aos,
  DateTime? los,
});

class PassAnnouncementSchedule {
  static const _refreshTolerance = Duration(minutes: 3);
  static const _schedulingTolerance = Duration(seconds: 6);
  final _lastSpoken = <(int, PassAnnouncement), DateTime>{};

  String? message(
    int id,
    String name,
    PassAnnouncement event,
    DateTime passTime, {
    int leadMinutes = 0,
  }) {
    final key = (id, event);
    final previous = _lastSpoken[key];
    if (previous != null &&
        passTime.difference(previous).abs() < _refreshTolerance) {
      return null;
    }
    _lastSpoken[key] = passTime;
    return switch (event) {
      PassAnnouncement.approaching =>
        '$name. Acquisition of signal in $leadMinutes ${leadMinutes == 1 ? 'minute' : 'minutes'}.',
      PassAnnouncement.aos => '$name. Acquisition of signal.',
      PassAnnouncement.los => '$name. Loss of signal.',
    };
  }

  Iterable<String> due(
    DateTime now,
    AnnouncementPass pass,
    PassAnnouncementRule rule, {
    bool liveBoundaries = false,
  }) sync* {
    bool dueAt(DateTime time) =>
        !now.isBefore(time) && now.difference(time) <= _schedulingTolerance;

    if (pass.aos case final aos?) {
      if (rule.leadMinutes > 0 &&
          dueAt(aos.subtract(Duration(minutes: rule.leadMinutes)))) {
        if (message(
              pass.id,
              pass.name,
              PassAnnouncement.approaching,
              aos,
              leadMinutes: rule.leadMinutes,
            )
            case final text?) {
          yield text;
        }
      }
      if (!liveBoundaries && rule.aos && dueAt(aos)) {
        if (message(pass.id, pass.name, PassAnnouncement.aos, aos)
            case final text?) {
          yield text;
        }
      }
    }
    if (pass.los case final los?
        when !liveBoundaries && rule.los && dueAt(los)) {
      if (message(pass.id, pass.name, PassAnnouncement.los, los)
          case final text?) {
        yield text;
      }
    }
  }
}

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
