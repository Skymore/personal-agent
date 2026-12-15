package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
)

type fakeTransport func(*http.Request) (*http.Response, error)

func (f fakeTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestOpenAIResponses(t *testing.T) {
	const task = `{"key":"synthetic-token","prompt":"项目 A\n会议原文"}`
	const success = `{"status":"completed","output":[{"type":"reasoning"},{"type":"message","status":"completed","content":[{"type":"output_text","text":"决策"},{"type":"output_text","text":"待办"}]}]}`
	for _, tc := range []struct {
		status int
		body   string
		want   error
	}{
		{200, success, nil},
		{200, `{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"}}`, errTruncated},
		{200, `{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}`, errNoAnswer},
		{200, `{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"不完整"},{"type":"refusal"}]}]}`, errNoAnswer},
		{200, `{"status":"completed","output":[{"type":"message","status":"incomplete","content":[{"type":"output_text","text":"不完整"}]}]}`, errNoAnswer},
		{200, `{"status":"completed","output":[]}`, errNoAnswer},
		{200, "invalid", errOpenAI},
		{401, task, errServiceAuth}, {403, task, errServiceAuth}, {429, task, errServiceLimit}, {500, task, errOpenAI},
	} {
		client := &http.Client{Transport: fakeTransport(func(req *http.Request) (*http.Response, error) {
			if req.Method != "POST" || req.URL.String() != "https://api.openai.com/v1/responses" ||
				req.Header.Get("Authorization") != "Bearer synthetic-token" || req.Header.Get("Content-Type") != "application/json" {
				t.Fatal("incorrect OpenAI endpoint or headers")
			}
			var body map[string]any
			if json.NewDecoder(req.Body).Decode(&body) != nil || len(body) != 3 || body["store"] != false ||
				body["model"] != "test-model" || body["input"] != "项目 A\n会议原文" {
				t.Fatal("unexpected body or storage option")
			}
			return &http.Response{StatusCode: tc.status, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})}
		var output strings.Builder
		err := openAI(context.Background(), client, "test-model", strings.NewReader(task), &output)
		if err != tc.want || (err == nil && output.String() != "决策\n待办") || (err != nil && output.Len() != 0) {
			t.Fatalf("HTTP %d, got %v, expected %v", tc.status, err, tc.want)
		}
	}
}
