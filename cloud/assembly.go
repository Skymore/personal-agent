package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const assemblyEndpoint = "wss://streaming.assemblyai.com/v3/ws"

type assemblyEvent struct {
	Type       string
	Error      string
	Order      int `json:"turn_order"`
	Transcript string
	Final      bool   `json:"end_of_turn"`
	Speaker    string `json:"speaker_label"`
	Words      []struct {
		Text, Speaker string
		Start, End    int
	}
}

func (event assemblyEvent) captions() []Caption {
	if len(event.Words) == 0 {
		return nil
	}
	words := make([]timedWord, 0, len(event.Words))
	for _, word := range event.Words {
		speaker := word.Speaker
		if speaker == "" {
			speaker = event.Speaker
		}
		if speaker == "PENDING" {
			speaker = ""
		}
		words = append(words, timedWord{word.Text, speaker, float64(word.Start) / 1000, float64(word.End) / 1000})
	}
	return speakerTurns(Caption{Start: words[0].start, End: words[len(words)-1].end, Text: event.Transcript, Final: event.Final}, words)
}

func assemblyParams(language string, speakers bool) string {
	query := url.Values{"sample_rate": {"16000"}, "speech_model": {"assemblyai-stt-3-7-realtime"}}
	if speakers {
		query.Set("speaker_labels", "true")
	}
	switch language {
	case "zh-CN":
		query.Set("language_codes", `["zh"]`)
	case "en-US":
		query.Set("language_codes", `["en"]`)
	}
	return query.Encode()
}

func assemblyFailure(reason string) error {
	switch {
	case strings.Contains(reason, "Too many concurrent sessions"), strings.Contains(reason, "Insufficient funds"):
		return errServiceLimit
	case strings.Contains(reason, "Unauthorized Connection"):
		return errServiceAuth
	}
	return errors.New("AssemblyAI stream interrupted")
}

// The first line of the private pipe is the API key. Subsequent bytes are raw PCM.
func assembly(ctx context.Context, endpoint, language string, speakers bool, input io.Reader, output io.Writer, timeout time.Duration) error {
	reader := bufio.NewReader(input)
	line, err := reader.ReadString('\n')
	key := strings.TrimSpace(line)
	if err != nil || key == "" {
		return errServiceAuth
	}
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	expire := func() { cancel(context.DeadlineExceeded) }
	startup := time.AfterFunc(timeout, expire)
	defer startup.Stop()
	conn, res, err := websocket.Dial(ctx, endpoint+"?"+assemblyParams(language, speakers), &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {key}}})
	if err != nil {
		if ctx.Err() != nil {
			return context.Cause(ctx)
		}
		if res != nil {
			switch res.StatusCode {
			case 401, 403:
				return errServiceAuth
			case 429:
				return errServiceLimit
			}
		}
		return err
	}
	defer conn.CloseNow()
	enc := json.NewEncoder(output)
	lastFinal := -1
	var closing atomic.Bool
	for {
		var event assemblyEvent
		if err := wsjson.Read(ctx, conn, &event); err != nil {
			if ctx.Err() != nil {
				return context.Cause(ctx)
			}
			var closed websocket.CloseError
			if errors.As(err, &closed) {
				return assemblyFailure(closed.Reason)
			}
			return err
		}
		switch event.Type {
		case "Begin":
			if !startup.Stop() {
				return context.DeadlineExceeded
			}
			go func() {
				if err := sendAssembly(ctx, conn, reader, timeout, &closing); err != nil {
					cancel(err)
					return
				}
				timer := time.AfterFunc(timeout, expire)
				<-ctx.Done()
				timer.Stop()
			}()
		case "Turn":
			if event.Order <= lastFinal {
				continue
			}
			for _, c := range event.captions() {
				if err := enc.Encode(c); err != nil {
					return err
				}
				if c.Final {
					lastFinal = event.Order
				}
			}
		case "Error":
			return assemblyFailure(event.Error)
		case "Termination":
			if !closing.Load() {
				return io.ErrUnexpectedEOF
			}
			return nil
		}
	}
}

func sendAssembly(ctx context.Context, conn *websocket.Conn, reader io.Reader, timeout time.Duration, closing *atomic.Bool) error {
	var next time.Time
	return sendAudio(reader, func(data []byte) error {
		sendCtx, stop := context.WithTimeout(ctx, timeout)
		defer stop()
		if data == nil {
			closing.Store(true)
			return conn.Write(sendCtx, websocket.MessageText, []byte(`{"type":"Terminate"}`))
		}
		// Pace the backlog accumulated during connection setup at real-time speed.
		if delay := time.Until(next); delay > 0 {
			select {
			case <-time.After(delay):
			case <-ctx.Done():
				return context.Cause(ctx)
			}
		} else if delay < -100*time.Millisecond {
			next = time.Now()
		}
		// The service requires at least 20 ms even for the last frame.
		if len(data) < 640 {
			data = append(data, make([]byte, 640-len(data))...)
		}
		next = next.Add(time.Duration(len(data)) * time.Second / 32000)
		return conn.Write(sendCtx, websocket.MessageBinary, data)
	})
}
