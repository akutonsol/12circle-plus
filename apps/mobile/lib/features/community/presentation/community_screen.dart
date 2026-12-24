import 'dart:async' show StreamSubscription;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState, Supabase;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/theme/app_theme.dart';
import '../../../shared/theme/app_background.dart';
import '../../../core/animations/app_animations.dart';
import '../../workout/presentation/widgets/section_load_failure.dart'
    show couldntMessage;
import '../data/models/post_model.dart' show CommunityPost, PostType;
import '../domain/community_provider.dart';
import '../domain/post_type_choice.dart';
import 'widgets/community_safety_sheets.dart';
import 'widgets/create_post_sheet.dart';
import 'widgets/post_card.dart';
import '../../../core/utils/count_label.dart';

class CommunityScreen extends ConsumerStatefulWidget {
  const CommunityScreen({super.key});

  @override
  ConsumerState<CommunityScreen> createState() => _CommunityScreenState();
}

class _Draft {
  const _Draft(this.uid, this.content, this.type);
  final String uid;
  final String content;
  final PostType type;
}

class _StickyTabBarDelegate extends SliverPersistentHeaderDelegate {
  final TabBar tabBar;
  _StickyTabBarDelegate(this.tabBar);

  @override
  double get minExtent => tabBar.preferredSize.height + 8;
  @override
  double get maxExtent => tabBar.preferredSize.height + 8;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    return Container(
      color: AppColors.bgDark,
      padding: const EdgeInsets.only(bottom: 8),
      child: tabBar,
    );
  }

  @override
  bool shouldRebuild(_StickyTabBarDelegate oldDelegate) => tabBar != oldDelegate.tabBar;
}

class _CommunityScreenState extends ConsumerState<CommunityScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  /// P0-FL-59e · posts that could not be saved after their sheet was closed:
  /// kept for the same member's next one, dropped when they leave.
  List<_Draft> _drafts = [];
  StreamSubscription<AuthState>? _authSub;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _authSub = Supabase.instance.client.auth.onAuthStateChange.listen((_) {
      _drafts.removeWhere((d) => d.uid != _signedIn);
    },
        onError: (Object e, StackTrace s) =>
            reportError('CommunityScreen.onAuthStateChange', e, s));
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _tabController.dispose();
    super.dispose();
  }

  void _showCreatePost() {
    // The member opening it, not whoever is signed in when it is first built
    // or submitted: the notifier read then is THEIR feed (W23).
    final owner = _signedIn;
    final mine = _drafts.where((d) => d.uid == owner);
    final draft = mine.isEmpty ? null : mine.first;
    var open = true;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      // FIT-067. The sheet's body is its own widget now: the chosen post type
      // needs state, and a `setState` here does not rebuild what
      // `showModalBottomSheet` has already handed to the overlay.
      builder: (_) => CreatePostSheet(
        owner: (uid: owner),
        draft: draft == null ? null : (content: draft.content, type: draft.type),
        onPost: (content, type) async {
          if (_signedIn != owner) {
            throw StateError('post: the signed-in account changed');
          }
          try {
            // The type was never passed, so every post this app wrote went in
            // as the default 'general' whatever the user tapped.
            await ref
                .read(postNotifierProvider.notifier)
                .addPost(content, postType: postTypeWire(type));
          } catch (e) {
            // The sheet says it and keeps the draft; with the sheet gone,
            // both are here. (It records it either way.)
            if (!open && mounted && owner != null && _signedIn == owner) {
              _drafts = [
                for (final d in _drafts)
                  if (!identical(d, draft)) d,
                _Draft(owner, content, type),
              ];
              ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(couldntMessage('post that', e))));
            }
            rethrow;
          }
          if (_signedIn != owner) return; // another member's phone by now
          // This post's own draft; another one that failed is still unposted.
          _drafts.remove(draft);
          AppAnimations.hapticSuccess();
        },
      ),
    ).whenComplete(() => open = false);
  }


  @override
  Widget build(BuildContext context) {
    final postsAsync = ref.watch(postNotifierProvider);
    final groupsAsync = ref.watch(groupNotifierProvider);
    // Bound into each tile below: the member whose memberships it shows. The
    // notifier read at a tap is that of whoever is signed in THEN.
    final groupsOf = ref.watch(groupNotifierProvider.notifier).owner;
    // P0-FL-5: each failed feed read is recorded once, when it settles into
    // an error — not on every rebuild that shows it.
    ref.listen(postNotifierProvider, (previous, next) {
      if (next.hasError &&
          !next.isLoading &&
          (previous == null || previous.isLoading || !previous.hasError)) {
        reportError('CommunityScreen.posts', next.error!, next.stackTrace);
      }
    });

    return AppGradientBackground(
      child: Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(
        child: NestedScrollView(
          headerSliverBuilder: (context, innerBoxIsScrolled) => [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // U3: Flexible so 2x text on a narrow phone wraps
                        // instead of overflowing past the Post button.
                        Flexible(
                          child: const Text('Community', style: TextStyle(color: AppColors.white, fontSize: 28, fontWeight: FontWeight.bold))
                              .fadeSlideIn(),
                        ),
                        // OD-33 · the member's own block list, with Unblock.
                        IconButton(
                          key: const Key('blocked-members'),
                          tooltip: 'Blocked members',
                          icon: const Icon(Icons.block, color: AppColors.textTertiary),
                          onPressed: () => openBlockedMembers(context),
                        ),
                        ElevatedButton.icon(
                          onPressed: _showCreatePost,
                          icon: const Icon(Icons.add, size: 18),
                          label: const Text('Post'),
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size(90, 38),
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                          ),
                        ).fadeIn(delay: 200.ms),
                      ],
                    ),
                    const SizedBox(height: 16),
                    GestureDetector(
                      onTap: _showCreatePost,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: AppColors.surfaceDark,
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(color: AppColors.surfaceDarkElevated),
                        ),
                        child: Row(
                          children: [
                            const CircleAvatar(
                              radius: 16,
                              backgroundColor: AppColors.purple,
                              child: Icon(Icons.person, color: AppColors.white, size: 14),
                            ),
                            const SizedBox(width: 12),
                            const Expanded(
                              child: Text('Share your progress or motivation...', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: AppColors.textTertiary, fontSize: 14)),
                            ),
                            const Icon(Icons.photo_camera_outlined, color: AppColors.purple, size: 20),
                          ],
                        ),
                      ),
                    ).fadeSlideIn(delay: 200.ms),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
            SliverPersistentHeader(
              floating: true,
              delegate: _StickyTabBarDelegate(
                TabBar(
                  controller: _tabController,
                  indicatorColor: AppColors.purple,
                  labelColor: AppColors.white,
                  unselectedLabelColor: AppColors.textTertiary,
                  indicatorSize: TabBarIndicatorSize.label,
                  tabs: const [
                    Tab(text: 'Feed'),
                    Tab(text: 'Groups'),
                    Tab(text: 'Members'),
                  ],
                ),
              ),
            ),
          ],
          body: TabBarView(
            controller: _tabController,
            children: [
              postsAsync.when(
                loading: () => const Center(
                  child: CircularProgressIndicator(color: AppColors.purple)),
                // P0-FL-5: the raw exception used to be printed under the
                // heading. It is recorded (once per failure, see build) and
                // never shown.
                // U3: scrolls instead of overflowing at large text, and is
                // announced when it appears.
                // F1 (P0-FL-8 follow-up): same rule as the Members state —
                // the connection hint only for a network failure, otherwise
                // try-again-later; "Try again", busy-aware.
                error: (err, _) => _LoadFailure(
                  title: "Couldn't load posts",
                  network: isNetworkFailure(err),
                  busy: postsAsync.isLoading,
                  onRetry: () => ref.read(postNotifierProvider.notifier).reload(),
                ),
                data: (posts) => posts.isEmpty
                  ? const Center(child: Text('No posts yet. Be the first to share!',
                      style: TextStyle(color: AppColors.textTertiary, fontSize: 14)))
                  : _FeedList(posts: posts),
              ),
              ListView(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                children: [
                  // The way in to /pods (PodsScreen, FIT-071..074). The screen,
                  // its tables and its route already existed; nothing led there.
                  GestureDetector(
                    onTap: () => context.push('/pods'),
                    child: Container(
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceDark,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AppColors.surfaceDarkElevated),
                      ),
                      child: Row(children: [
                        Container(
                          width: 52, height: 52,
                          decoration: BoxDecoration(
                            color: AppColors.purple.withValues(alpha:0.2),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: const Icon(Icons.groups_rounded, color: AppColors.white),
                        ),
                        const SizedBox(width: 12),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Accountability Pods', style: TextStyle(color: AppColors.white, fontSize: 15, fontWeight: FontWeight.w600)),
                              SizedBox(height: 2),
                              Text('Small groups that keep each other on track', style: TextStyle(color: AppColors.textSecondary, fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                            ],
                          ),
                        ),
                        const Icon(Icons.chevron_right_rounded, color: AppColors.textTertiary),
                      ]),
                    ),
                  ),
                  // P0-FL-10 · the groups' own three states. A failed read was
                  // `[]` here: the tab showed only the Pods card, as if there
                  // were no groups. The failure is recorded by the provider.
                  ...groupsAsync.when<Iterable<Widget>>(
                    loading: () => const [
                      Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                            child: CircularProgressIndicator(color: AppColors.purple)),
                      ),
                    ],
                    error: (err, _) => [
                      _LoadFailure(
                        title: "Couldn't load groups",
                        network: isNetworkFailure(err),
                        busy: groupsAsync.isLoading,
                        onRetry: () => ref.invalidate(liveGroupsProvider),
                      ),
                    ],
                    data: (groups) => groups.map((group) => Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: AppColors.surfaceDark,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppColors.surfaceDarkElevated),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 52, height: 52,
                          decoration: BoxDecoration(
                            color: AppColors.purple.withValues(alpha:0.2),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Center(child: Text(group.emoji, style: const TextStyle(fontSize: 24))),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(group.name, style: const TextStyle(color: AppColors.white, fontSize: 15, fontWeight: FontWeight.w600)),
                              const SizedBox(height: 2),
                              Text(group.description, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                              const SizedBox(height: 4),
                              Text(countLabel(group.memberCount, 'member'), style: const TextStyle(color: AppColors.textTertiary, fontSize: 11)),
                            ],
                          ),
                        ),
                        // U4 · a button to assistive tech, named for what a
                        // tap does, with a 44px tall tap target.
                        Semantics(
                          container: true,
                          button: true,
                          label: group.isJoined
                              ? 'Leave ${group.name}'
                              : 'Join ${group.name}',
                          child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () async {
                            AppAnimations.hapticLight();
                            final messenger = ScaffoldMessenger.of(context);
                            final ok = await ref
                                .read(groupNotifierProvider.notifier)
                                .toggleJoin(group, builtFor: (uid: groupsOf));
                            // P0-FL-10 · the result was dropped: a failed
                            // join or leave left the button as it was and said
                            // nothing. The list is unchanged on failure.
                            // Null = a repeat tap while this group's request
                            // was in flight; it was ignored, not failed.
                            // P0-FL-59e · nor is it another member's to hear.
                            if (ok == false && _signedIn == groupsOf) {
                              messenger.showSnackBar(SnackBar(
                                content: Text(group.isJoined
                                    ? "Couldn't leave ${group.name}. Try again."
                                    : "Couldn't join ${group.name}. Try again."),
                              ));
                            }
                          },
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 44),
                            child: Center(
                              widthFactor: 1,
                              heightFactor: 1,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                decoration: BoxDecoration(
                                  color: group.isJoined ? AppColors.surfaceDarkElevated : AppColors.purple,
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                // The label above names the action; the
                                // pill's own word would be read twice.
                                child: ExcludeSemantics(child: Text(
                                  group.isJoined ? 'Joined' : 'Join',
                                  style: TextStyle(
                                    color: group.isJoined ? AppColors.textSecondary : AppColors.white,
                                    fontSize: 13, fontWeight: FontWeight.w600,
                                  ),
                                )),
                              ),
                            ),
                          ),
                        ),
                        ),
                      ],
                    ),
                  ).animate(delay: Duration(milliseconds: groups.indexOf(group) * 80))
                      .fadeIn(duration: 400.ms)
                      .slideX(begin: -0.2, end: 0, duration: 400.ms)),
                  ),
                ],
              ),
              _MembersTab(),
            ],
          ),
        ),
      ),
    ));
  }
}

// ── Members Tab ───────────────────────────────────────────────────────────────
class _MembersTab extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final membersAsync = ref.watch(liveMembersProvider);
    final me = Supabase.instance.client.auth.currentUser?.id;
    final blocked = {
      for (final b in ref.watch(blockedMembersProvider).valueOrNull ?? const []) b.id
    };
    // P0-FL-8: each failed members read is recorded once, when it settles
    // into an error — not on every rebuild (or tab switch) that shows it.
    ref.listen(liveMembersProvider, (previous, next) {
      if (next.hasError &&
          !next.isLoading &&
          (previous == null || previous.isLoading || !previous.hasError)) {
        reportError('CommunityScreen.members', next.error!, next.stackTrace);
      }
    });
    return membersAsync.when(
      loading: () => const Center(
        child: CircularProgressIndicator(color: AppColors.purple)),
      // P0-FL-8: reachable now that a failed read is an error, not `[]`.
      // While a Try again is in flight the previous error stays on screen
      // (a refresh), so the button shows it is busy instead of a dead tap.
      error: (err, _) => _LoadFailure(
        title: "Couldn't load members",
        network: isNetworkFailure(err),
        busy: membersAsync.isLoading,
        onRetry: () => ref.invalidate(liveMembersProvider),
      ),
      data: (members) {
        if (members.isEmpty) {
          return const Center(
            child: Text('No members yet.',
              style: TextStyle(color: AppColors.textTertiary, fontSize: 14)));
        }
        return ListView.builder(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          itemCount: members.length,
          itemBuilder: (context, i) {
            final m = members[i];
            final fn = m['first_name'] as String? ?? '';
            final ln = m['last_name'] as String? ?? '';
            final name = '$fn $ln'.trim().isEmpty ? 'Member' : '$fn $ln'.trim();
            final role = m['role'] as String? ?? 'client';
            final initials = '${fn.isEmpty ? '?' : fn[0]}${ln.isEmpty ? '' : ln[0]}'.toUpperCase();
            final isCoach = role == 'coach';
            return Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppColors.surfaceDark,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: AppColors.surfaceDarkElevated)),
              child: Row(children: [
                Container(
                  width: 48, height: 48,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isCoach
                        ? AppColors.purple.withValues(alpha: 0.3)
                        : AppColors.purple.withValues(alpha: 0.15)),
                  child: Center(
                    child: Text(initials,
                      style: TextStyle(
                        color: isCoach ? Colors.white : AppColors.purple,
                        fontSize: 16, fontWeight: FontWeight.w700)))),
                const SizedBox(width: 14),
                Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(name,
                    style: const TextStyle(
                      color: AppColors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(isCoach ? 'Coach' : 'Member',
                    style: TextStyle(
                      color: isCoach ? AppColors.purple : AppColors.textTertiary,
                      fontSize: 12)),
                ])),
                if (isCoach)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.purple.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(20)),
                    child: const Text('COACH',
                      style: TextStyle(
                        color: AppColors.purple,
                        fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 0.5))),
                if (blocked.contains(m['id']))
                  const Padding(
                    padding: EdgeInsets.only(left: 8),
                    child: Text('Blocked',
                        style: TextStyle(color: AppColors.textTertiary, fontSize: 11))),
                // OD-33 · Report / Block (or Unblock) a member. Not on oneself.
                if (m['id'] is String && m['id'] != me)
                  IconButton(
                    key: Key('member-actions-${m['id']}'),
                    tooltip: 'Options for $name',
                    icon: const Icon(Icons.more_horiz, color: AppColors.textTertiary),
                    onPressed: () => showMemberActions(context, ref,
                        memberId: m['id'] as String, name: name),
                  ),
              ]),
            ).animate(delay: Duration(milliseconds: i * 40))
                .fadeIn(duration: 300.ms)
                .slideY(begin: 0.15, end: 0, duration: 300.ms, curve: Curves.easeOut);
          },
        );
      },
    );
  }
}

/// P0-FL-8 · a read (members, the feed — F1, or groups — P0-FL-10) failed: said in plain words
/// with the next step and a way to read it again. Announced when it appears,
/// and scrolls rather than overflowing at large text.
class _LoadFailure extends StatelessWidget {
  final String title;
  final bool network;
  final bool busy;
  final VoidCallback onRetry;
  const _LoadFailure({
    required this.title,
    required this.network,
    required this.busy,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Semantics(
            liveRegion: true,
            container: true,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.error_outline, color: AppColors.textTertiary, size: 48),
              const SizedBox(height: 12),
              Text(title,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Text(
                network
                    ? 'Check your connection and try again.'
                    : 'Try again in a moment. If it keeps happening, contact support.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.textTertiary, fontSize: 13),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: busy ? null : onRetry,
                icon: busy
                    ? Semantics(
                        label: 'Retrying',
                        child: const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.white),
                        ),
                      )
                    : const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Try again'),
              ),
            ]),
          ),
        ),
      );
}

/// The feed, newest first, with a "Load more posts" footer while older posts
/// may remain (N5; the same footer as Workout History's "Show older sessions").
class _FeedList extends ConsumerWidget {
  final List<CommunityPost> posts;
  const _FeedList({required this.posts});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final feed = ref.watch(postNotifierProvider.notifier);
    final more = feed.hasMore;
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      itemCount: posts.length + (more ? 1 : 0),
      // COM-1 · a card that moved is found by its post, and keeps its state.
      findChildIndexCallback: (key) {
        if (key is! ValueKey<String>) return null;
        final i = posts.indexWhere((p) => p.id == key.value);
        return i < 0 ? null : i;
      },
      itemBuilder: (context, index) => index < posts.length
          // Mission 16 · COM-1: keyed by the post. Matched by position, an
          // open comment box and its text stayed at their place in the list
          // when a post above left it — under ANOTHER post, and Send posted
          // the comment there.
          ? PostCard(key: ValueKey(posts[index].id), post: posts[index], index: index)
          : Center(
              child: feed.loadingMore
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(width: 20, height: 20,
                        child: CircularProgressIndicator(
                          color: AppColors.purple, strokeWidth: 2)))
                  : TextButton(
                      onPressed: () => ref.read(postNotifierProvider.notifier).loadMore(),
                      child: const Text('Load more posts',
                        style: TextStyle(color: AppColors.purple,
                          fontWeight: FontWeight.w600)))),
    );
  }
}
