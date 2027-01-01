import 'package:connectivity_plus/connectivity_plus.dart'
    show ConnectivityResult;

/// Tells when the device has come online, so that queued events can be sent
/// without waiting for the next periodic try.
///
/// It is only a hint: being online does not mean the server can be reached,
/// so a send that follows still has to cope with failing.
abstract interface class NetworkSignal {
  /// Emits each time the device goes from offline to online.
  Stream<void> get onOnline;
}

/// A [NetworkSignal] built from connectivity_plus's change events.
class ConnectivityNetworkSignal implements NetworkSignal {
  /// Creates a signal from [_changes], normally
  /// `Connectivity().onConnectivityChanged`.
  ///
  /// The device counts as online when the latest result lists anything other
  /// than [ConnectivityResult.none]. Nothing is known before the first result,
  /// so a first result that is already online is a signal too.
  ConnectivityNetworkSignal(this._changes);

  final Stream<List<ConnectivityResult>> _changes;

  @override
  Stream<void> get onOnline {
    // distinct() keeps only the changes between offline and online; a switch
    // from Wi-Fi to mobile data stays online and is not a signal.
    return _changes
        .map((results) => results.any((r) => r != ConnectivityResult.none))
        .distinct()
        .where((online) => online);
  }
}
