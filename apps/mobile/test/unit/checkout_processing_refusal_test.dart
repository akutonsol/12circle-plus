import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:circle_fitness/features/payments/data/payment_service.dart';

// R5-F8 (integration review 5). create-checkout answers a purchase whose payment
// is still clearing -- a delayed-method subscription (208) or, since R5-F2, an
// event ticket -- with 409 { code: 'already_subscribed', paymentProcessing:
// true, error }. The app recognises a refusal by its code alone, so the
// member must be shown the server's own words, not a generic failure. Pinned
// from both sides: the app's reading here, the server's answer below (and in
// supabase/tests/functions/payment_reviews_2_5.test.mjs).

void main() {
  test("a 'still processing' 409 is a refusal that says the server's message", () {
    const msg = 'A payment for this ticket is still being processed. '
        'You will get it as soon as it clears.';
    final r = checkoutRefusal(const FunctionException(status: 409, details: {
      'code': 'already_subscribed',
      'paymentProcessing': true,
      'error': msg,
    }));
    expect(r, isNotNull, reason: 'a processing answer is a refusal, not a fault to report');
    expect(r!.message, msg);
  });

  test('the subscription variant (208) is said the same way', () {
    const msg = 'A payment for this is still being processed. '
        'You will get access as soon as it clears.';
    final r = checkoutRefusal(const FunctionException(status: 409, details: {
      'code': 'already_subscribed',
      'paymentProcessing': true,
      'error': msg,
    }));
    expect(r?.message, msg);
  });

  test('create-checkout keeps code already_subscribed on every processing answer (contract pin)', () {
    var dir = Directory.current;
    while (!File('${dir.path}/supabase/functions/create-checkout/index.ts').existsSync()) {
      dir = dir.parent;
    }
    final src = File('${dir.path}/supabase/functions/create-checkout/index.ts').readAsStringSync();
    final hits = RegExp('paymentProcessing: true').allMatches(src).toList();
    expect(hits.length, greaterThanOrEqualTo(2),
        reason: 'subscriptions (208) and event tickets (R5-F2)');
    for (final m in hits) {
      final around = src.substring(m.start - 400 < 0 ? 0 : m.start - 400, m.end + 40);
      expect(around, contains("code: 'already_subscribed'"),
          reason: 'checkoutRefusal keys on this code; without it the member sees a generic failure');
      expect(around, contains('409'));
    }
  });
}
