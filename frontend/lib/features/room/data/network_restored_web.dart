import 'package:web/web.dart' as web;

Stream<void> get networkRestored =>
    web.EventStreamProviders.onlineEvent.forTarget(web.window);
