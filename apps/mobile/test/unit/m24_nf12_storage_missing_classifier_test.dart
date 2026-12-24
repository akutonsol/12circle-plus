import 'dart:io' show SocketException;

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart'
    show SignedUrlFailure, StorageException;

// Mission 24 · M23-NF-12 (review R2-6) · the ONE definition of "that photo is
// not there" for a storage signature, used by the member's Progress screen,
// the coach's client page and the test fakes.
//
// What the storage client gives (storage_client-2.5.6):
// - a batch sign (`createSignedUrlsResult`) answers per path with a
//   `SignedUrlFailure`, which carries ONLY a message string (`error`); there
//   is no status code or error code per path. storage-api's only per-path
//   error is "Either the object does not exist or you do not have access to
//   it"; any other fault fails the whole request (a StorageException, or the
//   transport's own exception). So for a batch the message IS the signal: it
//   is matched exactly, in one place. If storage-api ever rewords it, every
//   missing photo reads as a failure until [storageObjectMissingError] is
//   edited (a limitation of the API, not solved here).
// - a single sign (`createSignedUrl`) throws a StorageException with the
//   structured `statusCode` / `error` of the answer's body: "404" /
//   "not_found" is an object that is not there.
//
// HOW TO SEE IT FAIL: without lib/core/data/storage_object_missing.dart this
// file does not compile (the definition did not exist; progress_screen.dart
// matched the substring "does not exist", coach_ecosystem_provider.dart its
// own list of codes).

void main() {
  group('batch sign: per path, by the exact server message', () {
    test("storage-api's text, verbatim", () {
      expect(storageObjectMissingError,
          'Either the object does not exist or you do not have access to it');
    });

    test('the missing answer is missing', () {
      expect(
          isMissingSignedUrl(const SignedUrlFailure(
              path: 'u/front.jpg', error: storageObjectMissingError)),
          isTrue);
    });

    test('any other per-path message is a failure, not a missing photo', () {
      for (final other in [
        'The object does not exist in this region', // contains the old marker
        'does not exist',
        'Unknown error', // the client's text for an entry with no error
        'refused',
        '',
        '$storageObjectMissingError.',
        storageObjectMissingError.toUpperCase(),
      ]) {
        expect(
            isMissingSignedUrl(
                SignedUrlFailure(path: 'u/front.jpg', error: other)),
            isFalse,
            reason: '"$other" is not the missing answer');
      }
    });
  });

  group('single sign: by status code / error code', () {
    test('404 or not_found is missing', () {
      expect(
          isMissingStorageObject(const StorageException('Object not found',
              statusCode: '404', error: 'not_found')),
          isTrue);
      expect(
          isMissingStorageObject(
              const StorageException('Object not found', statusCode: '404')),
          isTrue);
      expect(
          isMissingStorageObject(const StorageException('x',
              statusCode: '400', error: 'not_found')),
          isTrue);
    });

    test('anything else is a failure', () {
      for (final e in <Object>[
        const StorageException('jwt expired',
            statusCode: '400', error: 'InvalidJWT'),
        const StorageException('denied',
            statusCode: '403', error: 'Unauthorized'),
        const StorageException('boom', statusCode: '500', error: 'internal'),
        const StorageException('No signed URL returned by API'),
        http.ClientException(
            'Connection closed', Uri.parse('https://x.invalid')),
        const SocketException('Network is unreachable'),
        StateError('unexpected'),
        const FormatException('not json'),
      ]) {
        expect(isMissingStorageObject(e), isFalse, reason: '$e');
      }
    });
  });
}
