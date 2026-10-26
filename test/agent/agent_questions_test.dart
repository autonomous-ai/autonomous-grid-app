import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grid_app/features/agents/logic/agent_questions.dart';

const _chat = 'chat-1';

const _question = AgentQuestion(
  question: 'How often should the review loop run?',
  header: 'Frequency',
  multiSelect: false,
  options: [AgentQuestionOption(label: 'Daily', description: '')],
);

ProviderContainer _container() {
  final container = ProviderContainer();
  addTearDown(container.dispose);
  return container;
}

void main() {
  test('nothing is outstanding until the agent asks', () {
    expect(_container().read(agentQuestionsProvider)[_chat], isNull);
  });

  test('a gate-held question can be answered on the live gate, and the '
      'caller is told so it does not also send the answer as a new message', () {
    final container = _container();
    final deliveries = <({String message, bool declined})>[];
    final controller = container.read(agentQuestionsProvider.notifier);

    controller.ask(
      _chat,
      const [_question],
      respond: (m, {bool declined = false}) {
        deliveries.add((message: m, declined: declined));
      },
    );
    expect(container.read(agentQuestionsProvider)[_chat], hasLength(1));

    final answered = controller.answer(_chat, 'Frequency: Daily');

    expect(answered, isTrue);
    expect(deliveries, [(message: 'Frequency: Daily', declined: false)]);
    // The card is gone, and the resolver with it — a second answer is a no-op.
    expect(container.read(agentQuestionsProvider)[_chat], isNull);
    expect(controller.answer(_chat, 'again'), isFalse);
  });

  test('waving a gate-held question away is a real no, not a blank', () {
    final container = _container();
    final deliveries = <({String message, bool declined})>[];
    final controller = container.read(agentQuestionsProvider.notifier);

    controller.ask(
      _chat,
      const [_question],
      respond: (m, {bool declined = false}) {
        deliveries.add((message: m, declined: declined));
      },
    );

    final answered = controller.answer(_chat, '', declined: true);

    expect(answered, isTrue);
    expect(deliveries, [(message: '', declined: true)]);
    expect(container.read(agentQuestionsProvider)[_chat], isNull);
  });

  test('a question that is not gate-held is answered by the next message — '
      'the card clears and the caller sends it instead', () {
    final container = _container();
    final deliveries = <({String message, bool declined})>[];
    final controller = container.read(agentQuestionsProvider.notifier);

    controller.ask(_chat, const [_question]);
    final answered = controller.answer(_chat, 'Frequency: Daily');

    expect(answered, isFalse);
    expect(deliveries, isEmpty);
    expect(container.read(agentQuestionsProvider)[_chat], isNull);
  });

  test('clear takes the card and the resolver down — a turn that ended leaves '
      'nobody to answer to', () {
    final container = _container();
    final deliveries = <({String message, bool declined})>[];
    final controller = container.read(agentQuestionsProvider.notifier);

    controller.ask(
      _chat,
      const [_question],
      respond: (m, {bool declined = false}) {
        deliveries.add((message: m, declined: declined));
      },
    );
    controller.clear(_chat);

    expect(container.read(agentQuestionsProvider)[_chat], isNull);
    expect(controller.answer(_chat, 'late'), isFalse);
    expect(deliveries, isEmpty);
  });

  test(
    'a new question for the same chat replaces the old one rather than '
    'piling up — two cards over one composer would answer a stale decision',
    () {
      final container = _container();
      final controller = container.read(agentQuestionsProvider.notifier);

      controller.ask(_chat, const [_question]);
      controller.ask(_chat, const [
        AgentQuestion(
          question: 'Which model?',
          header: 'Model',
          multiSelect: false,
          options: [AgentQuestionOption(label: 'qwen', description: '')],
        ),
      ]);

      final questions = container.read(agentQuestionsProvider)[_chat]!;
      expect(questions.single.header, 'Model');
    },
  );

  test('the card can tell a held turn from one that already carried on, so '
      'it never claims the agent is waiting when it is not', () {
    final controller = _container().read(agentQuestionsProvider.notifier);

    controller.ask(_chat, const [_question]);
    expect(controller.isBlocking(_chat), isFalse);

    controller.ask(_chat, const [
      _question,
    ], respond: (_, {bool declined = false}) {});
    expect(controller.isBlocking(_chat), isTrue);

    controller.answer(_chat, 'Frequency: Daily');
    expect(controller.isBlocking(_chat), isFalse);
  });
}
