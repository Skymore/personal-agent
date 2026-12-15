package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"
)

var errOpenAIAuth = errors.New("OpenAI authentication failed")
var errOpenAILimit = errors.New("OpenAI rate or quota limit reached")
var errOpenAI = errors.New("OpenAI request failed")

func openAI(ctx context.Context, client *http.Client, model string, input io.Reader, output io.Writer) error {
	var task struct {
		Key    string `json:"key"`
		Prompt string `json:"prompt"`
	}
	if err := json.NewDecoder(input).Decode(&task); err != nil || task.Key == "" || task.Prompt == "" || model == "" {
		return errOpenAI
	}

	data, err := json.Marshal(struct {
		Model string `json:"model"`
		Input string `json:"input"`
		Store bool   `json:"store"`
	}{model, task.Prompt, false})
	if err != nil {
		return errOpenAI
	}
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "https://api.openai.com/v1/responses", bytes.NewReader(data))
	if err != nil {
		return errOpenAI
	}
	req.Header.Set("Authorization", "Bearer "+task.Key)
	req.Header.Set("Content-Type", "application/json")
	res, err := client.Do(req)
	if err != nil {
		return errOpenAI
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusOK:
	case http.StatusUnauthorized, http.StatusForbidden:
		return errOpenAIAuth
	case http.StatusTooManyRequests:
		return errOpenAILimit
	default:
		return errOpenAI
	}

	var reply struct {
		Status     string `json:"status"`
		Incomplete struct {
			Reason string `json:"reason"`
		} `json:"incomplete_details"`
		Output []struct {
			Type    string `json:"type"`
			Status  string `json:"status"`
			Content []struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
		} `json:"output"`
	}
	if err := json.NewDecoder(res.Body).Decode(&reply); err != nil {
		return errOpenAI
	}
	if reply.Status == "incomplete" && reply.Incomplete.Reason == "max_output_tokens" {
		return errTruncated
	}
	if reply.Status != "completed" {
		return errNoAnswer
	}
	var parts []string
	for _, item := range reply.Output {
		if item.Type != "message" {
			continue
		}
		if item.Status != "completed" {
			return errNoAnswer
		}
		for _, part := range item.Content {
			if part.Type == "refusal" {
				return errNoAnswer
			}
			if part.Type == "output_text" {
				parts = append(parts, part.Text)
			}
		}
	}
	text := strings.TrimSpace(strings.Join(parts, "\n"))
	if text == "" {
		return errNoAnswer
	}
	_, err = io.WriteString(output, text)
	return err
}
