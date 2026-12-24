import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/errors/auth_error_text.dart';
import '../../../core/observability/app_failure.dart';
import '../domain/auth_provider.dart' show authServiceProvider;
import 'widgets/auth_design.dart';

class ForgotPasswordScreen extends ConsumerStatefulWidget {
  const ForgotPasswordScreen({super.key});
  @override
  ConsumerState<ForgotPasswordScreen> createState() =>
      _ForgotPasswordScreenState();
}

class _ForgotPasswordScreenState extends ConsumerState<ForgotPasswordScreen> {
  final _emailController = TextEditingController();
  bool _loading = false;
  bool _sent = false;

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final email = _emailController.text.trim();
    if (email.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Please enter your email address')));
      return;
    }
    setState(() => _loading = true);
    try {
      // RM-2: through the one reset request the app has. This screen sent
      // its own, back to the bare origin: without `?recovery=1` main.dart
      // does not bind the recovery, so the link signed the member in without
      // the set-a-new-password form.
      await ref.read(authServiceProvider).resetPassword(email);
      if (mounted) setState(() { _loading = false; _sent = true; });
    } catch (e, st) {
      reportError('ForgotPasswordScreen._submit', e, st);
      if (mounted) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(authErrorText(e))));
      }
    }
  }

  /// M18 · OA-3: back where the member came from. Settings opens this page
  /// with `push` for a signed-in member ("Change password"); `go('/login')`
  /// sent them through the auth-route redirect to their role's home (or to
  /// "Couldn't load your account"). The codebase's back idiom: pop, or go to
  /// /login when there is nothing to pop (reached by `go`, signed out).
  void _back() => context.canPop() ? context.pop() : context.go('/login');

  @override
  Widget build(BuildContext context) {
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light.copyWith(statusBarColor: Colors.transparent));

    if (_sent) {
      return AuthScaffold(
        title: 'Check your email',
        subtitle: 'We sent a password reset link to your email address.',
        onBack: _back,
        children: [
          const SizedBox(height: 12),
          Center(child: Container(
            width: 84, height: 84,
            decoration: BoxDecoration(shape: BoxShape.circle, color: AuthColors.purple.withValues(alpha: 0.18),
              border: Border.all(color: AuthColors.purpleLight.withValues(alpha: 0.4), width: 1.5)),
            child: const Icon(Icons.mark_email_read_outlined, color: AuthColors.purpleLight, size: 40))),
          const SizedBox(height: 32),
          AuthButton(label: 'Back to Sign In', onTap: _back),
        ],
      );
    }

    return AuthScaffold(
      title: 'Reset password',
      subtitle: 'Enter your email and we will send you a reset link.',
      onBack: _back,
      // M18 · review_post PL-3: the footer's Sign In is the same way back as
      // Back (a signed-in member from Settings returns there).
      footer: AuthFooterLink(prefix: 'Remembered it?', action: 'Sign In', onTap: _back),
      children: [
        AuthField(controller: _emailController, hint: 'Email address', keyboardType: TextInputType.emailAddress),
        const SizedBox(height: 24),
        AuthButton(label: 'Send Reset Link', loading: _loading, onTap: _send),
      ],
    );
  }
}
