import 'dart:js_interop';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

http.Client createPosterClient() => _PosterClient();

/// One request per client. BrowserClient does not expose Fetch's cache mode.
class _PosterClient extends http.BaseClient {
  final _abort = web.AbortController();

  @override
  void close() => _abort.abort();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await web.window
        .fetch(
          request.url.toString().toJS,
          web.RequestInit(
            headers: request.headers.jsify()! as web.HeadersInit,
            cache: 'no-store',
            credentials: 'omit',
            redirect: 'error',
            referrerPolicy: 'no-referrer',
            signal: _abort.signal,
          ),
        )
        .toDart;
    Stream<List<int>> chunks() async* {
      final reader =
          response.body?.getReader() as web.ReadableStreamDefaultReader?;
      if (reader == null) return;
      while (true) {
        final chunk = await reader.read().toDart;
        if (chunk.done) return;
        yield (chunk.value! as JSUint8Array).toDart;
      }
    }

    return http.StreamedResponse(
      chunks(),
      response.status,
      contentLength: int.tryParse(response.headers.get('content-length') ?? ''),
      headers: {
        for (final name in const [
          'content-type',
          'x-violet-frame',
          'x-violet-title',
          'retry-after',
        ])
          name: ?response.headers.get(name),
      },
    );
  }
}
