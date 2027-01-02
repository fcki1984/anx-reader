part of 'model_transport.dart';

typedef _Invocation = ({
  String name,
  Object? id,
  ReaderTool? tool,
  Json args,
  String? refusal,
});
typedef _Outcome = ({
  Json result,
  Json receipt,
  bool error,
  AiFailure? failure
});

/// Each model response owns one ordered sequence of messages and tool calls.
/// Validate identities before dispatch. Invalid arguments can still receive a
/// paired error, whereas a duplicate ID would make the result ambiguous.
class _ToolDispatch {
  _ToolDispatch(this.tools, this.checkAccess, this.notify, this.finished,
      this.failed, this.recovered);
  final Map<String, ReaderTool> tools;
  final void Function() checkAccess;
  final void Function(List<Json>)? notify;
  final void Function(String, String?, int, int?)? finished;
  final void Function(String, Json, AiFailure)? failed;
  final void Function(String, Json)? recovered;
  final _ids = <String>{};
  final _steps = <Json>[];

  void _publish() => notify?.call(List.unmodifiable(_steps));

  int get length => _steps.length;

  // A Responses stream can finish one or more public messages before the
  // final response snapshot. Reconcile this prefix by position, never by
  // text equality alone (two distinct messages can be identical).
  void progress(int start, List<String> messages, {bool reset = false}) {
    // This is local display of an already received frame. A change to an
    // auxiliary model prevents its next request, not the current answer.
    // The route verifies the signed-in reader when emitting events.
    final entries = [
      for (final text in messages)
        if (assistantProgress(text) case final entry?) entry,
    ];
    if (!reset &&
        const DeepCollectionEquality().equals(_steps.sublist(start), entries))
      return;
    _steps.replaceRange(start, _steps.length, entries);
    _publish();
  }

  _Invocation parse(Object? item, String protocol) {
    if (item is! Json) throw AiFailure('tool_arguments');
    final gemini = protocol == 'gemini', responses = protocol == 'responses';
    if (responses && item['status'] != null && item['status'] != 'completed' ||
        gemini &&
            (item['willContinue'] == true || item['partialArgs'] != null)) {
      throw _incomplete;
    }
    final id = item[responses ? 'call_id' : 'id'];
    if ((id != null || !gemini) &&
        (id is! String || id.trim().isEmpty || !_ids.add(id))) {
      throw AiFailure('tool_id');
    }
    final fn = responses || gemini || protocol == 'anthropic'
        ? item
        : item['function'];
    final name = fn is Json ? fn['name'] : null;
    if (name is! String || name.trim().isEmpty)
      throw AiFailure('tool_arguments');
    final tool = tools[name];
    final raw = fn[gemini
        ? 'args'
        : protocol == 'anthropic'
            ? 'input'
            : 'arguments'];
    Object? parsed;
    try {
      // Gemini's FunctionCall may omit args for a parameterless call.
      // Keep missing required inputs and explicitly malformed values visible.
      if (gemini &&
          !item.containsKey('args') &&
          tool != null &&
          (tool.schema['required'] as List? ?? const []).isEmpty) {
        parsed = <String, dynamic>{};
      } else {
        parsed = raw is String ? jsonDecode(raw) : raw;
      }
    } on FormatException {
      // Preserve the original frame for the provider. Never reflect a parser
      // exception or the invalid input in the public receipt.
    }
    final args = parsed is Json ? parsed : <String, dynamic>{};
    final refusal = tool == null
        ? 'tool_denied'
        : parsed is! Json
            ? 'tool_input'
            : tool._outsideScope(name, args)
                ? 'tool_scope'
                : tool.run != null && !tool._validField(args)
                    ? 'tool_input'
                    : null;
    return (id: id, name: name, tool: tool, args: args, refusal: refusal);
  }

  Json _error(String status, AiFailure failure, ReaderTool? tool,
      {String? hint}) {
    final code = failure.code;
    final instruction = hint ??
        switch (code) {
          'tool_denied' => '请按本轮提供的工具名称选择可用能力，或继续处理其他部分。',
          'tool_scope' => '请核对目标是否在已授权范围内，其他独立操作仍可继续。',
          'tool_input' when tool?.run != null =>
            '请传入一个 JSON 对象，唯一字段为 ${tool!.field}，值为符合声明的非空字符串。',
          'tool_input' => '请对照参数声明检查字段和类型，修正后可继续调用。',
          'tool_calculator' => '请检查表达式并更正后重算。',
          _ => '本次调用未成功。可继续处理其他部分、修正请求或使用其他已授权工具。请说明未核实的部分，不得编造结果。',
        };
    return {'status': status, ...failure.details, 'instruction': instruction};
  }

  Future<_Outcome> run(_Invocation call, {bool track = true}) async {
    checkAccess();
    final (:name, :args, :tool, :refusal, id: _) = call;
    final index = _steps.length;
    if (refusal != null) {
      final result = _error('skipped', AiFailure(refusal), tool);
      final receipt = toolReceipt(name, 'skipped', result);
      _steps.add(receipt);
      _publish();
      return (result: result, receipt: receipt, error: true, failure: null);
    }
    _steps.add(toolReceipt(name, 'pending'));
    _publish();
    checkAccess();
    final elapsed = Stopwatch()..start();
    Json result;
    AiFailure? failure;
    final read = readOnlyQueryTools.contains(name);
    try {
      final input = read ? jsonDecode(jsonEncode(args)) as Json : args;
      result = await tool!.invoke(input);
      // A malformed result belongs to this invocation, not to the next
      // model request. Do not lose independent results while serializing.
      jsonEncode(result);
    } on ConversationConflict {
      rethrow;
    } on ServicesChanged {
      rethrow;
    } on http.RequestAbortedException {
      rethrow;
    } catch (error) {
      checkAccess();
      failure = error is AiFailure
          ? error
          : AiFailure(name == 'calculator'
              ? 'tool_calculator'
              : error is FormatException
                  ? 'tool_input'
                  : 'tool_failed');
      result = _error('failed', failure, tool,
          hint: error is ToolInputError ? error.message : null);
    }
    checkAccess();
    final rejected =
        name == 'render_visualization' && result['accepted'] == false;
    final error = rejected || failure != null;
    final receipt =
        _steps[index] = toolReceipt(name, error ? 'failed' : 'success', result);
    finished?.call(name, rejected ? 'tool_failed' : failure?.code,
        elapsed.elapsedMilliseconds, failure?.status);
    final outcome =
        (result: result, receipt: receipt, error: error, failure: failure);
    if (track) _trackQuery(call, outcome);
    _publish();
    return outcome;
  }

  void _trackQuery(_Invocation call, _Outcome outcome) {
    if (call.refusal != null || !readOnlyQueryTools.contains(call.name)) return;
    if (outcome.failure case final failure?) {
      failed?.call(call.name, call.args, failure);
    } else if (outcome.result['retrieval'] != 'none') {
      recovered?.call(call.name, call.args);
    }
  }

  /// Readers may run together. Draft proposals and visualizations accumulate
  /// per-answer state, so execute them in order between groups of reads.
  Future<List<_Outcome>> batch(
      List<_Invocation> calls, Map<int, List<String>> comments) async {
    void before(int index) {
      if (comments[index] case final messages?) progress(length, messages);
    }

    final output = <_Outcome>[];
    var start = 0;
    while (start < calls.length) {
      var end = start;
      while (end < calls.length &&
          (calls[end].refusal != null ||
              readOnlyQueryTools.contains(calls[end].name))) {
        end++;
      }
      if (end > start) {
        final pending = <Future<_Outcome>>[];
        for (var i = start; i < end; i++) {
          before(i);
          pending.add(run(calls[i], track: false));
        }
        final settled = await Future.wait(pending);
        checkAccess();
        // Keep replay order independent of the order in which the network
        // settles. A successful duplicate in this group resolves its peers.
        for (final (offset, outcome) in settled.indexed) {
          if (outcome.error) _trackQuery(calls[start + offset], outcome);
        }
        for (final (offset, outcome) in settled.indexed) {
          if (!outcome.error) _trackQuery(calls[start + offset], outcome);
        }
        output.addAll(settled);
        start = end;
      } else {
        before(start);
        output.add(await run(calls[start++]));
      }
    }
    before(calls.length);
    return output;
  }
}
