import 'agent_event.dart';
import 'agent_question.dart';

/// One thing to show from a running Claude Code turn — the same shapes the Chat
/// tab already renders for Hermes and Codex ([AgentActivity], [AgentPlanEntry],
/// a chunk of the answer), so all three agents feed the one activity/plan feed.
///
/// Claude speaks its own JSONL over `claude -p --output-format stream-json`, so
/// it gets its own thin envelope — but the payloads are the shared,
/// agent-neutral ones, so nothing downstream has to know which agent produced
/// them.
sealed class ClaudeExecEvent {
  const ClaudeExecEvent();
}

/// Claude's id for the conversation, seen once in the `init` line of the first
/// turn. The sender keeps it so the next turn can `claude --resume <id>` instead
/// of replaying the whole conversation.
class ClaudeSessionStarted extends ClaudeExecEvent {
  const ClaudeSessionStarted(this.sessionId);
  final String sessionId;
}

/// Which MCP servers the turn opened with, and whether each one had finished
/// its handshake by the time the tool list closed.
///
/// Measured, not theoretical: with the user's own `~/.claude.json` loaded (14
/// servers) the browser server was still `pending` at that moment and the turn
/// ran with 27 tools and no browser; narrowed to the app's own config it came up
/// `connected` and the turn carried 49. A browser lane that quietly lost its
/// tools looks exactly like a model that chose not to browse, so the sender
/// reads this and says so in the log.
class ClaudeServersAnnounced extends ClaudeExecEvent {
  const ClaudeServersAnnounced(this.statuses);

  /// Server name → the status the CLI reported (`connected`, `pending`,
  /// `failed`, `needs-auth`).
  final Map<String, String> statuses;
}

/// A command, look-up, file edit or thought Claude produced while answering.
class ClaudeActivityEvent extends ClaudeExecEvent {
  const ClaudeActivityEvent(this.activity);
  final AgentActivity activity;
}

/// How full the model's context was when Claude last called it, in tokens.
///
/// Emitted once per request Claude makes — several times in an agentic turn —
/// so the last one seen is where the session stands. The sender keeps it on the
/// session's slot, which is what lets the *next* turn know whether it has to
/// make room before it sends.
///
/// The app has to measure this itself because nothing else here does. Claude
/// Code is handed the model's real ceiling
/// (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`, see `claudeCodeEnv`) and its own
/// auto-compact demonstrably did not act on it: a session on a grid model
/// advertising 200k was refused at 230145 input tokens, far past the 160000
/// that ceiling names.
class ClaudeContextUsed extends ClaudeExecEvent {
  const ClaudeContextUsed(this.tokens);
  final int tokens;
}

/// What a picture just added to the context that [ClaudeContextUsed] does not
/// count, estimated by the app — see `claudeMediaTokens`.
///
/// Its own event, and **added** to the reported figure rather than replacing it:
/// one is a measurement the engine sent and the other is this app's guess at
/// what that measurement left out. Folding them into one number would lose which
/// half is which the first time a relay starts counting pictures properly.
///
/// A delta, not a total: emitted per tool result, so the sender accumulates it
/// over the session the same way the pictures accumulate in the context.
class ClaudeMediaUsed extends ClaudeExecEvent {
  const ClaudeMediaUsed(this.tokens);
  final int tokens;
}

/// The answer so far — the full assembled text, not a delta, so the sender
/// replaces rather than appends.
class ClaudeMessageEvent extends ClaudeExecEvent {
  const ClaudeMessageEvent(this.text, {String? settled})
    : settled = settled ?? text;

  /// Everything Claude has written this turn, including the sentence it is
  /// still typing. What the bubble shows.
  final String text;

  /// The same, cut back to the last **finished** block.
  ///
  /// The chat draws [text] but may only *divide* the turn at this: a tool call
  /// can arrive between two deltas of a live sentence, and the timeline puts a
  /// step wherever the words stopped — so dividing at [text] cuts the agent's
  /// own sentence in half around it. Defaults to [text] for the two places that
  /// carry no half-written state (the closing `result` line, and any event a
  /// later build adds).
  final String settled;
}

/// Claude's to-do list as it stands now, replacing the previous one wholesale
/// (its `TodoWrite` tool always sends the whole list).
class ClaudePlanEvent extends ClaudeExecEvent {
  const ClaudePlanEvent(this.entries);
  final List<AgentPlanEntry> entries;
}

/// Claude stopped to ask the user something — its `AskUserQuestion` tool.
///
/// The turn **is** blocked on this: on Claude Code 2.1.309 and later the tool is
/// permission-gated (a `can_use_tool` with `requires_user_interaction: true`),
/// so the CLI stops and waits rather than answering the call itself. The chat
/// puts [questions] to the user; their pick goes back through
/// [ClaudeExecRun.answerQuestions], which answers the gate so the turn carries
/// on. Never empty — a call the parser could make nothing of stays an ordinary
/// tool row.
///
/// [requestId] and [input] are the wire details the answer is sent back on,
/// held because the user's pick has to reach the exact request the turn is
/// blocked on.
class ClaudeQuestionsEvent extends ClaudeExecEvent {
  const ClaudeQuestionsEvent(
    this.questions, {
    this.requestId,
    this.input = const {},
  });

  final List<AgentQuestion> questions;

  /// The id of the `can_use_tool` request the turn is waiting on, or null for a
  /// question the parser read while the turn was not gate-held (a build that
  /// stopped gating the tool).
  final String? requestId;

  /// The original tool input, so the answer can be delivered on it. Kept whole
  /// rather than re-parsed, because a yes has to echo the CLI's input back — see
  /// [claudePermissionResponse].
  final Map<String, Object?> input;
}

/// Claude is *about* to write [path] — emitted from the tool call, before the
/// tool has run.
///
/// The timing is the point: it is the last moment the file's previous contents
/// still exist, so this is what lets the chat show an honest before/after and
/// back a real undo. Codex reports its writes only after the fact, which is why
/// its changes can only ever offer "open the new file".
class ClaudeFileWriteStarted extends ClaudeExecEvent {
  const ClaudeFileWriteStarted(this.callId, this.path);

  /// Claude's `tool_use` id, so the matching result can be recognised.
  final String callId;
  final String path;
}

/// The write to [path] landed. Paired with an earlier [ClaudeFileWriteStarted];
/// a write that failed produces no such event, because it changed nothing.
class ClaudeFileWriteFinished extends ClaudeExecEvent {
  const ClaudeFileWriteFinished(this.path);
  final String path;
}

/// The turn failed for good — the model stream broke, auth was rejected, the
/// grid didn't answer. Carries Claude's own last words, humanized by the sender.
class ClaudeTurnFailed extends ClaudeExecEvent {
  const ClaudeTurnFailed(this.message);
  final String message;
}

/// Claude ended the turn by itself — it was done, not cut off. The chat needs
/// the difference: a turn that finished normally with a to-do step left unticked
/// is the model's own sloppy bookkeeping, not work it abandoned (see
/// [agentTurnStalled]).
class ClaudeTurnCompleted extends ClaudeExecEvent {
  const ClaudeTurnCompleted();
}

/// Claude has answered, but work this turn started is still running — and the
/// turn is **not** over.
///
/// A `Workflow` or an `Agent` sent to the background returns at once, and
/// Claude Code ends the model's turn with a `result` line while the task runs
/// on. Measured on 2.1.247 (2026-08-27): the CLI then waits for the task,
/// delivers its notification as a new user message, starts a **second** turn
/// (a second `init` line, same session) and closes it with a second `result`.
/// Treating the first `result` as the end — which the app did — closed stdin
/// and killed the process five seconds into a workflow that had thirty minutes
/// to go, and the chat read "running in the background" for ever.
///
/// The same holds for a wake-up: Claude Code's own `/loop` is the model
/// booking `ScheduleWakeup` and ending its turn, and the CLI sleeping the delay
/// and starting the next turn itself. Measured the same day: under `-p` that
/// tick fires as long as the process is alive to sleep — so a turn with a
/// wake-up booked is not over either, until the model books none.
///
/// [pending] names what is still running or booked, for the log and the feed.
/// The parser holds the answer given so far and appends what each later turn
/// adds.
class ClaudeTurnWaiting extends ClaudeExecEvent {
  const ClaudeTurnWaiting(this.pending, {required this.reportsOnly});

  /// One line per task still running or tick still booked, as the CLI
  /// describes it.
  final List<String> pending;

  /// Nothing is running or booked: the only thing pending is the CLI's own
  /// turn on a task notification that landed after the model's last word.
  ///
  /// That turn is expected, not certain. Measured 2026-08-27 on 2.1.247: a
  /// notification the model went on working after is folded into that call
  /// and never answered separately, while one that arrived as the turn ended
  /// is queued and answered in a turn of its own (`init`, `result`). The
  /// parser tells the two apart by whether the model spoke again — and where
  /// it has read that wrong, the service gives the CLI [kClaudeReportGrace]
  /// to open the turn before it ends the wait itself, rather than holding a
  /// chat open for ever on a report that is not coming.
  final bool reportsOnly;
}

/// Claude Code has stopped, mid-turn, and won't go on until this is answered.
///
/// The request reaches the chat as the same [AgentPermission] Hermes raises over
/// ACP, so one card and one policy serve both agents. Answering happens through
/// [ClaudeExecRun.answerPermission]; the turn stays blocked until it does, and a
/// turn that ends with one outstanding leaves nobody to answer — the sender
/// clears it.
class ClaudePermissionRequested extends ClaudeExecEvent {
  const ClaudePermissionRequested(this.request);
  final AgentPermission request;
}
