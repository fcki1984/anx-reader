import 'dart:async';
import 'dart:io';
import 'package:anx_reader/l10n/generated/L10n.dart';

/// Store only a category. Provider errors can contain keys or book text.
enum AiFailure implements Exception {
  authentication,
  rateLimit,
  network,
  timeout,
  rejected,
  interrupted,
  other,
  stopped;

  static AiFailure classify(Object error) {
    if (error is AiFailure) return error;
    if (error is TimeoutException) return timeout;
    if (error is SocketException || error is HandshakeException) return network;
    final message = error.toString().toLowerCase();
    if (RegExp(
            r'\b401\b|unauthori[sz]ed|invalid[ _]api[ _]key|authentication failed')
        .hasMatch(message)) return authentication;
    if (RegExp(r'\b429\b|rate[ _]limit').hasMatch(message)) return rateLimit;
    if (RegExp(r'timeout|timed out|\b(408|504)\b').hasMatch(message))
      return timeout;
    if (RegExp(r'\b4\d\d\b|forbidden|permission denied|access denied')
        .hasMatch(message)) return rejected;
    if (RegExp(r'network|socket|connection|failed host lookup|clientexception')
        .hasMatch(message)) return network;
    if (RegExp(
            r'ended before completion|incomplete response|response\.(incomplete|cancelled)|no output|empty response')
        .hasMatch(message)) return interrupted;
    return other;
  }

  String label(L10n l) => switch (this) {
        authentication => l.aiFailureAuth,
        rateLimit => l.aiFailureLimit,
        network => l.aiFailureNetwork,
        timeout => l.aiFailureTimeout,
        rejected => l.aiFailureRejected,
        interrupted => l.aiFailureInterrupted,
        other => l.aiFailureOther,
        stopped => l.aiReplyStopped,
      };
}
