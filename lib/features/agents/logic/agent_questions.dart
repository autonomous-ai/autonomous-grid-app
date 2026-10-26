import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../infrastructure/cli/agent_question.dart';
import 'agent_chat_scope.dart';

export '../../../infrastructure/cli/agent_question.dart';

/// The questions an agent has asked and nobody has answered yet, per
/// conversation.
///
/// Keyed by chat for the same reason the changes are: turns run at the same
/// time in different projects, and a question raised in one must not appear
/// over another chat's composer — the answer would go to whichever agent
/// happened to be listening there.
///
/// In memory only. A question is a live thing: it is worth answering while the
/// turn that asked it is still the last one in the chat, and reviving one from
/// a file next week would put a stale decision over a conversation that has
/// long since moved on.
final agentQuestionsProvider =
    NotifierProvider<AgentQuestions, Map<String, List<AgentQuestion>>>(
      AgentQuestions.new,
    );

/// The questions waiting in the conversation on screen — what the card shows.
/// Empty for a chat with nothing outstanding.
final openChatQuestionsProvider = Provider<List<AgentQuestion>>((ref) {
  final chatId = ref.watch(agentChatScopeProvider);
  if (chatId == null) return const [];
  return ref.watch(agentQuestionsProvider)[chatId] ?? const [];
});

class AgentQuestions extends Notifier<Map<String, List<AgentQuestion>>> {
  /// How to hand a blocked question's answer back to the agent, keyed by chat —
  /// held out of [state] for the same reason [AgentPermissionController] keeps
  /// its responders there: a live transport cannot live in serialisable state,
  /// and the UI must not be able to reach it directly.
  final Map<String, void Function(String message, {bool declined})> _resolvers =
      {};

  @override
  Map<String, List<AgentQuestion>> build() {
    ref.onDispose(_resolvers.clear);
    return const {};
  }

  /// The agent working in [chatId] has asked [questions].
  ///
  /// Replaces anything outstanding rather than piling up: the agent asked again
  /// because the first set went unanswered, and two cards over one composer
  /// would leave the user answering a question the turn has already moved past.
  ///
  /// [respond] is how the pick reaches the turn when the question is one the
  /// turn is **blocked on** (see [ClaudeQuestionsEvent]): the user's answer is
  /// delivered to the live `claude -p` process. Null when the question is not
  /// blocking — the answer then goes back as the next message.
  ///
  /// A null [respond] deliberately leaves any existing resolver alone: a gated
  /// question reaches the provider twice (once from the stream parser, once from
  /// the gate), and only the gate one carries a [respond] — overwriting with null
  /// would drop the live transport for a question the turn is still holding.
  void ask(
    String chatId,
    List<AgentQuestion> questions, {
    void Function(String message, {bool declined})? respond,
  }) {
    if (questions.isEmpty) return;
    if (respond != null) _resolvers[chatId] = respond;
    state = Map.unmodifiable({
      ...state,
      // Typed, not inferred: inside the map literal a bare `List.unmodifiable`
      // infers `List<dynamic>` and the map's own cast throws at runtime.
      chatId: List<AgentQuestion>.unmodifiable(questions),
    });
  }

  /// The user picked [answer] to [chatId]'s outstanding question, or [respond]
  /// delivered it — whichever the transport needs.
  ///
  /// Returns whether the question was a live gate (so the caller knows not to
  /// also send the answer as a new message, which would hand the model its own
  /// answer twice).
  bool answer(String chatId, String message, {bool declined = false}) {
    final respond = _resolvers.remove(chatId);
    clear(chatId);
    if (respond == null) return false;
    respond(message, declined: declined);
    return true;
  }

  /// Whether the turn in [chatId] is held until its question is answered.
  ///
  /// Read alongside [state], not instead of it: every [ask] that adds a
  /// resolver also replaces the questions, so a widget watching them rebuilds
  /// in time to read this.
  bool isBlocking(String chatId) => _resolvers.containsKey(chatId);

  /// Nothing is outstanding in [chatId] any more — it was answered, waved away,
  /// or a new turn went out and overtook it.
  void clear(String chatId) {
    _resolvers.remove(chatId);
    if (!state.containsKey(chatId)) return;
    state = Map.unmodifiable({
      for (final entry in state.entries)
        if (entry.key != chatId) entry.key: entry.value,
    });
  }
}
