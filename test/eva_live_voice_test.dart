import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_application_1/services/eva_live_voice_service.dart';

void main() {
  test('отключает запоздалое аудио при перебивании', () {
    final turn = EvaLiveVoiceTurn();
    expect(turn.acceptsAudio, isFalse);
    turn.startResponse();
    expect(turn.acceptsAudio, isTrue);
    turn.interrupt();
    expect(turn.acceptsAudio, isFalse);
    expect(turn.finishResponse(), isNull);
    turn.startResponse();
    expect(turn.acceptsAudio, isTrue);
  });

  test('окончание генерации допускает доигрывание, пока реплика актуальна', () {
    final turn = EvaLiveVoiceTurn()..startResponse();
    final response = turn.finishResponse()!;
    expect(turn.acceptsAudio, isFalse);
    expect(turn.isCurrent(response), isTrue);
    turn.interrupt();
    expect(turn.isCurrent(response), isFalse);
  });
}
