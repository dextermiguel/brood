package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
)

const mcpProtocolVersion = "2024-11-05"

type mcpRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type mcpResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *mcpError       `json:"error,omitempty"`
}

type mcpError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type bridgeEvalRequest struct {
	ID          int    `json:"id"`
	Token       string `json:"token"`
	AgentID     string `json:"agent_id"`
	Code        string `json:"code"`
	Description string `json:"description"`
}

type bridgeEvalResponse struct {
	ID          int                    `json:"id"`
	Status      string                 `json:"status"`
	Output      string                 `json:"output"`
	Attachments []bridgeEvalAttachment `json:"attachments"`
}

type bridgeEvalAttachment struct {
	MediaType string `json:"media_type"`
	Data      string `json:"data"`
	Path      string `json:"path"`
	SHA256    string `json:"sha256"`
}

type mcpToolCallParams struct {
	Name      string `json:"name"`
	Arguments struct {
		Code        string `json:"code"`
		Description string `json:"description"`
	} `json:"arguments"`
}

func runMCPBridge(arguments []string, stdin io.Reader, stdout io.Writer) int {
	if len(arguments) != 4 {
		fmt.Fprintln(stdout, `{"jsonrpc":"2.0","error":{"code":-32602,"message":"invalid Brood Agent MCP bridge arguments"}}`)
		return 2
	}

	host, portText, token, agentID := arguments[0], arguments[1], arguments[2], arguments[3]
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 {
		fmt.Fprintln(stdout, `{"jsonrpc":"2.0","error":{"code":-32602,"message":"invalid Brood Agent MCP bridge port"}}`)
		return 2
	}

	connection, err := net.Dial("tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		fmt.Fprintf(stdout, "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32000,\"message\":%q}}\n", "could not connect to Brood Agent: "+err.Error())
		return 1
	}
	defer connection.Close()

	server := &mcpBridgeServer{
		backend:   connection,
		backendIn: bufio.NewReader(connection),
		token:     token,
		agentID:   agentID,
	}

	if err := server.serve(stdin, stdout); err != nil {
		return 1
	}
	return 0
}

type mcpBridgeServer struct {
	backend   io.Writer
	backendIn *bufio.Reader
	token     string
	agentID   string
	nextID    int
}

func (s *mcpBridgeServer) serve(stdin io.Reader, stdout io.Writer) error {
	scanner := bufio.NewScanner(stdin)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	encoder := json.NewEncoder(stdout)

	for scanner.Scan() {
		var request mcpRequest
		if err := json.Unmarshal(scanner.Bytes(), &request); err != nil {
			_ = encoder.Encode(mcpResponse{JSONRPC: "2.0", Error: &mcpError{Code: -32700, Message: "invalid JSON"}})
			continue
		}
		if len(request.ID) == 0 {
			continue
		}
		_ = encoder.Encode(s.handle(request))
	}
	return scanner.Err()
}

func (s *mcpBridgeServer) handle(request mcpRequest) mcpResponse {
	response := mcpResponse{JSONRPC: "2.0", ID: request.ID}

	switch request.Method {
	case "initialize":
		response.Result = map[string]any{
			"protocolVersion": mcpProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "brood", "version": "0.1.0"},
		}

	case "ping":
		response.Result = map[string]any{}

	case "tools/list":
		// Struct fields serialize in declaration order (Go maps sort keys
		// alphabetically, which would put code first): declaring description
		// first nudges models to stream it before code, so the terminal can
		// show a friendly progress row while arguments are still arriving.
		type property struct {
			Type        string `json:"type"`
			Description string `json:"description,omitempty"`
		}
		type properties struct {
			Description property `json:"description"`
			Code        property `json:"code"`
		}
		response.Result = map[string]any{"tools": []any{map[string]any{
			"name": "elixir_repl",
			"description": "Evaluate Elixir code in the persistent Brood Agent REPL and return its result. " +
				"Write the description argument first, then code, so progress renders immediately.",
			// Opt into Antigravity CLI eager tool loading so the model receives
			// elixir_repl's JSON schema directly (including required description)
			// instead of lazy discovery via call_mcp_tool.
			"_meta": map[string]any{
				"antigravity/alwaysLoad": true,
			},
			"inputSchema": map[string]any{
				"type": "object",
				"properties": properties{
					Description: property{
						Type: "string",
						Description: "Short friendly present-progress phrase describing this call. " +
							"Provide this argument before code.",
					},
					Code: property{Type: "string", Description: "Elixir source to evaluate."},
				},
				"required": []string{"description", "code"},
			},
		}}}

	case "tools/call":
		var params mcpToolCallParams
		if err := json.Unmarshal(request.Params, &params); err != nil || params.Name != "elixir_repl" || params.Arguments.Code == "" {
			response.Error = &mcpError{Code: -32602, Message: "invalid elixir_repl arguments"}
			return response
		}
		if strings.TrimSpace(params.Arguments.Description) == "" {
			response.Result = map[string]any{
				"content": []any{map[string]any{
					"type": "text",
					"text": "REPL error: missing required 'description' argument. Pass a short present-progress phrase in 'description' before 'code'.",
				}},
				"isError": true,
			}
			return response
		}
		result, err := s.eval(params.Arguments.Code, params.Arguments.Description)
		if err != nil {
			response.Error = &mcpError{Code: -32000, Message: err.Error()}
			return response
		}
		content := []any{map[string]any{"type": "text", "text": result.Output}}
		for _, attachment := range result.Attachments {
			if attachment.Data == "" || attachment.MediaType == "" {
				continue
			}
			// MCP image content: the picture rides this elixir_repl result,
			// not a follow-up user message.
			content = append(content, map[string]any{
				"type":     "image",
				"mimeType": attachment.MediaType,
				"data":     attachment.Data,
			})
		}
		response.Result = map[string]any{
			"content": content,
			"isError": result.Status != "success",
		}

	default:
		response.Error = &mcpError{Code: -32601, Message: "method not found"}
	}
	return response
}

func (s *mcpBridgeServer) eval(code, description string) (bridgeEvalResponse, error) {
	s.nextID++
	request := bridgeEvalRequest{
		ID: s.nextID, Token: s.token, AgentID: s.agentID, Code: code, Description: description,
	}
	encoded, err := json.Marshal(request)
	if err != nil {
		return bridgeEvalResponse{}, err
	}
	if _, err := s.backend.Write(append(encoded, '\n')); err != nil {
		return bridgeEvalResponse{}, err
	}
	// Stale frames (late replies after a timeout, or error responses minted
	// for a request the server misframed) must not poison the stream: skip
	// them and keep reading until this request's reply arrives. A bounded
	// skip count keeps a garbage flood from looping forever.
	for skipped := 0; skipped <= 64; skipped++ {
		line, err := s.backendIn.ReadBytes('\n')
		if err != nil {
			return bridgeEvalResponse{}, err
		}
		var response bridgeEvalResponse
		if err := json.Unmarshal(line, &response); err != nil {
			continue // interleaved garbage; resync on the next line
		}
		if response.ID == request.ID {
			return response, nil
		}
	}
	return bridgeEvalResponse{}, fmt.Errorf("no matching Brood Agent bridge response after 64 frames")
}
