package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net"
	"strconv"
	"strings"
	"testing"
)

func TestMCPBridgeAdvertisesOnlyElixirReplAndForwardsEvaluation(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()

	backendDone := make(chan struct{})
	go func() {
		defer close(backendDone)
		connection, acceptErr := listener.Accept()
		if acceptErr != nil {
			return
		}
		defer connection.Close()
		line, readErr := bufio.NewReader(connection).ReadBytes('\n')
		if readErr != nil {
			return
		}
		var request bridgeEvalRequest
		if json.Unmarshal(line, &request) != nil {
			return
		}
		if request.Token != "secret" || request.AgentID != "agent-1" || request.Code != "1 + 1" {
			return
		}
		_ = json.NewEncoder(connection).Encode(bridgeEvalResponse{ID: request.ID, Status: "success", Output: "2"})
	}()

	port := listener.Addr().(*net.TCPAddr).Port
	input := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"elixir_repl","arguments":{"code":"1 + 1","description":"Calculating"}}}`,
	}, "\n") + "\n"

	var output bytes.Buffer
	code := runMCPBridge(
		[]string{"127.0.0.1", strconv.Itoa(port), "secret", "agent-1"},
		strings.NewReader(input),
		&output,
	)
	if code != 0 {
		t.Fatalf("exit = %d, output = %s", code, output.String())
	}
	<-backendDone

	lines := strings.Split(strings.TrimSpace(output.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("responses = %d, want 3: %s", len(lines), output.String())
	}
	var listed struct {
		Result struct {
			Tools []struct {
				Name string         `json:"name"`
				Meta map[string]any `json:"_meta"`
			} `json:"tools"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(lines[1]), &listed); err != nil {
		t.Fatal(err)
	}
	if len(listed.Result.Tools) != 1 || listed.Result.Tools[0].Name != "elixir_repl" {
		t.Fatalf("tools = %#v", listed.Result.Tools)
	}
	if alwaysLoad, _ := listed.Result.Tools[0].Meta["antigravity/alwaysLoad"].(bool); !alwaysLoad {
		t.Fatalf("expected _meta.antigravity/alwaysLoad=true, got %#v", listed.Result.Tools[0].Meta)
	}
	// Serialized property order is part of the contract: description precedes
	// code so models stream the friendly progress phrase before the source.
	schema := lines[1]
	descAt := strings.Index(schema, `"description":{"type"`)
	codeAt := strings.Index(schema, `"code":{"type"`)
	if descAt < 0 || codeAt < 0 || descAt > codeAt {
		t.Fatalf("schema should declare description before code: %s", schema)
	}

	var called struct {
		Result struct {
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
			IsError bool `json:"isError"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(lines[2]), &called); err != nil {
		t.Fatal(err)
	}
	if called.Result.IsError || len(called.Result.Content) != 1 || called.Result.Content[0].Text != "2" {
		t.Fatalf("tool result = %#v", called.Result)
	}
}

func TestMCPBridgeRejectsInvalidStartupArguments(t *testing.T) {
	var output bytes.Buffer
	if code := runMCPBridge(nil, strings.NewReader(""), &output); code != 2 {
		t.Fatalf("exit = %d, want 2", code)
	}
	if !strings.Contains(output.String(), "invalid Brood Agent MCP bridge arguments") {
		t.Fatalf("output = %q", output.String())
	}
}

// A stale or misframed backend line must not poison ID correlation for the
// rest of the session: eval skips non-matching frames and resynchronizes on
// the reply that carries its request ID.
func TestMCPBridgeEvalResyncsAcrossStaleFrames(t *testing.T) {
	server, client := net.Pipe()
	defer server.Close()
	go func() {
		reader := bufio.NewReader(server)
		if _, err := reader.ReadBytes('\n'); err != nil {
			return
		}
		// One garbage chunk (a misframed oversized line), one stale null-ID
		// error frame, one stale earlier-ID frame, then the real reply.
		server.Write([]byte("this is not json\n"))
		_ = json.NewEncoder(server).Encode(bridgeEvalResponse{ID: 0, Status: "failure", Output: "invalid bridge request"})
		_ = json.NewEncoder(server).Encode(bridgeEvalResponse{ID: -3, Status: "failure", Output: "late"})
		_ = json.NewEncoder(server).Encode(bridgeEvalResponse{ID: 1, Status: "success", Output: "2"})
	}()

	bridge := &mcpBridgeServer{backend: client, backendIn: bufio.NewReader(client), token: "secret", agentID: "agent-1"}
	response, err := bridge.eval("1 + 1", "Calculating")
	if err != nil {
		t.Fatalf("eval error: %v", err)
	}
	if response.Status != "success" || response.Output != "2" {
		t.Fatalf("response = %+v", response)
	}
}

// A backend that never answers with the request ID must fail after a bounded
// number of frames instead of looping forever.
func TestMCPBridgeEvalBoundsFrameSkipping(t *testing.T) {
	server, client := net.Pipe()
	defer server.Close()
	go func() {
		reader := bufio.NewReader(server)
		if _, err := reader.ReadBytes('\n'); err != nil {
			return
		}
		for i := 0; i < 80; i++ {
			_ = json.NewEncoder(server).Encode(bridgeEvalResponse{ID: 0, Status: "failure", Output: "garbage"})
		}
	}()

	bridge := &mcpBridgeServer{backend: client, backendIn: bufio.NewReader(client), token: "secret", agentID: "agent-1"}
	if _, err := bridge.eval("1 + 1", "Calculating"); err == nil {
		t.Fatal("expected bounded-skip failure, got success")
	}
}

func TestMCPBridgeRejectsMissingOrBlankDescriptionWithoutCallingBackend(t *testing.T) {
	var backendWrites bytes.Buffer
	bridge := &mcpBridgeServer{
		backend:   &backendWrites,
		backendIn: bufio.NewReader(strings.NewReader("")),
		token:     "secret",
		agentID:   "agent-1",
	}

	for _, rawParams := range []string{
		`{"name":"elixir_repl","arguments":{"code":"1 + 1"}}`,
		`{"name":"elixir_repl","arguments":{"code":"1 + 1","description":"   "}}`,
	} {
		resp := bridge.handle(mcpRequest{
			JSONRPC: "2.0",
			ID:      json.RawMessage("1"),
			Method:  "tools/call",
			Params:  json.RawMessage(rawParams),
		})
		if resp.Error != nil {
			t.Fatalf("unexpected protocol error for %s: %+v", rawParams, resp.Error)
		}
		result, ok := resp.Result.(map[string]any)
		if !ok {
			t.Fatalf("unexpected result type %T", resp.Result)
		}
		if isErr, _ := result["isError"].(bool); !isErr {
			t.Fatalf("expected isError=true for %s, got %+v", rawParams, result)
		}
	}

	if backendWrites.Len() != 0 {
		t.Fatalf("expected backend not to be called, wrote %q", backendWrites.String())
	}
}
