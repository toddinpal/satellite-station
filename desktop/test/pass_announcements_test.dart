import 'package:flutter_test/flutter_test.dart';
import 'package:satellite_station/pass_announcements.dart';

void main() {
  final aos = DateTime.utc(2026, 12, 16, 16, 20);
  final los = aos.add(const Duration(minutes: 7));
  final pass = (id: 25544, name: 'ISS', aos: aos, los: los);

  test('announces the configured lead and LOS without announcing AOS', () {
    final schedule = PassAnnouncementSchedule();
    const rule = PassAnnouncementRule(leadMinutes: 10, aos: false);
    expect(
      schedule.due(aos.subtract(const Duration(minutes: 11)), pass, rule),
      isEmpty,
    );
    final warning = aos.subtract(const Duration(minutes: 10));
    expect(schedule.due(warning, pass, rule), [
      'ISS. Acquisition of signal in 10 minutes.',
    ]);
    expect(
      schedule.due(warning.add(const Duration(seconds: 2)), pass, rule),
      isEmpty,
    );
    expect(schedule.due(aos, pass, rule), isEmpty);
    expect(schedule.due(los, pass, rule), ['ISS. Loss of signal.']);
  });

  test('live boundaries take precedence and deduplicate predictions', () {
    final schedule = PassAnnouncementSchedule();
    const rule = PassAnnouncementRule();
    expect(schedule.due(aos, pass, rule, liveBoundaries: true), isEmpty);
    expect(
      schedule.message(pass.id, pass.name, PassAnnouncement.aos, aos),
      'ISS. Acquisition of signal.',
    );
    final refreshedAos = aos.add(const Duration(seconds: 30));
    expect(
      schedule.message(pass.id, pass.name, PassAnnouncement.aos, refreshedAos),
      isNull,
    );
    expect(
      schedule.due(los.add(const Duration(seconds: 15)), pass, rule),
      isEmpty,
    );
  });

  test('saved all-off rules remain distinct from the live defaults', () {
    const rule = PassAnnouncementRule(aos: false, los: false);
    expect(PassAnnouncementRule.decode(rule.encode())?.enabled, isFalse);
    expect(PassAnnouncementRule.decode('[121, true, false]'), isNull);
    expect(PassAnnouncementRule.decode('invalid'), isNull);
  });
}
