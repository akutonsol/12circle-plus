import 'package:supabase_flutter/supabase_flutter.dart'
    show SignedUrlFailure, StorageException;

// M24 · M23-NF-12 (review R2-6): the ONE definition of "that photo is not
// there" for a storage signature, as opposed to "it could not be signed".
// Body Progress (the member's baselines and gallery) and the coach's client
// page use it; the test fakes import [storageObjectMissingError] so they
// answer with the same text the app matches.
//
// What the storage client exposes (storage_client 2.5.6):
// - a batch sign, `createSignedUrlsResult`, answers each path on its own. A
//   path that was not signed is a `SignedUrlFailure`, which carries ONLY a
//   message string (`error`): no status code, no error code. storage-api
//   gives one per-path error, [storageObjectMissingError], for a path that
//   does not exist or that the caller may not see (the two are one answer by
//   design). Any other fault fails the whole request (a `StorageException`
//   with `statusCode`/`error`, or the transport's own exception), and the
//   client turns a path with neither a URL nor an error into
//   "Unknown error". So for a batch the exact message is the only signal.
//   LIMITATION: if storage-api ever rewords it, every missing photo reads as
//   a failure until this constant is edited. Matching it exactly (not a
//   substring) means no other message can pass for "missing".
// - a single sign, `createSignedUrl`, throws a `StorageException` built from
//   the answer's body: an object that is not there is `statusCode` "404" /
//   `error` "not_found" (sent with HTTP 400, so the HTTP status is not the
//   signal; a 400 can equally be a refused token).

/// storage-api's per-path answer, in a batch sign, for an object that is not
/// there (or not visible to the caller).
const storageObjectMissingError =
    'Either the object does not exist or you do not have access to it';

/// A path of a batch sign that is not there, not one that failed.
bool isMissingSignedUrl(SignedUrlFailure failure) =>
    failure.error == storageObjectMissingError;

/// A single sign refused because the object is not there, not because the
/// signing failed.
bool isMissingStorageObject(Object error) =>
    error is StorageException &&
    (error.statusCode == '404' || error.error == 'not_found');
