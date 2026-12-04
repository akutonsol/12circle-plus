import '../../../../core/constants/app_constants.dart';
import '../../../workout/data/models/video_variant_model.dart';
import '../../domain/exercise_media_ref.dart';

/// The project origin stored media must come from (migration 210, reviewer
/// R2-1), or null when this build has none configured (then only the path is
/// checked).
String? _mediaOrigin() => ExerciseMediaRef.originOf(AppConstants.supabaseUrl);

class ExerciseDetail {
  final String id;
  final String name;
  final String category;
  final String muscleGroup;
  final List<String> secondaryMuscles;
  final String equipment;
  final String difficulty;
  final String description;
  final String? videoUrl;
  final List<VideoVariant> videoVariants;
  final String? imageUrl;
  final String? imageAssetPath;
  final List<String> instructions;
  final List<String> coachingCues;
  final List<String> commonMistakes;
  final List<String> alternatives;
  final String? beginnerModification;
  final String? advancedProgression;
  final List<String> tags;
  // 'private' | 'team' | 'global'
  final String visibility;
  // null | 'pending' | 'approved' | 'rejected'
  final String? submissionStatus;
  final String? coachId;
  final String? slug;

  ExerciseDetail({
    required this.id,
    required this.name,
    required this.category,
    required this.muscleGroup,
    required this.secondaryMuscles,
    required this.equipment,
    required this.difficulty,
    required this.description,
    this.videoUrl,
    List<VideoVariant>? videoVariants,
    this.imageUrl,
    this.imageAssetPath,
    required this.instructions,
    required this.coachingCues,
    required this.commonMistakes,
    required this.alternatives,
    this.beginnerModification,
    this.advancedProgression,
    required this.tags,
    this.visibility = 'global',
    this.submissionStatus,
    this.coachId,
    this.slug,
  }) : videoVariants = videoVariants ?? (videoUrl != null ? [VideoVariant(url: videoUrl, label: 'Tutorial', type: VideoVariant.detectType(videoUrl))] : []);

  factory ExerciseDetail.fromJson(Map<String, dynamic> j) {
    // Migrations 210/220 (RV4-1, R2-1): the app never shows a storage object
    // that is not this exercise's own canonical upload or server copy -- a row
    // written before 210 may still point at another exercise's, another
    // bucket's or another project's object. Outside URLs are not judged here.
    final id = j['id'] as String;
    final origin = _mediaOrigin();
    bool shown(String? u) => ExerciseMediaRef.displayable(u, id, origin: origin);
    final rawVariants = j['video_variants'];
    final variants = (rawVariants is List)
        ? rawVariants
            .map((v) => VideoVariant.fromJson(v as Map<String, dynamic>))
            .where((v) => shown(v.url))
            .toList()
        : <VideoVariant>[];
    final rawLegacy = j['video_url'] as String?;
    final legacyUrl = shown(rawLegacy) ? rawLegacy : null;
    final rawImage = j['image_url'] as String?;
    final allVariants = variants.isNotEmpty
        ? variants
        : (legacyUrl != null ? [VideoVariant(url: legacyUrl, label: 'Tutorial', type: VideoVariant.detectType(legacyUrl))] : <VideoVariant>[]);

    return ExerciseDetail(
      id:                   id,
      name:                 j['name'] as String,
      category:             j['category'] as String? ?? 'Strength',
      muscleGroup:          j['muscle_group'] as String? ?? '',
      secondaryMuscles:     List<String>.from(j['secondary_muscles'] as List? ?? []),
      equipment:            j['equipment'] as String? ?? '',
      difficulty:           j['difficulty'] as String? ?? 'Intermediate',
      description:          j['description'] as String? ?? '',
      videoUrl:             legacyUrl,
      videoVariants:        allVariants,
      imageUrl:             shown(rawImage) ? rawImage : null,
      instructions:         List<String>.from(j['instructions'] as List? ?? []),
      coachingCues:         List<String>.from(j['coaching_cues'] as List? ?? []),
      commonMistakes:       List<String>.from(j['common_mistakes'] as List? ?? []),
      alternatives:         List<String>.from(j['alternatives'] as List? ?? []),
      beginnerModification: j['beginner_modification'] as String?,
      advancedProgression:  j['advanced_progression'] as String?,
      tags:                 List<String>.from(j['tags'] as List? ?? []),
      visibility:           j['visibility'] as String? ?? 'global',
      submissionStatus:     j['submission_status'] as String?,
      coachId:              j['coach_id'] as String?,
      slug:                 j['slug'] as String?,
    );
  }
}
