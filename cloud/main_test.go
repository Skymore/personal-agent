package main

import (
	"bytes"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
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

func TestTranscript(t *testing.T) {
	r := tr.Result{StartTime: 1, EndTime: 2, IsPartial: true, Alternatives: []tr.Alternative{{Transcript: aws.String("hello"), Items: []tr.Item{{Speaker: aws.String("0")}}}}}
	c, ok := caption(r)
	if !ok || c.Final || c.Speaker != "0" || c.Text != "hello" {
		t.Fatal(c)
	}
	r.IsPartial = false
	if final, _ := caption(r); !final.Final {
		t.Fatal(final)
	}
}
