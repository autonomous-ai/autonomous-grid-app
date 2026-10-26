import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../mcp/grid_browser_tool_permission.dart';
import 'claude_exec_event.dart';
import 'claude_permission.dart';
import 'claude_stream_parser.dart';
import 'claude_task_list.dart';
import 'host_environment.dart';
import 'text_file.dart';

/// Thrown when a Claude Code turn can't even start (the binary won't launch).
class ClaudeExecException implements Exception {
  const ClaudeExecException(this.message, {this.retryable = true});

  final String message;

  /// Whether sending again could plausibly work. False for a machine that isn't
  /// set up: the same send fails the same way, so a retry only wastes the user's.
  final bool retryable;

  @override
  String toString() => 'ClaudeExecException: $message';
}

/// A single running Claude Code turn: its parsed events, a future that completes
/// when the process exits, and a kill switch.
///
/// Like Codex and unlike Hermes's persistent ACP session, each turn is its own
/// `claude -p` process that runs once and exits; continuity comes from resuming
/// the session, not from keeping the process alive.
class ClaudeExecRun {
  const ClaudeExecRun({
    required this.events,
    required this.done,
    required this.kill,
    required this.answerPermission,
    required this.answerQuestions,
    required this.steer,
  });

  final Stream<ClaudeExecEvent> events;
  final Future<void> done;
  final void Function() kill;

  /// Answer a [ClaudePermissionRequested] by the id it carried: an option id to
  /// allow, or null to refuse. The turn is stopped until this is called — and
  /// calling it twice, or for a request the turn has already moved past, does
  /// nothing.
  final void Function(Object id, String? optionId) answerPermission;

  /// Answer a [ClaudeQuestionsEvent] the turn is blocked on by the [requestId]
  /// it carried.
  ///
  /// The user's pick is delivered as the tool's own result: the turn is gated on
  /// the `AskUserQuestion` call, and the CLI reads an answer only from the
  /// request's result — not from a field added to its input, which the tool's
  /// schema strips (measured 2026-10-23 on 2.1.309: `answer`, `answers` and
  /// `humanAnswer` all landed as "The user did not answer the questions"). So
  /// the pick is handed back as the `deny` message the tool_result carries, and
  /// the model reads it and carries on. [declined] rather than an empty pick:
  /// waving the question away is a real no, not a blank.
  final void Function(String requestId, String message, {bool declined})
  answerQuestions;

  /// Hand the running turn something the user typed while it was working.
  ///
  /// Null back means Claude took it; anything else is the raw reason it didn't,
  /// for the caller to log. It does **not** interrupt: measured against
  /// `claude 2.1.183` on 2026-08-18, a `user` message written mid-turn is
  /// delivered at the next tool boundary and the model changes course inside
  /// the same turn — one `result`, not two — so the work already done is kept.
  /// Arriving after the turn's last tool call, it runs as the next turn in the
  /// same session instead — and the app is still reading, so that answer lands
  /// in the same reply rather than going nowhere.
  final Future<String?> Function(String text) steer;
}

/// Drives Claude Code as a chat agent over `claude -p`. Behind an interface so
/// the sender is tested against a fake that replays scripted turns.
abstract interface class ClaudeExecService {
  /// Run one turn. [resumeSessionId] continues an earlier conversation; null
  /// starts a fresh one. [workdir] is the folder the turn opens in, and
  /// [environment] carries the grid the answer comes from (see
  /// `claudeCodeEnv`). [mcpConfigPath] narrows the turn to the app's own
  /// connectors; null leaves it reading `~/.claude.json`. [chrome] hands the
  /// turn the browser tools of the Claude in Chrome extension. Throws
  /// [ClaudeExecException] if the process won't start.
  ///
  /// [dropEnvironment] names variables the child must **not** inherit. Adding to
  /// [environment] can't express that: the app's own process may already carry
  /// an `ANTHROPIC_*` (a developer running from a terminal that exported one),
  /// and a turn that has to reach Claude Code's own sign-in — the browser
  /// extension refuses any other — needs them gone rather than overwritten.
  ///
  /// [withoutServerWebTools] takes away [kClaudeServerWebTools] for a turn whose
  /// endpoint can't serve them.
  ///
  /// A null [model] names none, leaving the CLI on its own default — see
  /// [claudeExecArgs].
  ClaudeExecRun run({
    required String workdir,
    required String prompt,
    required String? model,
    required Map<String, String> environment,
    String? resumeSessionId,
    String? mcpConfigPath,
    bool chrome = false,
    bool withoutServerWebTools = false,
    Set<String> dropEnvironment = const {},
  });
}

/// How much of this computer a Claude Code turn may touch **before it asks**.
///
/// `default` is Claude Code's own gate: reading, searching and looking things up
/// run unattended; running a command or changing a file stops and asks. The
/// asking is what `--permission-prompt-tool` turns on — without it this mode is
/// a silent no, and with `bypassPermissions` (what shipped here until
/// 2026-08-18) there was no gate at all: Claude wrote files and ran commands
/// anywhere on this machine with nobody asked first, because `claude -p` was
/// driven one-shot and the app had no channel to answer on. It has one now (see
/// [kClaudePermissionPromptTool]), so the widest grant in the app is gone.
///
/// What the user chose in the composer is applied on top, by the same policy
/// that governs Hermes: `decideHermesPermission` answers the request itself for
/// look-don't-touch and full-access, and puts it to the user in between.
///
/// TODO(BE): a turn on the browser extension lane runs under this too, and the
/// browser it drives is the user's own — every site they are signed in to.
/// Claude Code's site-level permissions (managed inside the extension) are the
/// only gate there, and this app neither sets nor reads them.
const String kClaudePermissionMode = 'default';

// Removed 2026-08-04: `kClaudeToolSearchPrompt`, an `--append-system-prompt`
// telling the model its MCP tools were hidden behind `ToolSearch`.
//
// It was added on the finding that "Claude Code never puts MCP tools in the
// initial tool list", measured 2026-08-03 against a single server. **That
// finding does not hold for `claude 2.1.221`**: re-measured 2026-08-04, a turn
// whose servers reach `connected` carries their tools inline — 90 `mcp__github__*`
// entries in a 139-tool list, no lookup required.
//
// What the original session actually hit was the race [ClaudeTurnMcpConfig]
// fixes: with 27 servers configured, a connector's status at tool-list time is
// `pending` about as often as `connected`, and a `pending` server contributes
// nothing whether or not the model goes looking. The prompt could not have
// helped — there was no second place to look, only a server that had not
// finished its handshake — and left behind it a paragraph telling every model
// something untrue about its own tools.

/// Claude Code's two **server-side** web tools — the ones the model provider
/// runs, not the CLI, so they arrive at the endpoint as tool *types* the other
/// end has to recognise.
///
/// Anthropic's own API does. A relay translating Anthropic Messages into a grid
/// model's chat-completions has nothing to translate them into, and refuses the
/// whole request rather than the tool: `API Error: 400 Unsupported tool type:
/// web_search_20250305`, which fails the turn's step and tells the user nothing
/// they can act on.
///
/// `WebSearch` is the one measured (2026-08-17, a grid model over the relay).
/// `WebFetch` rides with it because it is the same kind of tool under the same
/// versioned naming (`web_fetch_…`), so a relay that can't serve one almost
/// certainly can't serve the other — and being wrong about it costs little,
/// since the `grid-web` skill Grid installs covers searching *and* reading a
/// page, and that is the route the agent takes instead.
const List<String> kClaudeServerWebTools = ['WebSearch', 'WebFetch'];

/// The skills bundled inside Claude Code that a chat turn switches off, as the
/// `skillOverrides` map `--settings` takes.
///
/// `claude-api` is why: a reference for Anthropic's own API that the Skill tool
/// loads **whole** — ~922 KB, about 230000 tokens, in one tool result. On a
/// model holding 262144 with 32000 reserved for the reply, that overflows by a
/// single token, and a brand-new chat fails on its first message before the
/// user has said anything long (autonomous-grid-app#16). It documents an API a
/// Grid chat never talks to.
///
/// **That one, not all of them.** Until 2026-08-27 the lane set
/// `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1` instead, which is all-or-nothing —
/// and `/loop` is a bundled skill, so the switch that kept `claude-api` out
/// also took away the one command that makes a chat tick on its own: a `/loop`
/// typed into the Messages lane reached the model as prose and ran once.
/// Measured on 2.1.247: with this override the `init` line lists `loop` and
/// not `claude-api`, and `/loop 1m …` books a session cron that fired every
/// minute for as long as the process was kept alive (see [ClaudeTurnWaiting]).
///
/// On the argv rather than in a settings file, and only on this lane: the
/// user's own `settings.json` — what the guide and "Set up for me" write — is
/// theirs, and so is the Claude Code in their terminal.
const Map<String, String> kClaudeSkillOverrides = {'claude-api': 'off'};

/// [kClaudeSkillOverrides] as the JSON `--settings` reads. A constant rather
/// than an encode at call time so the argv stays a pure function of its
/// arguments — and so a test can read the exact string the CLI will.
const String kClaudeTurnSettings = '{"skillOverrides":{"claude-api":"off"}}';

/// Claude Code's own schedulers, taken away on every turn: none of them can
/// work here, and they fail by *succeeding*.
///
/// `CronCreate` keeps the job in the memory of the process that created it and
/// says so — "session-only, dies when Claude exits". In a REPL that is a fair
/// deal. Here a turn is a `claude -p` that exits the moment the answer is
/// finished, so on 2026-08-19 a user was told two jobs would scan every 30
/// minutes for seven days and both were gone twelve seconds later, with the
/// transcript ending at the message that promised them.
///
/// `ScheduleWakeup` is the same trap wearing the word the user actually says.
/// Taking only the cron tools away on 2026-08-19 left it as the nearest thing
/// to hand, and the next morning it was reached for twice inside eight minutes
/// — 09:22 booking a wake-up for 10:23, 09:29 booking one for 10:30, each into
/// a process that had exited by 09:22:57 and 09:29:43. Both turns ended by
/// telling the user the loop was on.
///
/// Removing the tools was what stopped the answer depending on which agent
/// replied: left available, the nearest-to-hand answer is the one that quietly
/// does nothing.
///
/// **Taken away on the terminal lane only, since 2026-08-27.** The `-p` lane
/// stopped passing them in `d6a185c5`, and the trap above is closed there the
/// same day: a turn that books a wake-up or a cron job is not ended at its
/// `result` any more — the process stays alive to sleep, the tick fires
/// (`command_lifecycle`, then a second `init`), and the chat reads on. See
/// [ClaudeTurnWaiting]. The parser still needs these names to know which
/// calls to watch for.
const List<String> kClaudeSessionSchedulerTools = [
  'CronCreate',
  'CronDelete',
  'CronList',
  'ScheduleWakeup',
];

/// The argv for one turn: a fresh `claude -p`, or `--resume <id>` to continue a
/// session.
///
/// Pure, and unit-tested, because the failure mode is silent: a mistyped flag
/// looks exactly like a model that wouldn't answer.
///
/// - `--output-format stream-json` with `--verbose` is the only combination that
///   emits events at all; `--include-partial-messages` adds the text deltas that
///   let the answer stream into the bubble instead of landing in one lump.
/// - `--model` is passed even though the environment already names one: the
///   chat's picker is the user's live choice, and a flag beats a file nobody can
///   see.
/// - The prompt goes on **stdin**, not in argv, so a long replayed history can't
///   overflow an argv limit — and as JSON (`--input-format stream-json`) rather
///   than plain text, because the same pipe carries this app's answers to
///   `--permission-prompt-tool`. Text-mode stdin is one-way, and one-way stdin
///   is why every turn used to run with nobody asked first.
/// - `--mcp-config` with `--strict-mcp-config` narrows the turn to the app's own
///   connectors. See [ClaudeTurnMcpConfig] for why, and why [mcpConfigPath] is
///   nullable: a path that doesn't exist aborts the turn outright, so a failed
///   write must drop **both** flags rather than pass a broken one.
/// - `--chrome` adds the Claude in Chrome extension's browser tools. Off by
///   default because it is only ever right for one lane: the flag costs context
///   on every turn that carries it, and a turn holding the relay's credentials
///   cannot use the extension at all (see [ClaudeBrowserLane]).
/// - `--settings` carries [kClaudeTurnSettings]: one bundled skill off, the
///   rest — `/loop` among them — left exactly as the CLI ships them.
/// - `--disallowedTools` takes away the web tools a grid model can't serve —
///   see [withoutServerWebTools] — and nothing else: the session-only
///   schedulers ([kClaudeSessionSchedulerTools]) were let back in on this lane
///   on 2026-08-27 (`d6a185c5`), and the flag goes with them when there is
///   nothing to name, because a bare `--disallowedTools` is a list the CLI has
///   to read as empty. It is **variadic**: it swallows every following token
///   until the next `--flag`, which is safe here because the prompt goes on
///   stdin and this argv carries no positionals — and stays safe only as long
///   as that holds.
/// - **A null [model] passes no `--model` at all**, which is not the same as
///   passing an empty one: the CLI then answers on whatever the user's own
///   `claude` is set to, out of the account it is signed in with. That is the
///   whole of the subscription lane (`kSubscriptionModelId`) — there is no id to
///   name, because the choice was to answer off the grid.
List<String> claudeExecArgs({
  required String? model,
  String? resumeSessionId,
  String? mcpConfigPath,
  bool chrome = false,
  bool withoutServerWebTools = false,
}) => [
  '-p',
  '--input-format',
  'stream-json',
  '--output-format',
  'stream-json',
  '--include-partial-messages',
  '--verbose',
  '--permission-mode',
  kClaudePermissionMode,
  '--permission-prompt-tool',
  kClaudePermissionPromptTool,
  if (model != null) ...['--model', model],
  '--settings',
  kClaudeTurnSettings,
  if (chrome) '--chrome',
  if (withoutServerWebTools) ...['--disallowedTools', ...kClaudeServerWebTools],
  if (mcpConfigPath != null) ...[
    '--mcp-config',
    mcpConfigPath,
    '--strict-mcp-config',
  ],
  if (resumeSessionId != null) ...['--resume', resumeSessionId],
];

/// The environment one Claude Code turn runs in: what every agent Grid spawns
/// inherits ([HostEnvironment.agentEnvironment]), with this turn's own
/// [environment] over it, and then [dropEnvironment] taken back out.
///
/// Pure, and unit-tested, for the same reason [claudeExecArgs] is: a variable
/// that never reaches the turn fails silently, because nothing on either side
/// treats a missing one as an error.
///
/// The removal runs **last**, so a name the turn must not carry is gone whether
/// it came from this process or from the turn's own map — which is the point on
/// the extension lane, where the relay's credentials must not be present at all.
Map<String, String> claudeExecEnvironment({
  Map<String, String> environment = const {},
  Set<String> dropEnvironment = const {},
}) =>
    {...HostEnvironment.agentEnvironment(), ...environment}
      ..removeWhere((name, _) => dropEnvironment.contains(name));

/// How long a finished turn's process is given to exit on its own.
///
/// A turn is a `claude -p` that should end with its answer, and the app closes
/// stdin to let it — once the answer really is the end: a `result` that leaves
/// background work running ([ClaudeTurnWaiting]) closes nothing, because the
/// CLI has a second turn to run when that work comes back. One that stays is holding something the app has already shut
/// the door on — a `persistent` monitor is how this happens (see
/// [claudeToolRefusal]) — and it stays for good: 2h02m and 684 MB of resident
/// memory on 2026-08-20, waking to ask permissions on a pipe with nobody at the
/// other end and being told "Stream closed" every time.
///
/// Five seconds is room to flush and exit, and not room to stay the night.
const Duration kClaudeExitGrace = Duration(seconds: 5);

/// How long a turn waiting on nothing but a task report is given for the CLI
/// to open the turn that carries it (`init`) before the wait is ended anyway.
///
/// See [ClaudeTurnWaiting.reportsOnly]: the CLI starts that turn at once when
/// it starts it at all, so twenty seconds is not a deadline it can miss for
/// being slow — it is the width of the parser's mistake, when the model had in
/// fact already read the notification and there is no turn coming.
const Duration kClaudeReportGrace = Duration(seconds: 20);

/// Real implementation: spawns `claude -p`, feeds the prompt on stdin, and turns
/// its JSONL into [ClaudeExecEvent]s.
class ClaudeExecServiceImpl implements ClaudeExecService {
  const ClaudeExecServiceImpl(this._path);

  final String _path;

  @override
  ClaudeExecRun run({
    required String workdir,
    required String prompt,
    required String? model,
    required Map<String, String> environment,
    String? resumeSessionId,
    String? mcpConfigPath,
    bool chrome = false,
    bool withoutServerWebTools = false,
    Set<String> dropEnvironment = const {},
  }) => _ClaudeExecTurn(
    path: _path,
    workdir: workdir,
    prompt: prompt,
    model: model,
    environment: environment,
    resumeSessionId: resumeSessionId,
    mcpConfigPath: mcpConfigPath,
    chrome: chrome,
    withoutServerWebTools: withoutServerWebTools,
    dropEnvironment: dropEnvironment,
  ).start();
}

class _ClaudeExecTurn {
  _ClaudeExecTurn({
    required this.path,
    required this.workdir,
    required this.prompt,
    required this.model,
    required this.environment,
    required this.resumeSessionId,
    required this.mcpConfigPath,
    required this.chrome,
    required this.withoutServerWebTools,
    required this.dropEnvironment,
  });

  final String path;
  final String workdir;
  final String prompt;
  final String? model;
  final Map<String, String> environment;
  final String? resumeSessionId;
  final String? mcpConfigPath;
  final bool chrome;
  final bool withoutServerWebTools;
  final Set<String> dropEnvironment;

  final _events = StreamController<ClaudeExecEvent>();
  final _done = Completer<void>();
  final _parser = ClaudeStreamParser();

  Process? _process;
  IOSink? _stdin;
  var _inputClosed = false;
  var _killed = false;

  /// Counts down [kClaudeExitGrace] once the turn has ended, and stops a
  /// process that has not gone by itself.
  Timer? _exitGrace;

  /// Counts down [kClaudeReportGrace] while the turn waits on a task report
  /// alone, and ends the wait if no turn opens to carry it.
  Timer? _reportGrace;

  /// The tool input of every permission request still waiting on an answer, by
  /// the id it arrived with. Kept because a yes has to echo the input back, and
  /// dropped as soon as one is answered — so a second answer to the same request
  /// (a card clicked as the turn ends) writes nothing.
  final _pending = <Object, Map<String, Object?>>{};

  /// The input of every blocked `AskUserQuestion` still waiting on a pick, by
  /// the id of the `can_use_tool` request it arrived with. Kept so the answer
  /// can be delivered on the original input; dropped once answered.
  final _askPending = <String, Map<String, Object?>>{};

  /// The last few stderr lines, to quote back when the process dies before it
  /// says anything useful on stdout.
  final _stderr = <String>[];
  static const _stderrKept = 20;

  /// Whether the turn said anything on stdout — an answer or its own failure.
  /// When it didn't, stderr is the only account of what happened, so the exit
  /// carries it back instead of leaving the chat with "no answer" and no reason.
  var _spoke = false;

  /// Whether the turn has already reported how it ended, so the exit below adds
  /// neither a second verdict nor one that contradicts the first.
  var _failed = false;
  var _completed = false;

  ClaudeExecRun start() {
    // Read alongside the spawn rather than after it, and handed to the parser
    // before its first line: this turn's task updates can name tasks an earlier
    // turn made. See `claude_task_list.dart`.
    final inherited = _inheritedTasks();
    Process.start(
          path,
          claudeExecArgs(
            model: model,
            resumeSessionId: resumeSessionId,
            mcpConfigPath: mcpConfigPath,
            chrome: chrome,
            withoutServerWebTools: withoutServerWebTools,
          ),
          workingDirectory: workdir,
          environment: claudeExecEnvironment(
            environment: environment,
            dropEnvironment: dropEnvironment,
          ),
        )
        .then((process) async {
          _parser.inherit(await inherited);
          _onStarted(process);
        })
        .catchError(_onStartError);
    return ClaudeExecRun(
      events: _events.stream,
      done: _done.future,
      kill: kill,
      answerPermission: answerPermission,
      answerQuestions: answerQuestions,
      steer: steer,
    );
  }

  /// The task list this session's earlier turns left, as the CLI keeps it —
  /// nothing on a first turn, whose session has none yet.
  Future<List<ClaudeTask>> _inheritedTasks() async {
    final session = resumeSessionId;
    if (session == null) return const [];
    // The environment the child is given, since that is what decides where
    // the CLI keeps the list.
    final env = claudeExecEnvironment(
      environment: environment,
      dropEnvironment: dropEnvironment,
    );
    final dir = claudeTaskListDir(
      configDir: claudeConfigDir(env),
      listId: claudeTaskListId(env, session),
    );
    return claudeTasksToCarry(await readClaudeTaskList(dir));
  }

  void _onStarted(Process process) {
    if (_killed) {
      process.kill();
      return;
    }
    _process = process;
    _stdin = process.stdin;
    // The handshake the CLI's own SDK opens with, then the turn's prompt. stdin
    // stays **open** afterwards: it is the only way back to a turn that stops to
    // ask, and closing it here is what made every turn one-way.
    _send(claudeInitializeRequest());
    _send(claudeUserMessage(prompt));

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onStderr);

    process.exitCode.then(_onExit);
  }

  void _onStartError(Object error) {
    final message = error is ProcessException ? error.message : '$error';
    if (!_events.isClosed) {
      _events.addError(
        ClaudeExecException('Claude Code could not start: $message'),
      );
    }
    _finish();
  }

  void _onStderr(String line) {
    if (line.trim().isEmpty) return;
    _stderr.add(line);
    if (_stderr.length > _stderrKept) _stderr.removeAt(0);
  }

  void _onLine(String line) {
    if (_events.isClosed) return;
    final decoded = _tryDecode(line);
    if (decoded == null) return;
    if (_readControl(decoded)) return;
    for (final event in _parser.read(decoded)) {
      _note(event);
      _events.add(event);
    }
  }

  /// The control channel — everything that isn't the turn talking.
  ///
  /// A `can_use_tool` request stops the turn dead until it is answered, so it
  /// goes straight to the chat. The rest (the reply to our own handshake, a
  /// request the CLI cancelled, a subtype a later build adds) is swallowed:
  /// returning true keeps it away from the stream parser, which reads content,
  /// not protocol.
  bool _readControl(Map<String, dynamic> decoded) {
    final type = decoded['type'];
    if (type is! String || !type.startsWith('control_')) return false;

    // A blocked `AskUserQuestion` is a question to put to the user, not a
    // permission to decide — and it is the one `can_use_tool` that must never
    // be auto-answered by the app's permission policy. Under `claude -p` the CLI
    // used to answer it itself ("The user did not answer the questions"); since
    // 2.1.309 it is gated, so the turn waits. Handing it to [decideAgentPermission]
    // would let the composer's mode answer for the user (and, in `full`, approve
    // it unseen) — the exact "it picked for me" bug. So it goes out as a
    // [ClaudeQuestionsEvent] and waits for a real pick.
    if (claudePermissionTool(decoded) == kClaudeAskUserTool) {
      // Readable: put it to the user and hold the turn on a real pick.
      if (claudeAskQuestion(decoded) case final asked?) {
        _askPending[asked.id] = asked.input;
        _events.add(ClaudeQuestionsEvent(asked.questions, requestId: asked.id));
      } else {
        // Nothing answerable to ask about — refuse rather than let the policy
        // auto-decide, so the model carries on instead of waiting on a dead gate.
        _send(
          claudePermissionResponse(
            requestId: '${decoded['request_id'] ?? ''}',
            optionId: kRefuseOption,
            denyMessage: kClaudeAskRefused,
          ),
        );
      }
      return true;
    }

    final request = parseClaudePermission(decoded, readBefore: readTextFileNow);
    if (request == null) return true;
    final input = claudePermissionInput(decoded);
    // Answered here rather than put to the user: a yes would not make it work,
    // so the card would be theatre and the no is the honest answer — with the
    // reason, so the model can take the route that does work.
    final tool = claudePermissionTool(decoded);
    // Looking at the page is free, the way reading a file is. Asked about, a
    // search — navigate, snapshot, type, snapshot, read — would put five cards
    // in front of the user for one instruction, and three of them about a tool
    // that changes nothing. See [gridBrowserToolReadsOnly].
    if (gridBrowserToolReadsOnly(tool)) {
      _send(
        claudePermissionResponse(
          requestId: '${request.id}',
          optionId: kAllowOnceOption,
          input: input,
        ),
      );
      return true;
    }
    final refusal = claudeToolRefusal(tool, input);
    if (refusal != null) {
      _send(
        claudePermissionResponse(
          requestId: '${request.id}',
          optionId: kRefuseOption,
          denyMessage: refusal,
        ),
      );
      return true;
    }
    _pending[request.id] = input;
    _events.add(ClaudePermissionRequested(request));
    return true;
  }

  /// Answer a request the turn is blocked on. Unknown id: already answered, or
  /// belonged to a turn that has since ended — either way there is nobody left
  /// waiting, so this says nothing rather than writing to a dead pipe.
  void answerPermission(Object id, String? optionId) {
    final input = _pending.remove(id);
    if (input == null) return;
    _send(
      claudePermissionResponse(
        requestId: '$id',
        optionId: optionId,
        input: input,
      ),
    );
  }

  /// Answer a blocked `AskUserQuestion` — [message] is what the user chose, or
  /// the declarative no when they waved it away.
  ///
  /// The answer is delivered as the `deny` message of the request, because that
  /// is the only channel that reaches the model: the `AskUserQuestion` input
  /// schema strips any field added to `updatedInput` (measured 2026-10-23 on
  /// 2.1.309 — `answer`, `answers` and `humanAnswer` all landed as "The user
  /// did not answer the questions"). The tool's result then carries the pick as
  /// prose the model reads and carries on from. Unknown id (already answered, or
  /// a turn that has since ended): nothing is waiting, so this says nothing.
  void answerQuestions(
    String requestId,
    String message, {
    bool declined = false,
  }) {
    if (_askPending.remove(requestId) == null) return;
    _send(
      claudePermissionResponse(
        requestId: requestId,
        optionId: kRefuseOption,
        denyMessage: declined
            ? kClaudeAskRefused
            : 'The user answered: $message',
      ),
    );
  }

  /// Put a message in front of the model without stopping the turn — the same
  /// envelope the turn was opened with, on the stdin it is still listening to.
  ///
  /// The one thing that can refuse it is a turn that has already ended: the
  /// answer landing closes stdin ([_endInput]), and writing to a dead pipe would
  /// lose the message rather than queue it.
  Future<String?> steer(String text) async {
    if (text.trim().isEmpty) return 'Nothing to send.';
    if (_inputClosed) return 'The turn had already finished.';
    _send(claudeUserMessage(text));
    return _inputClosed ? 'Claude Code stopped reading its input.' : null;
  }

  void _send(Map<String, Object?> message) {
    if (_inputClosed) return;
    try {
      _stdin?.writeln(jsonEncode(message));
    } on StateError {
      // The process died between the check and the write; its exit is already
      // on its way through [_onExit] and carries the real account.
      _inputClosed = true;
    }
  }

  /// Let the process go. With stdin held open it would sit waiting for another
  /// message long after the answer landed, so the turn's own ending closes it —
  /// and [kClaudeExitGrace] later, so does the process if it is still there.
  void _endInput() {
    if (_inputClosed) return;
    _inputClosed = true;
    _pending.clear();
    _askPending.clear();
    try {
      _stdin?.close();
    } on StateError {
      // Already gone.
    }
    if (_killed) return;
    _exitGrace = Timer(kClaudeExitGrace, _stopIfStillRunning);
  }

  /// No turn came to carry the report the wait was for: the model had read it
  /// inside the turn that ended. End the wait as the parser would have, so the
  /// chat gets its completed turn and the process its exit.
  void _giveUpWaiting() {
    if (_done.isCompleted || _events.isClosed) return;
    for (final event in _parser.giveUpWaiting()) {
      _note(event);
      _events.add(event);
    }
  }

  /// Stop a process that outlived the turn it was started for.
  ///
  /// Nothing is reported: the turn has already ended and said how, and a second
  /// verdict on a finished turn would be news about the app's own bookkeeping,
  /// not about the work. [_killed] is set first so the exit below reads as ours
  /// rather than as a turn that died without a word.
  void _stopIfStillRunning() {
    if (_process == null || _done.isCompleted) return;
    _killed = true;
    _process?.kill();
    _finish();
  }

  /// Remember what the turn has told us, for the exit path below.
  void _note(ClaudeExecEvent event) {
    switch (event) {
      case ClaudeMessageEvent():
        _spoke = true;
      case ClaudeTurnFailed():
        _spoke = true;
        _failed = true;
        _endInput();
      case ClaudeTurnCompleted():
        _completed = true;
        _endInput();
      // The answer is in but the turn is not over: stdin stays open and the
      // exit grace stays unarmed, or the background work the model just
      // announced is killed five seconds later — see [ClaudeTurnWaiting].
      case ClaudeTurnWaiting(:final reportsOnly):
        _reportGrace?.cancel();
        if (reportsOnly) {
          _reportGrace = Timer(kClaudeReportGrace, _giveUpWaiting);
        }
      // The next turn opening — the one a report or a tick was waited on for.
      case ClaudeSessionStarted():
        _reportGrace?.cancel();
      // A step, a plan, a file about to be written, the session id: work in
      // progress, not a word on how the turn ends.
      default:
    }
  }

  /// A turn that dies without a word on stdout — a config Claude won't load, a
  /// crash, a killed process — would otherwise reach the chat as "no answer",
  /// with the reason sitting unread in [_stderr]. Hand that reason over instead.
  void _onExit(int code) {
    if (_killed || _events.isClosed) {
      _finish();
      return;
    }
    if (code == 0 && !_failed && !_completed) {
      _events.add(const ClaudeTurnCompleted());
    } else if (!_spoke && code != 0) {
      final tail = _stderr.join('\n').trim();
      _events.add(
        ClaudeTurnFailed(
          tail.isEmpty ? 'Claude Code exited with code $code.' : tail,
        ),
      );
    }
    _finish();
  }

  void kill() {
    _killed = true;
    _endInput();
    _process?.kill();
    _finish();
  }

  void _finish() {
    _exitGrace?.cancel();
    _reportGrace?.cancel();
    _pending.clear();
    _askPending.clear();
    if (_done.isCompleted) return;
    _done.complete();
    if (!_events.isClosed) _events.close();
  }
}

Map<String, dynamic>? _tryDecode(String line) {
  if (line.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(line);
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}
