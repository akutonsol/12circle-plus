// R3-14 (architecture review): ai-coaching-engine's persistence, as plain ESM so node --test can
// exercise it with a fake client (supabase/tests/functions/scheduled_jobs.test.mjs).
//
// Before: today's insight was delete-then-insert with no unique key (two concurrent or repeated
// runs left two rows), risk/progress appended a row per call, every write's error was ignored, and
// an accountability call inserted a notification EVERY time it ran.
// Now: every ai_insights row is an UPSERT on (user_id, type, for_date) -- migration 244's
// ai_insights_one_per_day -- so a repeat replaces today's row; every persistence write is checked
// and a failure throws (the handler answers 500 instead of reporting a result it did not save);
// and the accountability nudge goes through notify_once with a per-user-per-day key, so it is
// sent at most once a day however often the engine runs. Best-effort, as before: a failed nudge
// is logged, never fatal.

const INSIGHT_CONFLICT = 'user_id,type,for_date';

async function must(query, what) {
  const { error } = await query;
  if (error) throw new Error(`ai-coaching-engine: ${what} failed: ${error.message ?? String(error)}`);
}

function insightRow(uid, type, today, title, body, data) {
  // dismissed/created_at restate what the old delete-then-insert produced for a fresh row.
  return { user_id: uid, type, for_date: today, title, body, data, dismissed: false,
           created_at: new Date().toISOString() };
}

const upsertInsight = (db, row, what) =>
  must(db.from('ai_insights').upsert(row, { onConflict: INSIGHT_CONFLICT }), what);

export const accountabilityKey = (uid, today) => `ai_accountability:${uid}:${today}`;

/**
 * Persist one engine result. `today` is the engine's YYYY-MM-DD. Throws on a failed write.
 * Returns { notified } for the accountability type (true/false/null when not applicable).
 */
export async function persistResult(db, { type, uid, today, out, conf, nutritionTargets, now = new Date(),
                                          log = console }) {
  let notified = null;
  if (type === 'daily_insight') {
    await upsertInsight(db, insightRow(uid, 'daily_insight', today, out.title ?? 'Today’s Coaching', out.body ?? '',
      { focus: out.focus, intensity_delta: out.intensity_delta, nutrition_note: out.nutrition_note,
        recovery_note: out.recovery_note, confidence: conf.score, confidence_reasons: conf.reasons }),
      'daily insight');
  } else if (type === 'weekly_review') {
    const end = new Date(now); const start = new Date(now.getTime() - 6 * 864e5);
    await must(db.from('ai_reviews').insert({
      user_id: uid, period_start: start.toISOString().slice(0, 10), period_end: end.toISOString().slice(0, 10),
      summary: out.summary ?? '', metrics: { ...(out.metrics ?? {}), next_week_focus: out.next_week_focus },
    }), 'weekly review');
    await must(db.from('ai_profiles').upsert({ user_id: uid, last_review_at: now.toISOString() }), 'review timestamp');
  } else if (type === 'goal_prediction') {
    await must(db.from('ai_goal_predictions').insert({
      user_id: uid,
      current_weight: out.current_weight, target_weight: out.target_weight,
      current_pace: out.current_pace, projected_date: out.projected_date,
      confidence: out.confidence, summary: out.summary ?? '',
    }), 'goal prediction');
  } else if (type === 'accountability') {
    await upsertInsight(db, insightRow(uid, 'accountability', today, out.title ?? 'Stay on track', out.body ?? '',
      { confidence: conf.score }), 'accountability insight');
    // Surface as a notification -- once per user per day (notify_once claims the key first).
    const { data, error } = await db.rpc('notify_once', {
      p_dedup_key: accountabilityKey(uid, today), p_recipient: uid, p_type: 'ai_accountability',
      p_title: out.title ?? 'Your coach', p_body: out.body ?? '', p_data: {},
    });
    if (error) {
      log.error('ai-coaching-engine: accountability notice failed:', error.message ?? String(error));
      notified = false;
    } else {
      notified = data === true;
    }
  } else if (type === 'risk_assessment') {
    await upsertInsight(db, insightRow(uid, 'risk', today, 'Risk assessment', out.summary ?? '',
      { plateau_risk: out.plateau_risk, churn_risk: out.churn_risk, injury_risk: out.injury_risk,
        confidence: conf.score }), 'risk insight');
  } else if (type === 'progress_insight') {
    await upsertInsight(db, insightRow(uid, 'progress', today, out.title ?? 'Progress', out.body ?? '',
      { confidence: conf.score }), 'progress insight');
  } else if (type === 'meal_suggestion') {
    await upsertInsight(db, insightRow(uid, 'meal_suggestion', today, 'Meal ideas', '',
      { meals: out.meals ?? [], remaining: nutritionTargets }), 'meal suggestion');
  }
  return { notified };
}
