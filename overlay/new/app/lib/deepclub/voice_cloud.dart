import 'dart:typed_data';

import '../speech/deepseek_speech.dart';
import '../speech/voice_cloud.dart';
import 'account_service.dart';
import 'client_api.dart';

/// DeepClub's managed cloud speech-to-text recognizer. Audio is uploaded only
/// to the fixed DeepClub service origin (`POST /api/client/speech/transcribe`)
/// using the active signed-in device session.
class DeepClubVoiceCloud implements VoiceCloud {
  DeepClubVoiceCloud(this._account, {this.language});

  final DeepClubAccountService _account;
  final String? language;

  /// Matches the server's 120-second recording cap, leaving a 2-second margin.
  static const int maxRecordingSeconds = 118;
  static const int maxWavBytes = 4 * 1024 * 1024;

  @override
  int get maxSeconds => maxRecordingSeconds;

  @override
  Future<String> transcribe(Uint8List wav) async {
    if (wav.length > maxWavBytes) {
      throw const DeepSeekSpeechError(DeepSeekSpeechFailure.tooLarge);
    }
    try {
      return await _account.transcribeSpeech(wav, language: language);
    } on DeepClubFailure catch (error) {
      throw DeepSeekSpeechError(_mapFailure(error), error.code);
    }
  }

  static DeepSeekSpeechFailure _mapFailure(DeepClubFailure error) {
    if (error.code == 'login_required') return DeepSeekSpeechFailure.noCredential;
    if (error.code == 'network_unavailable' || error.code == 'upload_timeout') {
      return DeepSeekSpeechFailure.network;
    }
    if (error.code == 'audio_too_large') return DeepSeekSpeechFailure.tooLarge;
    if (error.code == 'audio_too_short' || error.code == 'invalid_audio' || error.code == 'speech_rejected') {
      return DeepSeekSpeechFailure.rejected;
    }
    if (error.code == 'rate_limited') return DeepSeekSpeechFailure.rateLimited;
    if (error.code == 'insufficient_balance' || error.code == 'insufficient_token_quota') {
      return DeepSeekSpeechFailure.insufficientBalance;
    }
    return switch (error.status) {
      401 => DeepSeekSpeechFailure.signIn,
      402 => DeepSeekSpeechFailure.insufficientBalance,
      403 => DeepSeekSpeechFailure.unauthorized,
      400 || 415 => DeepSeekSpeechFailure.rejected,
      408 => DeepSeekSpeechFailure.network,
      413 => DeepSeekSpeechFailure.tooLarge,
      429 => DeepSeekSpeechFailure.rateLimited,
      409 => DeepSeekSpeechFailure.busy,
      final status? when status >= 500 => DeepSeekSpeechFailure.busy,
      _ => DeepSeekSpeechFailure.protocol,
    };
  }
}
