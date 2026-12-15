// Command agent-cloud connects to selected cloud services only when explicitly started by the app.
// PCM and meeting text use private pipes, never command-line arguments.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/bedrockruntime"
	br "github.com/aws/aws-sdk-go-v2/service/bedrockruntime/types"
	"github.com/aws/aws-sdk-go-v2/service/transcribestreaming"
	tr "github.com/aws/aws-sdk-go-v2/service/transcribestreaming/types"
	"github.com/aws/smithy-go"
)

type Caption struct {
	Start   float64 `json:"start"`
	End     float64 `json:"end"`
	Text    string  `json:"text"`
	Speaker string  `json:"speaker,omitempty"`
	Final   bool    `json:"final"`
}

// Keep one replaceable preview. A final result can contain several speaker turns.
func captions(r tr.Result) []Caption {
	if len(r.Alternatives) == 0 {
		return nil
	}
	a := r.Alternatives[0]
	text := aws.ToString(a.Transcript)
	if text == "" {
		return nil
	}
	whole := Caption{Start: r.StartTime, End: r.EndTime, Text: text, Final: !r.IsPartial}
	var first *tr.Item
	mixed := false
	for i := range a.Items {
		item := &a.Items[i]
		if item.Type == tr.ItemTypePunctuation {
			continue
		}
		if first == nil {
			first = item
		} else if aws.ToString(first.Speaker) != aws.ToString(item.Speaker) {
			mixed = true
			break
		}
	}
	if !mixed {
		if first != nil {
			whole.Speaker = aws.ToString(first.Speaker)
		}
		return []Caption{whole}
	}
	if r.IsPartial {
		return []Caption{whole}
	}

	// Slice the formatted transcript rather than adding spaces between individual words.
	var turns []Caption
	var current Caption
	begin, offset := 0, 0
	for _, item := range a.Items {
		if item.Type == tr.ItemTypePunctuation {
			continue
		}
		word := aws.ToString(item.Content)
		index := strings.Index(text[offset:], word)
		if word == "" || index < 0 || item.EndTime <= item.StartTime {
			// Retain the complete sentence without attributing it to a single person.
			return []Caption{whole}
		}
		index += offset
		speaker := aws.ToString(item.Speaker)
		if offset == 0 || current.Speaker != speaker {
			if offset != 0 {
				current.Text = strings.TrimSpace(text[begin:index])
				turns = append(turns, current)
				begin = index
			}
			current = Caption{Start: item.StartTime, Speaker: speaker, Final: true}
		}
		current.End = item.EndTime
		offset = index + len(word)
	}
	current.Text = strings.TrimSpace(text[begin:])
	return append(turns, current)
}

func sendAudio(input io.Reader, send func([]byte) error) error {
	for {
		// 100 ms of mono signed 16-bit samples at 16 kHz.
		data := make([]byte, 3200)
		n, err := io.ReadFull(input, data)
		if n > 0 {
			if n%2 != 0 {
				return errors.New("incomplete PCM sample")
			}
			if e := send(data[:n]); e != nil {
				return e
			}
		}
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			return send(nil)
		}
		if err != nil {
			return err
		}
	}
}

func transcriptionInput(language string, speakers bool) *transcribestreaming.StartStreamTranscriptionInput {
	in := &transcribestreaming.StartStreamTranscriptionInput{
		MediaEncoding: tr.MediaEncodingPcm, MediaSampleRateHertz: aws.Int32(16000),
		ShowSpeakerLabel: speakers,
	}
	if language == "auto" {
		in.IdentifyMultipleLanguages = true
		in.LanguageOptions = aws.String("en-US,zh-CN")
	} else {
		in.LanguageCode = tr.LanguageCode(language)
	}
	return in
}

func transcribe(ctx context.Context, cfg aws.Config, in *transcribestreaming.StartStreamTranscriptionInput, input io.Reader, output io.Writer, timeout time.Duration) error {
	// Bound individual network operations, not the duration of the meeting.
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	expire := func() { cancel(context.DeadlineExceeded) }
	startup := time.AfterFunc(timeout, expire)
	out, err := transcribestreaming.NewFromConfig(cfg).StartStreamTranscription(ctx, in)
	startup.Stop()
	if err != nil {
		if ctx.Err() != nil {
			return context.Cause(ctx)
		}
		return err
	}
	stream := out.GetStream()
	defer stream.Close()
	go func() {
		err := sendAudio(input, func(data []byte) error {
			sendCtx, stop := context.WithTimeout(ctx, timeout)
			defer stop()
			return stream.Send(sendCtx, &tr.AudioStreamMemberAudioEvent{Value: tr.AudioEvent{AudioChunk: data}})
		})
		if err != nil {
			cancel(err)
			return
		}
		timer := time.AfterFunc(timeout, expire)
		<-ctx.Done()
		timer.Stop()
	}()
	enc := json.NewEncoder(output)
	for {
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case event, open := <-stream.Events():
			if !open {
				if ctx.Err() != nil {
					return context.Cause(ctx)
				}
				return stream.Err()
			}
			result, ok := event.(*tr.TranscriptResultStreamMemberTranscriptEvent)
			if !ok || result.Value.Transcript == nil {
				continue
			}
			for _, r := range result.Value.Transcript.Results {
				for _, c := range captions(r) {
					if err := enc.Encode(c); err != nil {
						return err
					}
				}
			}
		}
	}
}

func converse(ctx context.Context, cfg aws.Config, model string, input io.Reader, dest io.Writer) error {
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	text, err := io.ReadAll(input)
	if err != nil {
		return err
	}
	output, err := bedrockruntime.NewFromConfig(cfg).Converse(ctx, &bedrockruntime.ConverseInput{
		ModelId: aws.String(model),
		Messages: []br.Message{{Role: br.ConversationRoleUser, Content: []br.ContentBlock{
			&br.ContentBlockMemberText{Value: string(text)},
		}}},
	})
	if err != nil {
		return err
	}
	response, err := bedrockText(output)
	if err != nil {
		return err
	}
	_, err = io.WriteString(dest, response)
	return err
}

var errTruncated = errors.New("model context or output limit reached")
var errNoAnswer = errors.New("model did not return a complete text answer")

func bedrockText(output *bedrockruntime.ConverseOutput) (string, error) {
	switch output.StopReason {
	case br.StopReasonMaxTokens, br.StopReasonModelContextWindowExceeded:
		return "", errTruncated
	case br.StopReasonEndTurn, br.StopReasonStopSequence:
	default:
		return "", errNoAnswer
	}
	msg, ok := output.Output.(*br.ConverseOutputMemberMessage)
	if !ok {
		return "", errNoAnswer
	}
	var response strings.Builder
	for _, block := range msg.Value.Content {
		if content, ok := block.(*br.ContentBlockMemberText); ok {
			response.WriteString(content.Value)
		}
	}
	text := strings.TrimSpace(response.String())
	if text == "" {
		return "", errNoAnswer
	}
	return text, nil
}

func run() error {
	region := flag.String("region", "", "AWS region")
	profile := flag.String("profile", "", "shared AWS profile")
	model := flag.String("model", "", "text model ID")
	language := flag.String("language", "auto", "Transcribe language")
	speakers := flag.Bool("speakers", false, "partition speakers")
	flag.Parse()
	ctx := context.Background()
	if flag.Arg(0) == "openai" {
		return openAI(ctx, http.DefaultClient, *model, os.Stdin, os.Stdout)
	}
	opts := []func(*config.LoadOptions) error{config.WithRegion(*region)}
	if *profile != "" {
		opts = append(opts, config.WithSharedConfigProfile(*profile))
	}
	cfg, err := config.LoadDefaultConfig(ctx, opts...)
	if err != nil {
		return err
	}
	switch flag.Arg(0) {
	case "transcribe":
		return transcribe(ctx, cfg, transcriptionInput(*language, *speakers), os.Stdin, os.Stdout, 15*time.Second)
	case "converse":
		return converse(ctx, cfg, *model, os.Stdin, os.Stdout)
	}
	return errors.New("expected transcribe, converse or openai")
}

// Only return a category to the app. Provider error messages can include input text.
func exitCode(err error) int {
	switch err {
	case nil:
		return 0
	case errTruncated:
		return 3
	case errNoAnswer:
		return 4
	case errOpenAIAuth:
		return 5
	case errOpenAILimit:
		return 6
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return 7
	}
	var api smithy.APIError
	if errors.As(err, &api) {
		switch api.ErrorCode() {
		case "AccessDeniedException", "ExpiredTokenException", "ExpiredToken", "UnrecognizedClientException", "InvalidSignatureException":
			return 5
		case "ThrottlingException", "ServiceQuotaExceededException", "LimitExceededException":
			return 6
		}
	}
	var response interface{ HTTPStatusCode() int }
	if errors.As(err, &response) {
		switch response.HTTPStatusCode() {
		case http.StatusUnauthorized, http.StatusForbidden:
			return 5
		case http.StatusTooManyRequests:
			return 6
		}
	}
	return 1
}

func main() {
	os.Exit(exitCode(run()))
}
