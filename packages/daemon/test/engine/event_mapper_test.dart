@TestOn('vm')
library;

import 'package:speeddial_daemon/src/acp/acp_types.dart';
import 'package:speeddial_daemon/src/engine/event_mapper.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('maps ACP tool call statuses including failed and cancelled', () {
    expect(toolCallStatusFromAcp('pending'), ToolCallStatus.pending);
    expect(toolCallStatusFromAcp('in_progress'), ToolCallStatus.running);
    expect(toolCallStatusFromAcp('completed'), ToolCallStatus.completed);
    expect(toolCallStatusFromAcp('failed'), ToolCallStatus.failed);
    expect(toolCallStatusFromAcp('cancelled'), ToolCallStatus.failed);
    expect(toolCallStatusFromAcp('unknown'), ToolCallStatus.pending);
  });

  test('failed ACP tool_call_update settles and retains terminal output', () {
    final ToolCall initial = toolCallFromAcp(
      AcpToolCallData.fromJson(<String, Object?>{
        'toolCallId': 'call-1',
        'title': 'Run tests',
        'kind': 'execute',
        'status': 'in_progress',
        'rawInput': <String, Object?>{'command': 'false'},
      }),
    );

    final ToolCall merged = mergeToolCallUpdate(
      initial,
      AcpToolCallUpdate.fromJson(<String, Object?>{
        'sessionUpdate': 'tool_call_update',
        'toolCallId': 'call-1',
        'status': 'failed',
        'content': <Object?>[
          <String, Object?>{
            'type': 'content',
            'content': <String, Object?>{
              'type': 'text',
              'text': 'command exited with status 1',
            },
          },
        ],
      }),
    );

    final ToolCall emitted = trimToolCallUpdateForEmit(merged);
    expect(emitted.status, ToolCallStatus.failed);
    expect(emitted.content, hasLength(1));
    expect(
      (emitted.content.single as ToolCallText).text,
      'command exited with status 1',
    );
    expect(emitted.rawInput, <String, Object?>{'command': 'false'});
  });
}
