package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
)

type agentModelRelay struct {
	endpoint string
	token    string
	client   *http.Client
}

func newAgentModelRelay(origin, token string) *agentModelRelay {
	origin = privateAgentWorkerOrigin(origin, token)
	if origin == "" {
		return nil
	}
	return &agentModelRelay{
		endpoint: origin + "/v1/model/completions",
		token:    token, client: noRedirectClient(0),
	}
}

func (r *agentModelRelay) complete(ctx context.Context, input clientModelRequest) ([]byte, error) {
	input.Model = ""
	body, err := json.Marshal(input)
	if err != nil {
		return nil, errModel
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, r.endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, errModel
	}
	req.Header.Set("Authorization", "Bearer "+r.token)
	req.Header.Set("Content-Type", "application/json")
	response, err := r.client.Do(req)
	if err != nil {
		return nil, errModel
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, errModel
	}
	const maxResponse = 1 << 20
	result, err := io.ReadAll(io.LimitReader(response.Body, maxResponse+1))
	if err != nil || len(result) > maxResponse || !json.Valid(result) {
		return nil, errModel
	}
	return result, nil
}

// Chat also serves the existing server-owned account tool loop, which retains
// its independent authorization, tool registry and durable checkpoints.
func (r *agentModelRelay) Chat(ctx context.Context, request ChatRequest) (ChatResponse, error) {
	return r.chat(ctx, request, 0)
}

func (r *agentModelRelay) chat(ctx context.Context, request ChatRequest, maxTokens int) (ChatResponse, error) {
	input := clientModelRequest{MaxTokens: maxTokens, ToolChoice: "auto"}
	for _, message := range request.Messages {
		row, err := json.Marshal(message)
		if err != nil {
			return ChatResponse{}, errModel
		}
		input.Messages = append(input.Messages, row)
	}
	for _, tool := range request.Tools {
		row, err := json.Marshal(tool)
		if err != nil {
			return ChatResponse{}, errModel
		}
		input.Tools = append(input.Tools, row)
	}
	// Public client input limits are enforced at its HTTP boundary. A durable
	// task can contain more than a page of tool receipts.
	if len(request.Messages) == 0 {
		return ChatResponse{}, errModel
	}
	payload, err := r.complete(ctx, input)
	if err != nil {
		return ChatResponse{}, err
	}
	var result struct {
		Choices []struct {
			Message struct {
				Content   string        `json:"content"`
				ToolCalls []ToolCallReq `json:"tool_calls"`
			} `json:"message"`
		} `json:"choices"`
	}
	if json.Unmarshal(payload, &result) != nil || len(result.Choices) != 1 {
		return ChatResponse{}, errModel
	}
	reply := result.Choices[0].Message
	return ChatResponse{Content: reply.Content, ToolCalls: reply.ToolCalls}, nil
}
