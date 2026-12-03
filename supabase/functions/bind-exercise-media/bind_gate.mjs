// RV4-1 / OD-43 (Phase 5 storage run, 2026-12-03) — the server half of migration 220: copy an
// exercise's own uploaded object to the server-only published/ namespace and register the copy.
//
// WHY A COPY. Supabase Storage writes a SIGNED upload over its superuser connection; RLS is only
// consulted when the URL is signed. A URL the author signed while its exercise was private keeps
// working after the exercise is published, and overwrites the object the published row serves.
// Migration 220 makes exercise-media/published/ refuse every INSERT/UPDATE for every client role,
// so no signed upload URL can ever exist for a name there. A published row that serves only such
// copies cannot have its bytes swapped by anyone but the service role.
//
// THE RULE (bindExerciseMedia):
//   * the caller is signed in, and may WRITE the source (can_write_exercise_media, evaluated as the
//     caller -- migration 199's rule under whatever Decision-15 option is in force);
//   * the source is exactly exercises/<exercise id>/<file> (file: letters, digits, . _ -);
//   * the copy is published/<exercise id>/<source version>/<file>; the version is read BEFORE the
//     copy and register_exercise_media_copy (service role) refuses unless the source still has it,
//     so the copy holds exactly that version's bytes (Storage never reuses a version);
//   * a copy that could not be registered is removed again (an unregistered copy can never be
//     referenced by a row: migration 220's rule 1).
// The function never writes custom_exercises: the caller repoints its own row, as itself, so the
// publishing rule (G1 back to review / G2 eligible coaches) sees the change.
//
// Plain JS (no Deno APIs): runs under Deno in the function and under `node --test`
// (supabase/tests/functions/bind_exercise_media.test.mjs). UNVERIFIED ON HOSTED STORAGE: the copy
// route's version semantics (the source keeps its version; the copy gets its own).

export const BUCKET = 'exercise-media';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const FILE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,254}$/;
const VERSION = /^[A-Za-z0-9-]{1,64}$/;

/** The file name of exercises/<exerciseId>/<file>, or null when the name is anything else. */
export function sourceFile(exerciseId, name) {
  if (typeof exerciseId !== 'string' || !UUID.test(exerciseId)) return null;
  if (typeof name !== 'string') return null;
  const prefix = `exercises/${exerciseId}/`;
  if (!name.startsWith(prefix)) return null;
  const file = name.slice(prefix.length);
  return FILE.test(file) ? file : null;
}

/** The registered-copy name for a source version, or null for a version that is not a plain token. */
export function copyName(exerciseId, version, file) {
  if (typeof version !== 'string' || !VERSION.test(version)) return null;
  return `published/${exerciseId}/${version}/${file}`;
}

/**
 * deps (all async, injected so the rule is testable without a network):
 *   canWrite(name)                  as the CALLER: rpc can_write_exercise_media
 *   versionOf(name)                 service role: rpc exercise_media_object_version (null = none)
 *   copy(from, to)                  service role: storage copy within BUCKET
 *   register(id, src, ver, dst, uid) service role: rpc register_exercise_media_copy (throws on refusal)
 *   remove(name)                    service role: storage remove
 */
export async function bindExerciseMedia({ userId, exerciseId, source }, deps) {
  if (!userId) return { ok: false, status: 401, error: 'Unauthorized' };
  const file = sourceFile(exerciseId, source);
  if (!file) return { ok: false, status: 400, error: 'source must be exercises/<exercise id>/<file>' };
  if (!(await deps.canWrite(source))) return { ok: false, status: 403, error: 'not your media' };
  const version = await deps.versionOf(source);
  if (!version) return { ok: false, status: 404, error: 'no such object' };
  const dest = copyName(exerciseId, version, file);
  if (!dest) return { ok: false, status: 409, error: 'unusable version' };
  const existed = Boolean(await deps.versionOf(dest));
  if (!existed) await deps.copy(source, dest);
  try {
    await deps.register(exerciseId, source, version, dest, userId);
  } catch (e) {
    if (!existed) {
      try { await deps.remove(dest); } catch (_) { /* unregistered: never referenceable */ }
    }
    return { ok: false, status: 409, error: 'the media changed while it was copied; try again' };
  }
  return { ok: true, status: 200, name: dest };
}
