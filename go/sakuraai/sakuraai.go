// Package sakuraai provides a client of the chat completion API of Sakura AI Engine.
package sakuraai

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"

	"go.f110.dev/xerrors"
)

const (
	Endpoint = "https://api.ai.sakura.ad.jp/v1"
)

type Client struct {
	httpClient *http.Client
	endpoint   string
	apiKey     string
}

func NewClient(apiKey string) *Client {
	return NewClientWithEndpoint(http.DefaultClient, Endpoint, apiKey)
}

func NewClientWithEndpoint(httpClient *http.Client, endpoint, apiKey string) *Client {
	return &Client{httpClient: httpClient, endpoint: endpoint, apiKey: apiKey}
}

// ChatCompletion returns the content of the first choice. If format is not nil, the output is requested to follow the format.
func (c *Client) ChatCompletion(ctx context.Context, model string, messages []Message, format *ResponseFormat) (string, error) {
	body, err := json.Marshal(struct {
		Model          string          `json:"model"`
		Messages       []Message       `json:"messages"`
		ResponseFormat *ResponseFormat `json:"response_format,omitempty"`
	}{Model: model, Messages: messages, ResponseFormat: format})
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.endpoint+"/chat/completions", bytes.NewReader(body))
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+c.apiKey)
	res, err := c.httpClient.Do(req)
	if err != nil {
		return "", xerrors.WithStack(err)
	}
	defer res.Body.Close()

	if res.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(res.Body)
		return "", xerrors.WithStack(&Error{StatusCode: res.StatusCode, Body: string(b)})
	}
	var out struct {
		Choices []struct {
			Message Message `json:"message"`
		} `json:"choices"`
	}
	if err := json.NewDecoder(res.Body).Decode(&out); err != nil {
		return "", xerrors.WithStack(err)
	}
	if len(out.Choices) == 0 {
		return "", xerrors.New("sakuraai: no choices in the response")
	}
	return out.Choices[0].Message.Content, nil
}

type Message struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type ResponseFormat struct {
	Type       string      `json:"type"`
	JSONSchema *JSONSchema `json:"json_schema,omitempty"`
}

// NewJSONSchemaFormat returns the format which requests the output to follow schema.
func NewJSONSchemaFormat(name string, schema json.RawMessage) *ResponseFormat {
	return &ResponseFormat{Type: "json_schema", JSONSchema: &JSONSchema{Name: name, Schema: schema, Strict: true}}
}

type JSONSchema struct {
	Name   string          `json:"name"`
	Schema json.RawMessage `json:"schema"`
	Strict bool            `json:"strict"`
}

// Error is the error which is returned when the status code of the response is not 200.
type Error struct {
	StatusCode int
	Body       string
}

func (e *Error) Error() string {
	return fmt.Sprintf("sakuraai: status %d: %s", e.StatusCode, e.Body)
}
