// bind-exercise-media — copy an exercise's own uploaded object to exercise-media/published/ and
// register the copy (migration 224; review 4 RV4-1; owner item OD-43). The caller then points its
// exercise at the returned name, as itself. Auth required. See bind_gate.mjs for the rule.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';
import { BUCKET, bindExerciseMedia } from './bind_gate.mjs';

const SUPABASE_URL = Deno.env.get('SUPABASE_URL') ?? '';
const SUPABASE_SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const SUPABASE_ANON_KEY = Deno.env.get('SUPABASE_ANON_KEY') ?? '';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-app-build',
};
const json = (d: unknown, s = 200) =>
  new Response(JSON.stringify(d), { status: s, headers: { ...corsHeaders, 'Content-Type': 'application/json' } });

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  try {
    if (!SUPABASE_SERVICE_KEY) return json({ error: 'Server not configured' }, 500);
    const authHeader = req.headers.get('Authorization') ?? '';
    const userDb = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      global: { headers: { Authorization: authHeader } },
    });
    const { data: { user } } = await userDb.auth.getUser();
    const { exercise_id, source } = await req.json() as { exercise_id?: string; source?: string };
    const admin = createClient(SUPABASE_URL, SUPABASE_SERVICE_KEY);

    const r = await bindExerciseMedia({ userId: user?.id ?? null, exerciseId: exercise_id, source }, {
      canWrite: async (name: string) => {
        const { data, error } = await userDb.rpc('can_write_exercise_media', { p_name: name });
        if (error) throw error;
        return data === true;
      },
      versionOf: async (name: string) => {
        const { data, error } = await admin.rpc('exercise_media_object_version', { p_name: name });
        if (error) throw error;
        return (data as string | null) ?? null;
      },
      copy: async (from: string, to: string) => {
        const { error } = await admin.storage.from(BUCKET).copy(from, to);
        if (error) throw error;
      },
      register: async (id: string, src: string, ver: string, dst: string, uid: string) => {
        const { error } = await admin.rpc('register_exercise_media_copy', {
          p_exercise_id: id, p_source_name: src, p_source_version: ver, p_dest_name: dst, p_bound_by: uid,
        });
        if (error) throw error;
      },
      remove: async (name: string) => {
        const { error } = await admin.storage.from(BUCKET).remove([name]);
        if (error) throw error;
      },
    });
    if (!r.ok) return json({ error: r.error }, r.status);
    const { data: { publicUrl } } = admin.storage.from(BUCKET).getPublicUrl(r.name);
    return json({ name: r.name, url: publicUrl });
  } catch (_e) {
    return json({ error: 'The media could not be published' }, 500);
  }
});
