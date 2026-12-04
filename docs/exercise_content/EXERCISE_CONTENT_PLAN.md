# Exercise content readiness plan

Measured on QA, read-only, 2026-11-16. **Correction:** earlier reports said the built-in
library had images for all 46 entries; it has **6**. **No content in this folder is authored;** it is an
inventory and a plan. Nothing here writes to QA.

## Where content stands

| | Database library (`custom_exercises`, global) | Built-in library (in the app) |
|---|---|---|
| Entries | 621 | 46 |
| With description + instructions + cues + mistakes | 20 | 46 |
| With alternatives / beginner / advanced variants | 0 | 46 |
| With an image | 0 | **6** image assets |
| With a video | 0 | 0 (links are YouTube *searches*) |
| Human-reviewed (`human_reviewed`) | 0 | n/a (shipped in code) |
| Duplicate names | 0 | 0 |

Classification is complete in the database: all 621 have category, muscle group,
equipment, difficulty and movement pattern.

## Priority: what programs actually use

`exercise_name_mapping.csv` lists every movement name used in a program or a logged set on
QA (26 names), with use counts:

| Status | Names |
|---|---|
| exact match in both libraries | 8 |
| exact match in the database only | 5 |
| **needs human mapping** | 13 |

"Exact" means equal after normalising case, spaces and punctuation ("Push Up" = "Push-Up").
`candidates_UNREVIEWED` lists database entries containing the name's words. **These are
suggestions for a reviewer, not mappings**: "Bench Press" could be barbell or dumbbell; that
choice changes the form shown to a client, so a person makes it.

`priority_missing_fields.csv` is the field inventory for the 46 database entries that are
exact matches or candidates: 32 lack description/instructions/cues/mistakes; all 46 lack
alternatives, beginner and advanced variants, image and video; none is human-reviewed.

## Normalisation rule

`normalizeExerciseName(s) = lowercase(s) with every non-alphanumeric character removed`
(the app's `library_match.dart`, PR #166). Exact equality only. No stemming, no plural folding,
no fuzzy matching in code — a plural or variant name ("Calf Raises", "Face Pulls") is mapped by
a reviewer, once, in the mapping table.

## Content-quality criteria (an entry is "complete" for the beta when)

1. **Description**: what the movement trains and who it suits; no medical claims.
2. **Instructions**: 4–8 ordered steps, set-up to finish.
3. **Coaching cues**: 3–5 short external cues.
4. **Common mistakes**: 3–5, each with the correction.
5. **Beginner modification** and **advanced progression**: one each, naming real movements.
6. **Alternatives**: 2–4 library entries (by exact name) for equipment swaps.
7. **Classification** consistent with the library (already true).
8. **Media**: see below.
9. **Review**: `human_reviewed = true`, `last_reviewed_by` set — only after a person checks it.

Contraindications and injury guidance stay out unless written or approved by a qualified
professional (no medical claims are generated).

## Media requirements

| Asset | Minimum for beta | Source (decision for Julia) |
|---|---|---|
| Image | one clear start or mid-rep frame per priority entry | coach demo > licensed library > none |
| Video | optional for beta; one form demo per priority entry before public launch | coach upload or licensed; YouTube search links are not media |

No automated media source is wired. The 6 built-in image assets can be
reused for the matching database entries once a reviewer confirms the match.

## Human-review workflow (uses what exists)

1. Draft: text for an entry is drafted (coach-written, or AI-drafted by `enrich-exercise-content`
   once deployed) into the entry with `content_status = 'draft'`.
2. Submit: the existing review queue (`content-review` / `knowledge-review` screens) moves it to
   `under_review`.
3. Review: a coach or admin checks it against the criteria above and either approves
   (`human_reviewed = true`, `published`) or returns it.
4. Only `published` + `human_reviewed` entries count toward readiness.

## Batch plan

| Batch | Entries | Prerequisites |
|---|---|---|
| 0 | Review the 13 "needs human mapping" names; record one library entry per name | none (a document decision) |
| 1 | The 13 exact + 13 mapped entries (~26): complete text, reuse the built-in text (46) and images (6) where a reviewer confirms the match | QA write approval for content updates |
| 2 | Remaining entries used by the engine's beta programs | enrichment functions deployed; review capacity |
| 3 | Media for batches 1–2 | media source decision |
| 4 | The rest of the 621, by category | after beta feedback |

Batches are content-only updates (no schema change) but are **QA writes** — each needs approval.

## Phase 5 (2026-12-03): identity, review gate, readiness — measured on a loopback replay 000–223

Nothing below is content. It is the mechanism, measured on the seeded library (621 rows); no
instruction, cue, contraindication, media or safety text was written anywhere.

**Stable key (migration 220).** Within an environment the key is `custom_exercises.id`:
`workout_set_logs.library_exercise_id` (typed, set by the database from what the app already
writes) and `exercise_id` in prescriptions. The resolver matches a name only when the match is
exact (case/space) or exact after `normalizeExerciseName`, and unambiguous; anything else stays
unkeyed and is counted (`exercise_identity_coverage()`, admin). Across environments the key is the
platform slug, unique from migration 222. Deterministic ids are a variant
(`docs/proposals/exercise_deterministic_ids_variant.sql`).

**Content gaps the generator exposes** (`generator_content_gaps.csv`): 10 of the plan
generator's 30 names have no library row — Barbell Squat, Bench Press, Bent-Over Row, Bicep Curl,
Bodyweight Squat, Calf Raise, Dip, Incline DB Press, Leg Curl, Single-Leg RDL. Their days are
still generated, unkeyed. No row was invented for them.

**Built-in list** (`builtin_library_mapping.csv`): 34 of the 46 built-in exercises have a library
row with the same name (all exact matches) and are listed twice today; 12 have none (bk2, bk5,
ch3, cr3, hg3, hg4, hg6, lg1, mb2, sh1, sh2, tr1). `library_merge.dart` holds the three
behaviours as a variant; the default is today's (both listed).

**Review gate (migration 221).** `content_status` approved/published, `human_reviewed` and the
reviewer columns change only through `record_exercise_review()` (content editors), which writes an
append-only `exercise_review_decisions` row. AI enrichment no longer auto-approves. Step 3 of the
workflow above therefore needs a content editor (admin or content_manager), not a coach.

**Readiness** (`exercise_content_readiness()` / `_summary()`, content editors): per field,
*reviewed* (present on an exercise whose last review approved it and whose content is unchanged
since), *seeded* (present, not reviewed — seeds, AI, imports), *missing*. On the seeded library:

| field | reviewed | seeded | missing |
|---|---|---|---|
| description | 0 | 20 | 601 |
| instructions | 0 | 20 | 601 |
| coaching cues | 0 | 20 | 601 |
| common mistakes | 0 | 20 | 601 |
| media | 0 | 0 | 621 |
| contraindications | 0 | 0 | 621 |
| modifications | 0 | 0 | 621 |
| intelligence (engine) | 0 | 0 | 621 |
| taxonomy populated | 0 | 619 | 2 |
| taxonomy spelling normalised | 0 | 617 | 4 |

The 20 "seeded" rows read `content_status = 'published'` because migration 083 marked every row
that had instructions as published; none was reviewed by a person (`review_state =
'unreviewed_marked_published'`).

**Taxonomy (PROPOSAL, not applied)**: `taxonomy_muscles_proposal.csv` maps the 49 raw muscle
values found across `primary_muscles` (43), `secondary_muscles` (34) and `muscle_group` (42) to 36
proposed values; `taxonomy_equipment_proposal.csv` maps the 60 raw values of `equipment_required`
(59) and `equipment` (58) to 58. Rows marked REVIEW (umbrella regions, non-muscles, synonyms) need
a person.
