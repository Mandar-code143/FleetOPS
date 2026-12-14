# Failure Scenarios

## Node power-off

1. Start with a healthy node.
2. Power off the VM.
3. Wait through the heartbeat threshold.
4. Confirm `offline` state and `NodeOffline` alert.
5. Power the VM back on.
6. Start the agent if systemd did not start it automatically.
7. Confirm recovery and alert resolution.

## Command timeout

Run a command with a deliberately unreachable or long-running unit in a lab node. Confirm the agent reports `timed_out` and the UI captures the final status without hanging forever.

## Duplicate result

Replay the same final result request twice. The second response must be successful but must not change the already-terminal command state.

## Concurrent polling

Send two simultaneous polling requests for the same node. Atomic claiming ensures each queued command is returned once.
