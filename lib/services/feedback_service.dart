import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:vybe/constants/version.dart';
import 'package:vybe/services/cloud_sync_service.dart';
import 'package:vybe/services/settings_manager.dart';

enum FeedbackKind { problem, idea, praise }

enum FeedbackArea { playback, bluetooth, downloads, search, other }

enum FeedbackResult { sent, offline, signIn, unavailable, unconfirmed }

class FeedbackReport {
  const FeedbackReport({
    required this.kind,
    required this.message,
    this.area,
  });

  static const limit = 1000;
  final FeedbackKind kind;
  final FeedbackArea? area;
  final String message;

  bool get valid =>
      message.runes.length <= limit &&
      (kind == FeedbackKind.praise || message.trim().isNotEmpty) &&
      (kind == FeedbackKind.problem) == (area != null);

  Map<String, dynamic> toDocument() => {
    'kind': kind.name,
    'area': area?.name,
    'message': message.trim(),
    'version': appVersion,
    'createdAt': FieldValue.serverTimestamp(),
  };
}

/// One sender per sheet. Retry an uncertain write with the same document ID.
/// Rules permit creation only, so a late acknowledgement cannot cause duplicates.
class FeedbackSender {
  DocumentReference<Map<String, dynamic>>? _document;

  Future<FeedbackResult> send(FeedbackReport report) async {
    if (!report.valid) throw ArgumentError('Invalid feedback');
    if (offlineMode.value) return FeedbackResult.offline;
    final cloud = CloudSyncService.instance;
    if (!cloud.isFirebaseConfigured) return FeedbackResult.unavailable;
    if (cloud.currentUser.value?.emailVerified != true) {
      return FeedbackResult.signIn;
    }
    try {
      final db = FirebaseFirestore.instance;
      final document = _document ??= db.collection('appFeedback').doc();
      // Transactions require connectivity. Never mark an offline queued write
      // as delivered, or silently send the contents of an abandoned draft.
      await db
          .runTransaction<void>((transaction) async {
            transaction.set(document, report.toDocument());
          }, maxAttempts: 1)
          .timeout(const Duration(seconds: 15));
      return FeedbackResult.sent;
    } on TimeoutException {
      return FeedbackResult.unconfirmed;
    } catch (_) {
      // Do not include feedback text or Firebase exception details in logs.
      return FeedbackResult.unavailable;
    }
  }
}
