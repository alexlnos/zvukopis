//go:build ignore

// Generate only synthetic compatibility fixtures. No user library is read.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"os"
)

// Run from core/: go run fixtures/generate.go [-check].
// Keep the field order stable for review and cross-platform tests.
const sample = `{
 "projects":[{"id":"10000000-0000-4000-8000-000000000001","name":"Демо","color":2}],
 "recordings":[{
  "id":"10000000-0000-4000-8000-000000000002","title":"Планёрка","created":794080851.25,"fileCreated":794080800.0,
  "source":"file:///synthetic/meeting.mp4","projectID":"10000000-0000-4000-8000-000000000001",
  "model":"gigaam-v4-e2e-rnnt","language":"","diarize":true,"wantsMinutes":false,"speakerCount":2,"status":"Готово","capture":"Экран",
  "transcript":{"phrases":[
   {"id":"10000000-0000-4000-8000-000000000003","start":0.12,"end":2.54,"speaker":0,"text":"Когда покажем макеты?","wordStarts":[0.2,0.72,1.2]},
   {"id":"10000000-0000-4000-8000-000000000004","start":3.0,"end":5.0,"speaker":1,"manualSpeaker":true,"text":"В пятницу."}
  ],"names":["Марина","Алексей"]},
  "minutesStale":false,"originalMoved":false
 }],
 "selectedModel":"gigaam-v4-e2e-rnnt","provider":"Codex CLI","initialized":true
}`

func main() {
	check := flag.Bool("check", false, "verify the fixture without modifying it")
	flag.Parse()
	const path = "fixtures/library-v1.json"
	var out bytes.Buffer
	if err := json.Indent(&out, []byte(sample), "", "  "); err != nil {
		panic(err)
	}
	out.WriteByte('\n')
	if *check {
		onDisk, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(onDisk, out.Bytes()) {
			fmt.Fprintln(os.Stderr, "library-v1.json is missing or out of date")
			os.Exit(1)
		}
		return
	}
	if err := os.WriteFile(path, out.Bytes(), 0o600); err != nil {
		panic(err)
	}
}
