# Brood Agent Server

The Elixir/OTP backend for Brood Agent's terminal client. It supervises agent
conversations, provider integrations, durable local state, and MCP servers.

## Development

From this directory, fetch dependencies and run the test suite:

```bash
mix deps.get
mix test
```

For the complete terminal workflow, provider setup, and release instructions,
see the [repository README](../README.md).

## Admit one turn at a time in an isolated embedded server

A supervisor may need to pause new work while children finish and send reports. In a dedicated server, `Brood.Server.ManualTurns` makes each conversation wait for a separate decision before it handles peer reports. A standing goal reaching its budget and a user cancelling a turn keep their usual meaning in ordinary servers.

Use a fresh private state directory and one trusted controller process for one tree per VM. The embedding application must hold exclusive access to the directory for its lifetime. Do not point a shared daemon or a terminal at it. Start without the application running, set an absolute `BROOD_STATE_DIR`, disable the curator and built-in inference, and call `ManualTurns.install!(:new)` **before** starting the application. A recovered VM must use `:recover` with the original directory. Both start held.

```elixir
alias Brood.Server.{Agents, AgentWorker, ManualTurns}

Application.load(:brood_server)
Application.put_env(:brood_server, :curator, false)
Application.put_env(:brood_server, :default_inference, :forbidden)
:ok = ManualTurns.install!(:new)
{:ok, _} = Application.ensure_all_started(:brood_server)
{:ok, lead} = Agents.create()
{:ok, child} = Agents.spawn(lead.id, "Check the report")
worker = AgentWorker.conversation_pid(child)
{:ok, [request]} = ManualTurns.snapshot(worker)
true = request.sender == lead.id and request.text == "Check the report"

# After the supervisor has checked this assignment and authorized one attempt
controller = self()
# This permission lasts until the next pause or release. Each run still requires separate approval.
permission = ManualTurns.release()
:started = ManualTurns.run(worker, [request], permission, fn _messages, _drain ->
  send(controller, :operation_entered)
  {:ok, "Report checked"}
end)
receive do
  :operation_entered -> :ok = ManualTurns.pause()
after
  5_000 -> raise "Uncertain start. Reconcile before resuming."
end
```

If the controller exits, keep the entire instance quarantined. Stop the isolated VM after accounting for outstanding tasks and restart it with `:recover`. Do not transfer ownership inside the old VM.

Several previously admitted children can run concurrently. Each permission is reusable until revoked. The controller must track outstanding operations and enforce any concurrency limit itself.

The child can finish after the pause. Read its return at the parent using the same snapshot and run calls. For a sleeping conversation, `Agents.context(id)` loads the worker before you resolve its PID. A snapshot alone can come from disk. Compare **every** expected sender, report, notice ID and outstanding assignment before accepting a batch. A late report or a stale permission requires a new decision. Releasing alone does not start anything. This mode is for short, text-only peer assignments. User answers, vision input, goal messages and background notices can be recorded but are never consumed here. A peer attachment or mention context blocks the batch because ordinary peer projection would drop it. Keep those inputs and interactive questions out of the instance. If one arrives, stop and reconcile outside this API. There is no manual discard or question workflow.

Each admission scans the whole journal twice. There is no automatic compaction or context overflow retry. Bound the size of the tree and its history before starting.

The controller serializes permission changes and dispatch. `:started` means the task accepted the callback. Confirm its actual provider entry before reporting the hold as observed and account for outstanding work separately. A pause revokes the current permission across the VM. It does not kill an in-flight task. On `:uncertain`, process loss or a journal fault, reconcile the original receipts, committed messages, outstanding tasks and provider records before reauthorizing anything. A commit may precede a failed handoff. Never replay an uncertain effect automatically.

Use only a bounded callback that makes a single operation. Return `{:ok, text}` or `{:error, safe_message}` with nonblank UTF-8 strings safe for the transcript. For `{:ok, %{text: text}}` only the text is used. Record other fields such as usage separately. Any other return produces a generic failure without storing the unexpected value or retrying. If the callback crashes, returns an error or gives an invalid result, pause and reconcile the operation independently before continuing. A failure record does not establish that the operation had no effect. This API does not control provider-internal retries, tools, scheduled jobs, other services or another VM. A process identity check assumes trusted code in the same VM. The sender’s delivery acknowledgement only confirms acceptance into a mailbox. Verify the receiving journal independently. No network endpoint or terminal command is added.

In manual mode, `Conversation.deliver` refuses an absent or overloaded destination immediately. Ordinary servers keep their background retries. On refusal or a receiver error returned while saving a peer report, Brood blocks new admissions throughout this VM. The controller receives `{:manual_delivery_failed, recipient, sender, text, hops, attachments}`. The recipient is the requested target on refusal and the agent ID on a receiver error. Treat that message as private and volatile. A child settling does not prove delivery. Routing may fail before this API is called and a recipient may die after a cast was accepted. Keep the sender’s records until the receiving journal is verified. Account for all work already admitted, reconcile the failed report and restart in a fresh VM before releasing. The block survives a receiver restart but the notification and block do not survive VM loss. Always reconcile on recovery.

### Recover a committed input that never ran

A crash between saving a report and calling the provider can leave an empty peer queue. An empty queue tells you nothing about the external effect. Keep the instance held while you investigate.

1. Before dispatch, save the attempt, assignment revision, worker and ordered snapshot outside the conversation. On interruption, establish that the earlier task is gone and independently verify that its operation had **no effect**. If the outcome is unknown, stay held. If it already succeeded, reconcile that result.
2. Compare all original IDs, senders, contents and order with the receiving journal. With writes stopped, check `ConversationStore.strict_pending/1` and decode every line of the receiving file at `ConversationStore.path/1` in file order. Stop on malformed or incomplete input. Several commits can share one timestamp, so a timestamp cursor cannot identify a unique position. If everything is still pending, review the current batch normally. Stop on missing or partial commits, changed scope, unresolved deliveries or corrupt records.
3. If **all** reports were committed once, persist a fresh attempt ID and the decision authorizing it. Use `Conversation.enqueue/4` with a distinct reserved controller sender, a short instruction identifying the old and new attempts, assignment revision and original receipt IDs, and the lowest original hop limit. Do not resend the reports. On an uncertain enqueue, look up the new attempt ID in the journal. Never enqueue it twice.
4. Confirm the exact new pending batch. Release and run only after reconciling every arrival. In the callback verify the projected input still contains each original report once in order before performing any operation. On a mismatch refuse the operation and pause again.

The [recovery example](test/brood/manual_turns_test.exs) interrupts the handoff after commit and exercises this procedure with a local callback. This protocol depends on an independent record of effects and a trusted controller.
