package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/aws/protocol/eventstream"
	"github.com/aws/aws-sdk-go-v2/credentials"
)

func mockAWS(transport fakeTransport) aws.Config {
	return aws.Config{
		Region:      "us-west-2",
		Credentials: credentials.NewStaticCredentialsProvider("synthetic", "synthetic", ""),
		HTTPClient:  &http.Client{Transport: transport},
		Retryer:     func() aws.Retryer { return aws.NopRetryer{} },
	}
}

func TestBedrockHTTP(t *testing.T) {
	for _, tc := range []struct {
		status int
		body   string
		code   int
	}{
		{200, `{"output":{"message":{"role":"assistant","content":[{"text":"决策"},{"text":"与待办"}]}},"stopReason":"end_turn","usage":{}}`, 0},
		{200, `{"output":{"message":{"role":"assistant","content":[{"text":"部分内容"}]}},"stopReason":"max_tokens","usage":{}}`, 3},
		{400, `{"__type":"ExpiredTokenException","message":"private"}`, 5},
		{403, `{"message":"private"}`, 5},
		{429, `{"message":"private"}`, 6},
		{500, `{"message":"private"}`, 1},
	} {
		cfg := mockAWS(func(req *http.Request) (*http.Response, error) {
			if req.Method != "POST" || req.URL.String() != "https://bedrock-runtime.us-west-2.amazonaws.com/model/test-model/converse" {
				t.Fatalf("unexpected endpoint %s", req.URL)
			}
			defer req.Body.Close()
			var body struct {
				Messages []struct {
					Role    string
					Content []struct{ Text string }
				}
			}
			if err := json.NewDecoder(req.Body).Decode(&body); err != nil || len(body.Messages) != 1 || body.Messages[0].Role != "user" ||
				len(body.Messages[0].Content) != 1 || body.Messages[0].Content[0].Text != "项目 A\n会议原文" {
				t.Fatal("unexpected request")
			}
			return &http.Response{StatusCode: tc.status, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(tc.body))}, nil
		})
		var out strings.Builder
		err := converse(context.Background(), cfg, "test-model", strings.NewReader("项目 A\n会议原文"), &out)
		if exitCode(err) != tc.code || (tc.code == 0 && out.String() != "决策与待办") || (tc.code != 0 && out.Len() != 0) {
			t.Fatalf("HTTP %d, got %d, want %d: %v", tc.status, exitCode(err), tc.code, err)
		}
	}
}

func TestStreamDeadline(t *testing.T) {
	for _, stage := range []string{"connect", "send", "final"} {
		t.Run(stage, func(t *testing.T) {
			var received int
			closed := make(chan struct{})
			cfg := mockAWS(func(req *http.Request) (*http.Response, error) {
				if stage == "connect" {
					defer close(closed)
					defer req.Body.Close()
					<-req.Context().Done()
					return nil, req.Context().Err()
				}
				reader, writer := io.Pipe()
				go func() {
					defer close(closed)
					defer req.Body.Close()
					defer writer.Close()
					if stage == "final" {
						for range 2 {
							if _, err := eventstream.NewDecoder().Decode(req.Body, nil); err != nil {
								t.Errorf("audio frame: %v", err)
								return
							}
							received++
						}
					}
					<-req.Context().Done()
				}()
				return &http.Response{StatusCode: 200, ProtoMajor: 2, Header: http.Header{"Content-Type": {"application/vnd.amazon.eventstream"}}, Body: reader}, nil
			})
			ctx, stop := context.WithTimeout(context.Background(), 2*time.Second)
			defer stop()
			err := transcribe(ctx, cfg, transcriptionInput("auto", true), bytes.NewReader(make([]byte, 3200)), io.Discard, 100*time.Millisecond)
			if exitCode(err) != 7 || ctx.Err() != nil {
				t.Fatalf("timeout not reported: %v", err)
			}
			select {
			case <-closed:
			case <-ctx.Done():
				t.Fatal("HTTP stream was not cancelled")
			}
			if stage == "final" && received != 2 {
				t.Fatal("missing end frame")
			}
		})
	}
}

func TestTranscribeHTTP(t *testing.T) {
	pcm := bytes.Repeat([]byte{0, 16}, 1600)
	done := make(chan struct{})
	cfg := mockAWS(func(req *http.Request) (*http.Response, error) {
		if req.URL.Hostname() != "transcribestreaming.us-west-2.amazonaws.com" || req.URL.Path != "/stream-transcription" ||
			req.Header.Get("X-Amzn-Transcribe-Identify-Multiple-Languages") != "true" ||
			req.Header.Get("X-Amzn-Transcribe-Show-Speaker-Label") != "true" ||
			req.Header.Get("X-Amzn-Transcribe-Language-Options") != "en-US,zh-CN" ||
			req.Header.Get("X-Amzn-Transcribe-Sample-Rate") != "16000" || req.Header.Get("X-Amzn-Transcribe-Media-Encoding") != "pcm" {
			t.Errorf("unexpected request: %s, %v", req.URL, req.Header)
		}
		reader, writer := io.Pipe()
		go func() {
			defer close(done)
			defer req.Body.Close()
			defer writer.Close()
			for i, want := range [][]byte{pcm, nil} {
				frame, err := eventstream.NewDecoder().Decode(req.Body, nil)
				if err != nil {
					t.Errorf("audio wrapper: %v", err)
					return
				}
				audio, err := eventstream.NewDecoder().Decode(bytes.NewReader(frame.Payload), nil)
				if err != nil || audio.Headers.Get(":event-type") != eventstream.StringValue("AudioEvent") || !bytes.Equal(audio.Payload, want) {
					t.Errorf("audio %d: %v, %d bytes", i, err, len(audio.Payload))
					return
				}
				msg := eventstream.Message{}
				msg.Headers.Set(":message-type", eventstream.StringValue("event"))
				msg.Headers.Set(":event-type", eventstream.StringValue("TranscriptEvent"))
				msg.Headers.Set(":content-type", eventstream.StringValue("application/json"))
				msg.Payload = []byte(`{"Transcript":{"Results":[{"StartTime":0,"EndTime":0.1,"IsPartial":` + []string{"true", "false"}[i] + `,"Alternatives":[{"Transcript":"你好"}]}]}}`)
				if err := eventstream.NewEncoder().Encode(writer, msg); err != nil {
					t.Error(err)
					return
				}
			}
		}()
		return &http.Response{StatusCode: 200, ProtoMajor: 2, Header: http.Header{"Content-Type": {"application/vnd.amazon.eventstream"}}, Body: reader}, nil
	})
	var out bytes.Buffer
	err := transcribe(context.Background(), cfg, transcriptionInput("auto", true), bytes.NewReader(pcm), &out, 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	<-done
	dec := json.NewDecoder(&out)
	for _, final := range []bool{false, true} {
		var got Caption
		if err := dec.Decode(&got); err != nil || got != (Caption{Text: "你好", End: .1, Final: final}) {
			t.Fatalf("missing partial or final: %v %v", got, err)
		}
	}
}

func TestTranscribePrematureEnd(t *testing.T) {
	// The server returns a clean HTTP end after one packet while the microphone is still open.
	input, writer := io.Pipe()
	defer writer.Close()
	cfg := mockAWS(func(req *http.Request) (*http.Response, error) {
		reader, response := io.Pipe()
		go func() {
			defer req.Body.Close()
			defer response.Close()
			if _, err := eventstream.NewDecoder().Decode(req.Body, nil); err != nil {
				t.Errorf("first audio packet: %v", err)
			}
		}()
		return &http.Response{StatusCode: 200, ProtoMajor: 2, Header: http.Header{"Content-Type": {"application/vnd.amazon.eventstream"}}, Body: reader}, nil
	})
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	feed := io.MultiReader(bytes.NewReader(make([]byte, 3200)), input)
	if err := transcribe(ctx, cfg, transcriptionInput("auto", false), feed, io.Discard, time.Second); exitCode(err) != 1 {
		t.Fatalf("server ended before local EOF: %v", err)
	}
}

func TestLocalAWSProfile(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "config")
	t.Setenv("AWS_CONFIG_FILE", path)
	t.Setenv("AWS_SHARED_CREDENTIALS_FILE", filepath.Join(root, "credentials"))
	t.Setenv("AWS_EC2_METADATA_DISABLED", "true")
	t.Setenv("AWS_REGION", "")
	t.Setenv("AWS_DEFAULT_REGION", "")
	if err := os.WriteFile(path, []byte("[profile synthetic profile]\nregion=us-west-2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ region, profile, want string }{
		{"", "  synthetic profile  ", "us-west-2"},
		{" us-east-1 ", "synthetic profile", "us-east-1"},
	} {
		cfg, err := loadAWS(context.Background(), tc.region, tc.profile)
		if err != nil || cfg.Region != tc.want {
			t.Fatalf("region %q expected %q, %v", cfg.Region, tc.want, err)
		}
	}
	_, err := loadAWS(context.Background(), "us-west-2", "missing private profile")
	if exitCode(err) != 8 || strings.Contains(err.Error(), "private") {
		t.Fatalf("missing profile error %v", err)
	}
}
