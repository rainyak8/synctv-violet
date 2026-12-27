import 'dart:async';

import 'package:http/http.dart' as http;

/// A response status without transport details, paths or response bodies.
abstract interface class HttpStatusFailure implements Exception {
  int get statusCode;
}

bool isConnectionFailure(Object error) =>
    error is TimeoutException || error is http.ClientException;
