package main

import (
	"bytes"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/bedrockruntime"
	br "github.com/aws/aws-sdk-go-v2/service/bedrockruntime/types"
	tr "github.com/aws/aws-sdk-go-v2/service/transcribestreaming/types"
)

func TestAudio(t *testing.T) {
	for _, size := range []int{0, 3200, 6412} {
		var sizes []int
		err := sendAudio(bytes.NewReader(make([]byte, size)), func(p []byte) error { sizes = append(sizes, len(p)); return nil })
		if err != nil || len(sizes) != (size+3199)/3200+1 || sizes[len(sizes)-1] != 0 {
			t.Fatal(sizes, err)
		}
	}
}

func TestTranscriptionLanguage(t *testing.T) {
	for _, speakers := range []bool{false, true} {
		for _, language := range []string{"auto", "zh-CN", "en-US"} {
			in := transcriptionInput(language, speakers)
			if in.MediaEncoding != tr.MediaEncodingPcm || aws.ToInt32(in.MediaSampleRateHertz) != 16000 ||
				in.ShowSpeakerLabel != speakers || in.IdentifyLanguage {
				t.Fatalf("unexpected stream settings for %q", language)
			}
			if language == "auto" {
				if !in.IdentifyMultipleLanguages || aws.ToString(in.LanguageOptions) != "en-US,zh-CN" || in.LanguageCode != "" {
					t.Fatal("automatic mode must allow language changes within the same stream")
				}
			} else if in.IdentifyMultipleLanguages || in.LanguageOptions != nil || string(in.LanguageCode) != language {
				t.Fatalf("fixed language %q must disable automatic identification", language)
			}
		}
	}
}

func TestTranscript(t *testing.T) {
	r := tr.Result{StartTime: 1, EndTime: 2, IsPartial: true, Alternatives: []tr.Alternative{{Transcript: aws.String("hello"), Items: []tr.Item{{Speaker: aws.String("0")}}}}}
	c := captions(r)[0]
	if c.Final || c.Speaker != "0" || c.Text != "hello" {
		t.Fatal(c)
	}
	r.IsPartial = false
	if final := captions(r)[0]; !final.Final {
		t.Fatal(final)
	}
}

func TestSpeakerTurns(t *testing.T) {
	word := func(value, speaker string, at float64) tr.Item {
		return tr.Item{Type: tr.ItemTypePronunciation, Content: aws.String(value), Speaker: aws.String(speaker), StartTime: at, EndTime: at + .25}
	}
	text := "Hello there! 你好，世界。 Hello?"
	items := []tr.Item{
		word("Hello", "0", 1), word("there", "0", 1.5),
		{Type: tr.ItemTypePunctuation, Content: aws.String("!")},
		word("你好", "1", 2), word("世界", "1", 2.5), word("Hello", "0", 3),
	}
	r := tr.Result{StartTime: 1, EndTime: 3.25, Alternatives: []tr.Alternative{{Transcript: &text, Items: items}}}
	want := []Caption{
		{Start: 1, End: 1.75, Text: "Hello there!", Speaker: "0", Final: true},
		{Start: 2, End: 2.75, Text: "你好，世界。", Speaker: "1", Final: true},
		{Start: 3, End: 3.25, Text: "Hello?", Speaker: "0", Final: true},
	}
	got := captions(r)
	if len(got) != len(want) {
		t.Fatal(got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatal(got[i])
		}
	}
	r.IsPartial = true
	if preview := captions(r); len(preview) != 1 || preview[0].Speaker != "" || preview[0].Final || preview[0].Text != text {
		t.Fatal(preview)
	}
	r.IsPartial = false
	items[3].Content = aws.String("different")
	if raw := captions(r); len(raw) != 1 || raw[0].Text != text || raw[0].Speaker != "" || !raw[0].Final {
		t.Fatal(raw)
	}
}

func TestBedrockCompletion(t *testing.T) {
	output := &bedrockruntime.ConverseOutput{
		Output: &br.ConverseOutputMemberMessage{Value: br.Message{Content: []br.ContentBlock{
			&br.ContentBlockMemberText{Value: " 会议"},
			&br.ContentBlockMemberText{Value: "纪要\n"},
		}}},
	}
	for _, test := range []struct {
		stop br.StopReason
		want string
		err  error
	}{
		{br.StopReasonEndTurn, "会议纪要", nil},
		{br.StopReasonStopSequence, "会议纪要", nil},
		{br.StopReasonMaxTokens, "", errTruncated},
		{br.StopReasonModelContextWindowExceeded, "", errTruncated},
		{br.StopReasonContentFiltered, "", errNoAnswer},
		{br.StopReasonGuardrailIntervened, "", errNoAnswer},
		{br.StopReasonToolUse, "", errNoAnswer},
	} {
		output.StopReason = test.stop
		text, err := bedrockText(output)
		if text != test.want || err != test.err {
			t.Errorf("stop %s: %q, %v", test.stop, text, err)
		}
	}
	output.StopReason = br.StopReasonEndTurn
	output.Output = &br.ConverseOutputMemberMessage{Value: br.Message{Content: []br.ContentBlock{
		&br.ContentBlockMemberText{Value: "  \n"},
	}}}
	if _, err := bedrockText(output); err != errNoAnswer {
		t.Fatal("expected no answer for whitespace")
	}
}
