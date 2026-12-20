package harness

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
)

// A DSH process owns inference and MCP dispatch for an active segment. The
// encrypted Go checkpoint remains authoritative across device waits and lease
// changes. Only a single pending call can consume each ephemeral callback ID.
type companionDSH struct {
	origin, token, provider, zone string
	client                        *http.Client
	response                      io.ReadCloser
	events                        *bufio.Scanner
	pending                       string
}

func (d *companionDSH) close() {
	if d.response != nil {
		d.response.Close()
	}
}

func (d *companionDSH) post(ctx context.Context, path string, payload any) (*http.Response, error) {
	b, err := json.Marshal(payload)
	if err != nil {
		return nil, errModel
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, d.origin+path, bytes.NewReader(b))
	if err != nil {
		return nil, errModel
	}
	req.Header.Set("Authorization", "Bearer "+d.token)
	req.Header.Set("Content-Type", "application/json")
	res, err := d.client.Do(req)
	if err != nil {
		return nil, errModel
	}
	if res.StatusCode/100 != 2 {
		res.Body.Close()
		return nil, errModel
	}
	return res, nil
}

func (d *companionDSH) Chat(ctx context.Context, req ChatRequest) (ChatResponse, error) {
	if len(req.Messages) < 2 {
		return ChatResponse{}, errModel
	}
	if d.events == nil {
		res, err := d.post(ctx, "/v1/companion/run", map[string]any{"provider": d.provider, "timeZone": d.zone, "system": req.Messages[0].Content, "messages": req.Messages[1:], "tools": req.Tools})
		if err != nil {
			return ChatResponse{}, err
		}
		d.response = res.Body
		d.events = bufio.NewScanner(res.Body)
		d.events.Buffer(make([]byte, 4096), 2<<20)
	} else {
		last := req.Messages[len(req.Messages)-1]
		if d.pending == "" || last.Role != "tool" || last.ToolCallID != d.pending {
			return ChatResponse{}, errModel
		}
		res, err := d.post(ctx, "/v1/companion/receipt", map[string]string{"id": d.pending, "content": last.Content})
		if err != nil {
			return ChatResponse{}, err
		}
		res.Body.Close()
		d.pending = ""
	}
	for d.events.Scan() {
		var event struct {
			Type, ID, Name, Text string
			Arguments            json.RawMessage
		}
		if json.Unmarshal(d.events.Bytes(), &event) != nil {
			return ChatResponse{}, errModel
		}
		switch event.Type {
		case "running":
			continue
		case "complete":
			if event.Text != "" {
				return ChatResponse{Content: event.Text}, nil
			}
		case "tool":
			if event.ID == "" || event.Name == "" || len(event.Arguments) == 0 {
				return ChatResponse{}, errModel
			}
			call := ToolCallReq{ID: event.ID, Type: "function"}
			call.Function.Name, call.Function.Arguments = event.Name, string(event.Arguments)
			d.pending = event.ID
			return ChatResponse{ToolCalls: []ToolCallReq{call}}, nil
		}
		return ChatResponse{}, errModel
	}
	if ctx.Err() != nil {
		return ChatResponse{}, ctx.Err()
	}
	return ChatResponse{}, errModel
}
