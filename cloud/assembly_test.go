package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestAssemblySettings(t *testing.T) {
	for language, expected := range map[string]string{"auto": "", "zh-CN": `["zh"]`, "en-US": `["en"]`} {
		q, err := url.ParseQuery(assemblyParams(language, false))
		if err != nil || q.Get("language_codes") != expected || q.Has("speaker_labels") ||
			(language == "auto" && q.Has("language_codes")) {
			t.Fatal(q, err)
		}
	}
}

func TestAssemblyWebSocket(t *testing.T) {
	pcm := bytes.Repeat([]byte{0, 16}, 1650)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.Header.Get("Authorization") != "test-key" || len(q) != 3 || q.Get("sample_rate") != "16000" ||
			q.Get("speech_model") != "assemblyai-stt-3-7-realtime" || q.Get("speaker_labels") != "true" {
			t.Error("incorrect authentication or streaming parameters")
		}
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		send := func(data string) {
			if err := conn.Write(ctx, websocket.MessageText, []byte(data)); err != nil {
				t.Error(err)
			}
		}
		send(`{"type":"Begin"}`)
		kind, data, err := conn.Read(ctx)
		if err != nil || kind != websocket.MessageBinary || !bytes.Equal(data, pcm[:3200]) {
			t.Error("invalid PCM")
			return
		}
		send(`{"type":"Turn","turn_order":0,"end_of_turn":false,"transcript":"你好","speaker_label":"PENDING","words":[{"start":10,"end":40,"text":"你好"}]}`)
		kind, data, err = conn.Read(ctx)
		if err != nil || kind != websocket.MessageBinary || len(data) != 640 || !bytes.Equal(data[:100], pcm[3200:]) || !bytes.Equal(data[100:], make([]byte, 540)) {
			t.Error("invalid final PCM")
			return
		}
		kind, data, err = conn.Read(ctx)
		if err != nil || kind != websocket.MessageText || string(data) != `{"type":"Terminate"}` {
			t.Error("missing Terminate")
			return
		}
		for range 2 {
			send(`{"type":"Turn","turn_order":0,"end_of_turn":true,"transcript":"你好！ Hi.","speaker_label":"A","words":[{"start":10,"end":40,"text":"你好"},{"start":45,"end":80,"text":"Hi","speaker":"B"}]}`)
		}
		send(`{"type":"Turn","turn_order":1,"end_of_turn":true,"transcript":"好","speaker_label":"PENDING","words":[{"start":80,"end":98,"text":"好"}]}`)
		send(`{"type":"Termination"}`)
	}))
	defer server.Close()
	input := io.MultiReader(strings.NewReader("test-key\r\n"), bytes.NewReader(pcm))
	var output bytes.Buffer
	if err := assembly(context.Background(), server.URL, "auto", true, input, &output, 2*time.Second); err != nil {
		t.Fatal(err)
	}
	dec := json.NewDecoder(&output)
	for _, want := range []Caption{
		{Start: .01, End: .04, Text: "你好"},
		{Start: .01, End: .04, Text: "你好！", Speaker: "A", Final: true},
		{Start: .045, End: .08, Text: "Hi.", Speaker: "B", Final: true},
		{Start: .08, End: .098, Text: "好", Final: true},
	} {
		var got Caption
		if err := dec.Decode(&got); err != nil || got != want {
			t.Fatal(got, want, err)
		}
	}
	if dec.Decode(&Caption{}) != io.EOF {
		t.Fatal("duplicate caption")
	}
}

func TestAssemblyFailure(t *testing.T) {
	for _, tc := range []struct {
		stage string
		code  int
	}{
		{"auth", 5}, {"rate", 6}, {"credit", 6}, {"interrupted", 1}, {"start", 7}, {"finish", 7},
	} {
		t.Run(tc.stage, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.CloseNow()
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				switch tc.stage {
				case "auth":
					conn.Close(1008, "Unauthorized Connection: Invalid API key")
				case "rate":
					conn.Write(ctx, websocket.MessageText, []byte(`{"type":"Error","error_code":1008,"error":"Unauthorized Connection: Too many concurrent sessions"}`))
				case "credit":
					conn.Close(1008, "Unauthorized Connection: Insufficient funds")
				case "interrupted":
					return
				case "finish":
					conn.Write(ctx, websocket.MessageText, []byte(`{"type":"Begin"}`))
					conn.Read(ctx)
					conn.Read(ctx)
				default:
					conn.Read(ctx)
				}
			}))
			defer server.Close()
			err := assembly(context.Background(), server.URL, "auto", false, strings.NewReader("test-key\n"), io.Discard, 150*time.Millisecond)
			if exitCode(err) != tc.code {
				t.Fatalf("got %d for %s: %v", exitCode(err), tc.stage, err)
			}
		})
	}
}

func TestAssemblyPrematureEnd(t *testing.T) {
	input, writer := io.Pipe()
	defer writer.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		conn.Write(ctx, websocket.MessageText, []byte(`{"type":"Begin"}`))
		if kind, pcm, err := conn.Read(ctx); err != nil || kind != websocket.MessageBinary || len(pcm) != 3200 {
			t.Errorf("first audio packet: %v", err)
		}
		conn.Write(ctx, websocket.MessageText, []byte(`{"type":"Termination"}`))
	}))
	defer server.Close()
	feed := io.MultiReader(strings.NewReader("test-key\n"), bytes.NewReader(make([]byte, 3200)), input)
	if err := assembly(context.Background(), server.URL, "auto", false, feed, io.Discard, time.Second); exitCode(err) != 1 {
		t.Fatalf("server ended before local EOF: %v", err)
	}
}
