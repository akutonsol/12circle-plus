import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:http/http.dart' as http;

import 'landed_screens.dart';

// Mission 27 · D-02 (batch B3): a [LandedServer] that signs Progress photos
// as the storage API does — ONE POST to `object/sign/progress-photos` naming
// many paths, answered with one entry per path: signed when the object is in
// [objects], else "does not exist" ([storageObjectMissingError]).
// [CoachToolsServer] answers every sign with a single object.

class ProgressLandedServer extends LandedServer {
  /// Storage objects of `progress-photos` that exist, by path.
  final objects = <String>{};

  @override
  void reset() {
    super.reset();
    objects.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    final u = request.url;
    if (request.method != 'POST' ||
        !u.path.endsWith('/object/sign/progress-photos') ||
        request is! http.Request) {
      return answer;
    }
    final paths = (jsonDecode(request.body) as Map)['paths'] as List;
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode([
          for (final p in paths.cast<String>())
            objects.contains(p)
                ? {
                    'path': p,
                    'signedURL': '/object/sign/progress-photos/$p?token=t',
                    'error': null,
                  }
                : {
                    'path': p,
                    'signedURL': null,
                    'error': storageObjectMissingError,
                  },
        ]))),
        200,
        request: request,
        headers: {'content-type': 'application/json'});
  }
}
