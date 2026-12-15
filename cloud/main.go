// Command agent-cloud connects to AWS only when explicitly started by the app.
// PCM and meeting text use private pipes, never command-line arguments.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/bedrockruntime"
	br "github.com/aws/aws-sdk-go-v2/service/bedrockruntime/types"
	"github.com/aws/aws-sdk-go-v2/service/transcribestreaming"
	tr "github.com/aws/aws-sdk-go-v2/service/transcribestreaming/types"
)

type Caption struct {
	Start   float64 `json:"start"`
	End     float64 `json:"end"`
	Text    string  `json:"text"`
	Speaker string  `json:"speaker,omitempty"`
	Final   bool    `json:"final"`
}

func caption(r tr.Result) (Caption, bool) {
	if len(r.Alternatives) == 0 {
		return Caption{}, false
	}
	a := r.Alternatives[0]
	c := Caption{Start: r.StartTime, End: r.EndTime, Text: aws.ToString(a.Transcript), Final: !r.IsPartial}
	for _, item := range a.Items {
		if item.Speaker != nil {
			c.Speaker = aws.ToString(item.Speaker)
			break
		}
	}
	return c, c.Text != ""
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

func transcribe(ctx context.Context, cfg aws.Config, language string, speakers bool) error {
	in := &transcribestreaming.StartStreamTranscriptionInput{
		MediaEncoding: tr.MediaEncodingPcm, MediaSampleRateHertz: aws.Int32(16000),
		ShowSpeakerLabel: speakers,
	}
	if language == "auto" {
		in.IdentifyLanguage = true
		in.LanguageOptions = aws.String("en-US,zh-CN")
	} else {
		in.LanguageCode = tr.LanguageCode(language)
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	out, err := transcribestreaming.NewFromConfig(cfg).StartStreamTranscription(ctx, in)
	if err != nil {
		return err
	}
	stream := out.GetStream()
	defer stream.Close()
	go func() {
		err := sendAudio(os.Stdin, func(data []byte) error {
			return stream.Send(ctx, &tr.AudioStreamMemberAudioEvent{Value: tr.AudioEvent{AudioChunk: data}})
		})
		if err != nil {
			cancel()
			return
		}
		time.AfterFunc(15*time.Second, cancel)
	}()
	enc := json.NewEncoder(os.Stdout)
	for event := range stream.Events() {
		result, ok := event.(*tr.TranscriptResultStreamMemberTranscriptEvent)
		if !ok || result.Value.Transcript == nil {
			continue
		}
		for _, r := range result.Value.Transcript.Results {
			if c, ok := caption(r); ok {
				if err := enc.Encode(c); err != nil {
					return err
				}
			}
		}
	}
	if err := stream.Err(); err != nil {
		return err
	}
	return ctx.Err()
}

func converse(ctx context.Context, cfg aws.Config, model string) error {
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	text, err := io.ReadAll(os.Stdin)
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
	msg, ok := output.Output.(*br.ConverseOutputMemberMessage)
	if !ok {
		return errors.New("no message")
	}
	var response strings.Builder
	for _, block := range msg.Value.Content {
		if content, ok := block.(*br.ContentBlockMemberText); ok {
			response.WriteString(content.Value)
		}
	}
	if response.Len() == 0 {
		return errors.New("empty model response")
	}
	_, err = io.WriteString(os.Stdout, response.String())
	return err
}

func run() error {
	region := flag.String("region", "", "AWS region")
	profile := flag.String("profile", "", "shared AWS profile")
	model := flag.String("model", "", "Bedrock model ID")
	language := flag.String("language", "auto", "Transcribe language")
	speakers := flag.Bool("speakers", false, "partition speakers")
	flag.Parse()
	ctx := context.Background()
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
		return transcribe(ctx, cfg, *language, *speakers)
	case "converse":
		return converse(ctx, cfg, *model)
	}
	return errors.New("expected transcribe or converse")
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
