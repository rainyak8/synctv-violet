import 'dart:async';

import 'package:synctv_app/core/network/request_failure.dart';
import 'package:synctv_app/l10n/l10n.dart';

// Do not display a server message, path, room identifier or exception text.
String roomEntryError(AppLocalizations l10n, Object error) => switch (error) {
  HttpStatusFailure(statusCode: 401) => l10n.loginExpired,
  HttpStatusFailure(statusCode: 404) => l10n.roomNotFound,
  HttpStatusFailure(statusCode: 408) ||
  TimeoutException() => l10n.requestTimeout,
  _ when isConnectionFailure(error) => l10n.roomDiscoveryHelp,
  _ => l10n.roomUnavailable,
};

bool canRetryRoomLookup(Object error) =>
    isConnectionFailure(error) ||
    error is HttpStatusFailure &&
        (error.statusCode == 408 ||
            error.statusCode == 429 ||
            error.statusCode >= 500 && error.statusCode < 600);
