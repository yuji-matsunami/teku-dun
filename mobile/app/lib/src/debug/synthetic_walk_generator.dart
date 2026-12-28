import '../data/local/event_queue_repository.dart';

/// What [SyntheticWalkGenerator.enqueueWalk] put into the queue.
class SyntheticWalk {
  const SyntheticWalk({
    required this.sessionId,
    required this.locationCount,
    required this.stepsCount,
  });

  /// The id of the walking session, which is also the id of its session row.
  final String sessionId;

  /// How many location events were queued for the session.
  final int locationCount;

  /// How many steps events were queued for the session.
  final int stepsCount;
}

/// Queues a short, made-up walk, so that queueing and resending can be tried
/// on a device before any real sensor collection exists.
///
/// The walk lasts three minutes and has just ended: the session starts three
/// minutes before now, each of the three minutes after that has its own steps
/// event, and a location is recorded every thirty seconds. The events are made
/// to pass the checks the walk API applies to them (see
/// `api/internal/walk/service.go`):
///
/// - No time is later than now. The API refuses a time more than five minutes
///   ahead of its own clock, so this leaves room for a device clock that runs
///   a little fast.
/// - No location or steps interval is earlier than the session start, and each
///   steps interval starts a whole number of minutes after it.
/// - Each steps interval is one minute long, and no two start at the same
///   time.
class SyntheticWalkGenerator {
  /// Creates a generator that queues events in [_queue].
  ///
  /// [now] can be replaced so that tests get a fixed walk.
  SyntheticWalkGenerator(this._queue, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final EventQueueRepository _queue;
  final DateTime Function() _now;

  /// The steps of each minute of the walk, in order.
  static const _stepsPerMinute = [104, 112, 108];

  /// Latitude and longitude of the walker, in order, spread evenly over the
  /// walk: a short way north-east from Tokyo Station, at about walking pace.
  static const _route = [
    (35.6813, 139.7671),
    (35.6816, 139.7673),
    (35.6819, 139.7675),
    (35.6822, 139.7677),
    (35.6825, 139.7679),
    (35.6828, 139.7681),
  ];

  static const _accuracyM = 5.0;

  /// Queues a session that started three minutes ago, with its locations and
  /// steps, and returns what was queued.
  ///
  /// Each call is a new session, so calling it again adds another walk.
  Future<SyntheticWalk> enqueueWalk() async {
    final duration = Duration(minutes: _stepsPerMinute.length);
    final end = _now().toUtc();
    final start = end.subtract(duration);

    final sessionId = await _queue.enqueueSession(start);

    final locationGap = duration ~/ _route.length;
    for (final (index, (latitude, longitude)) in _route.indexed) {
      await _queue.enqueueLocation(
        sessionId: sessionId,
        recordedAt: start.add(locationGap * (index + 1)),
        latitude: latitude,
        longitude: longitude,
        accuracyM: _accuracyM,
      );
    }

    for (final (minute, steps) in _stepsPerMinute.indexed) {
      await _queue.upsertSteps(
        sessionId: sessionId,
        start: start.add(Duration(minutes: minute)),
        end: start.add(Duration(minutes: minute + 1)),
        steps: steps,
      );
    }

    return SyntheticWalk(
      sessionId: sessionId,
      locationCount: _route.length,
      stepsCount: _stepsPerMinute.length,
    );
  }
}
