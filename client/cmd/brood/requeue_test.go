package main

import "testing"

func TestRequeueIsSafeAfterProtocolCloseAndPreservesOrder(t *testing.T) {
	messages := make(chan protocolMessage)
	close(messages)
	backend := &backend{messages: messages}

	backend.requeue([]protocolMessage{{Index: 1}, {Index: 2}})
	backend.requeue([]protocolMessage{{Index: 0}})

	for _, want := range []int{0, 1, 2} {
		msg := waitForProtocol(backend)()
		envelope, ok := msg.(protocolEnvelopeMsg)
		if !ok || envelope.message.Index != want {
			t.Fatalf("requeued message = %#v, want index %d", msg, want)
		}
	}

	msg := waitForProtocol(backend)()
	envelope, ok := msg.(protocolEnvelopeMsg)
	if !ok || envelope.message.Type != "error" {
		t.Fatalf("closed backend result = %#v", msg)
	}
}
