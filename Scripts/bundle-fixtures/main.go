// Command bundle-fixtures runs the Go bundle package on a fixed set of
// bundles and writes the results as fixtures for the Swift tests. It also
// reads the bundle that the Swift package wrote, so that each side reads
// the other's output.
//
//	cd Scripts/bundle-fixtures && go run .
package main

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/vloothuis/textanchor"
	"github.com/vloothuis/textanchor/bundle"
)

const out = "../../Tests/TextAnchorBundleTests/Fixtures"

const doc = "# Title\n\nThe library supports every platform that Go targets.\n\n## Risks — naïve 🙂\n\nAnchors may drift.\n"

const manifest = `{"format":"textanchor-review","version":1}`

func main() {
	writeGoBundle()
	writeInfoZip()
	writeJSONCases()
	writeRelocations()
	readSwiftBundle()
}

func check(err error) {
	if err != nil {
		panic(err)
	}
}

// comment is what the Go package read, for the Swift tests to compare.
type comment struct {
	ID             string `json:"id"`
	Parent         string `json:"parent"`
	Author         string `json:"author"`
	Created        string `json:"created"`
	Updated        string `json:"updated"`
	Body           string `json:"body"`
	Resolved       bool   `json:"resolved"`
	Deleted        bool   `json:"deleted"`
	Quote          string `json:"quote"`
	Prefix         string `json:"prefix"`
	Suffix         string `json:"suffix"`
	Sentence       string `json:"containing_sentence"`
	Heading        string `json:"heading_context"`
	ParagraphIndex int    `json:"paragraph_index"`
	HasAnchor      bool   `json:"has_anchor"`
}

func summary(b *bundle.Bundle) []comment {
	out := []comment{}
	for _, c := range b.Comments {
		s := comment{ID: c.ID, Parent: c.Parent, Author: c.Author, Created: c.Created.UTC().Format(time.RFC3339Nano),
			Body: c.Body, Resolved: c.Resolved, Deleted: c.Deleted, ParagraphIndex: -1}
		if !c.Updated.IsZero() {
			s.Updated = c.Updated.UTC().Format(time.RFC3339Nano)
		}
		if a := c.Anchor; a != nil {
			s.HasAnchor = true
			s.Quote, s.Prefix, s.Suffix, s.Sentence, s.Heading, s.ParagraphIndex = a.Quote, a.Prefix, a.Suffix, a.ContainingSentence, a.HeadingContext, a.ParagraphIndex
		}
		out = append(out, s)
	}
	return out
}

func writeJSON(name string, v any) {
	data, err := json.MarshalIndent(v, "", "  ")
	check(err)
	check(os.WriteFile(filepath.Join(out, name), append(data, '\n'), 0o644))
}

// writeGoBundle writes a bundle with every kind of comment, unknown fields
// and an unknown entry. Go's zip writer uses data descriptors.
func writeGoBundle() {
	data := zipOf(
		bundle.ManifestName, `{"format":"textanchor-review","version":1,"generator":"editor 3"}`,
		bundle.DocumentName, doc,
		bundle.CommentsName, `{"comments":[],"theme":{"dark":true,"size":1.50}}`,
		"attachments/a.png", "PNGDATA",
	)
	b, err := bundle.Read(bytes.NewReader(data), int64(len(data)))
	check(err)
	add := func(quote, body string) *bundle.Comment {
		i := strings.Index(b.Document, quote)
		c, err := b.AddComment(i, i+len(quote), "Ada", body)
		check(err)
		return c
	}
	first := add("The library", "First paragraph, <b>tags</b> & \"quotes\"\nnew line")
	_, err = b.AddReply(first, "Grace 🙂", "Yes.")
	check(err)
	resolved := add("naïve 🙂", "Unicode")
	resolved.SetResolved(true)
	gone := add("drift", "deleted")
	b.Delete(gone)
	// Fixed ids and times, so that the fixture does not change on each run.
	t := time.Date(2026, 11, 27, 14, 2, 11, 500_000_000, time.UTC)
	for i, c := range b.Comments {
		c.ID = fmt.Sprintf("go%014d", i)
		c.Created = t
		if !c.Updated.IsZero() {
			c.Updated = t.Add(time.Hour)
		}
	}
	b.Comments[1].Parent = b.Comments[0].ID
	var buf bytes.Buffer
	check(b.Write(&buf))
	check(os.WriteFile(filepath.Join(out, "go.mdreview"), buf.Bytes(), 0o644))
	got, err := bundle.Read(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	check(err)
	writeJSON("go.json", map[string]any{"document": got.Document, "comments": summary(got)})
}

// writeInfoZip writes a bundle with Info-ZIP's zip in ZIP64 mode.
func writeInfoZip() {
	dir, err := os.MkdirTemp("", "bundle")
	check(err)
	defer os.RemoveAll(dir)
	files := map[string]string{
		bundle.ManifestName: manifest,
		bundle.DocumentName: doc,
		bundle.CommentsName: `{"comments":[{"id":"z1","author":"Zip","created":"2026-11-27T14:02:11.123Z","body":"From zip","anchor":{"quote":"Title","paragraph_index":0}}]}`,
	}
	for name, content := range files {
		check(os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644))
	}
	target := filepath.Join(dir, "z.mdreview")
	cmd := exec.Command("zip", "-q", "-X", "-fz", target, bundle.ManifestName, bundle.DocumentName, bundle.CommentsName)
	cmd.Dir = dir
	check(cmd.Run())
	data, err := os.ReadFile(target)
	check(err)
	b, err := bundle.Read(bytes.NewReader(data), int64(len(data)))
	check(err)
	check(os.WriteFile(filepath.Join(out, "zip64.mdreview"), data, 0o644))
	writeJSON("zip64.json", map[string]any{"document": b.Document, "comments": summary(b)})
}

func zipOf(entries ...string) []byte {
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for i := 0; i < len(entries); i += 2 {
		w, err := zw.Create(entries[i])
		check(err)
		_, err = w.Write([]byte(entries[i+1]))
		check(err)
	}
	check(zw.Close())
	return buf.Bytes()
}

type jsonCase struct {
	Name     string    `json:"name"`
	Manifest string    `json:"manifest"`
	Comments string    `json:"comments"`
	Entries  []string  `json:"entries,omitempty"`
	Error    string    `json:"error"`
	Result   []comment `json:"result"`
}

// writeJSONCases records how Go reads JSON that parsers disagree on.
func writeJSONCases() {
	base := `"author":"x","created":"2026-01-01T00:00:00Z","body":"b"`
	one := func(fields string) string { return `{"comments":[{"id":"a",` + fields + `}]}` }
	cases := []jsonCase{
		{Name: "duplicate keys", Comments: one(base + `,"body":"second","anchor":{"quote":"q"},"anchor":{"quote":"r"}`)},
		{Name: "lone high surrogate", Comments: one(base + `,"anchor":{"quote":"a\ud800b"}`)},
		{Name: "lone low surrogate", Comments: one(base + `,"anchor":{"quote":"a\udc00b"}`)},
		{Name: "surrogate pair", Comments: one(base + `,"anchor":{"quote":"🙂"}`)},
		{Name: "high surrogate then escape", Comments: one(base + `,"anchor":{"quote":"\ud800A"}`)},
		{Name: "invalid utf8 in string", Comments: one(base + ",\"anchor\":{\"quote\":\"a\xffb\"}")},
		{Name: "escapes", Comments: one(base + `,"anchor":{"quote":"\"\\\/\b\f\n\r\té"}`)},
		{Name: "control character", Comments: one(base + ",\"anchor\":{\"quote\":\"a\tb\"}")},
		{Name: "version 1.0", Manifest: `{"format":"textanchor-review","version":1.0}`, Comments: `{"comments":[]}`},
		{Name: "version 1e0", Manifest: `{"format":"textanchor-review","version":1e0}`, Comments: `{"comments":[]}`},
		{Name: "version string", Manifest: `{"format":"textanchor-review","version":"1"}`, Comments: `{"comments":[]}`},
		{Name: "version 0", Manifest: `{"format":"textanchor-review","version":0}`, Comments: `{"comments":[]}`},
		{Name: "duplicate version", Manifest: `{"format":"textanchor-review","version":2,"version":1}`, Comments: `{"comments":[]}`},
		{Name: "paragraph index 1.0", Comments: one(base + `,"anchor":{"quote":"q","paragraph_index":1.0}`)},
		{Name: "paragraph index negative", Comments: one(base + `,"anchor":{"quote":"q","paragraph_index":-7}`)},
		{Name: "paragraph index null", Comments: one(base + `,"anchor":{"quote":"q","paragraph_index":null}`)},
		{Name: "fractional seconds", Comments: one(`"author":"x","created":"2026-01-01T00:00:00.123456789Z","updated":"2026-01-01T01:00:00.5+02:00","body":"b","anchor":{"quote":"q"}`)},
		{Name: "many fractional digits", Comments: one(`"author":"x","created":"2026-01-01T00:00:00.1234567891Z","body":"b","anchor":{"quote":"q"}`)},
		{Name: "no time zone", Comments: one(`"author":"x","created":"2026-01-01T00:00:00","body":"b","anchor":{"quote":"q"}`)},
		{Name: "lower case t", Comments: one(`"author":"x","created":"2026-01-01t00:00:00Z","body":"b","anchor":{"quote":"q"}`)},
		{Name: "zero time", Comments: one(`"author":"x","created":"0001-01-01T00:00:00Z","body":"b","anchor":{"quote":"q"}`)},
		{Name: "null fields", Comments: one(base + `,"parent":null,"resolved":null,"anchor":{"quote":"q","prefix":null}`)},
		{Name: "wrong type", Comments: one(`"author":5,"created":"2026-01-01T00:00:00Z","body":"b","anchor":{"quote":"q"}`)},
		{Name: "null comments", Comments: `{"comments":null}`},
		{Name: "null comment", Comments: `{"comments":[null]}`},
		{Name: "trailing data", Comments: `{"comments":[]} x`},
		{Name: "byte order mark", Comments: "\ufeff{\"comments\":[]}"},
		{Name: "comments not array", Comments: `{"comments":{}}`},
		{Name: "top level null", Comments: `null`},
		{Name: "deep nesting", Comments: `{"comments":[],"x":` + strings.Repeat("[", 1500) + strings.Repeat("]", 1500) + `}`},
		{Name: "nesting at the limit", Comments: `{"comments":[],"x":` + strings.Repeat(`{"a":`, 9999) + "0" + strings.Repeat("}", 9999) + `}`},
		{Name: "nesting over the limit", Comments: `{"comments":[],"x":` + strings.Repeat("[", 10000) + strings.Repeat("]", 10000) + `}`},
		{Name: "nesting inside a comment", Comments: one(base + `,"anchor":{"quote":"q","x":` + strings.Repeat("[", 9996) + strings.Repeat("]", 9996) + `}`)},
		{Name: "nesting over the limit inside a comment", Comments: one(base + `,"anchor":{"quote":"q","x":` + strings.Repeat("[", 9997) + strings.Repeat("]", 9997) + `}`)},
		{Name: "unknown fields of every kind", Comments: `{"x":[1,{"y":"\u00e9"},null,true],"comments":[{"id":"a",` + base + `,"z":{"a":[[]]},"anchor":{"quote":"q","w":"\ud800"}}]}`},
		{Name: "broken unknown field", Comments: `{"x":[1,},"comments":[]}`},
		{Name: "bad escape in unknown field", Comments: `{"x":"\q","comments":[]}`},
		{Name: "invalid utf8 sequence", Comments: one(base + ",\"anchor\":{\"quote\":\"x\xe2\x82y\xf0\x9f\x99z\xed\xa0\x80w\"}")},
		{Name: "kelvin sign parent", Comments: `{"comments":[{"id":"abcK",` + base + `,"anchor":{"quote":"q"}},{"id":"r","parent":"abc\u212a",` + base + `}]}`},
		{Name: "year before 0", Comments: one(`"author":"x","created":"0000-01-01T00:00:00+00:01","body":"b","anchor":{"quote":"q"}`)},
		{Name: "year after 9999", Comments: one(`"author":"x","created":"9999-12-31T23:59:59-00:01","body":"b","anchor":{"quote":"q"}`)},
		{Name: "upper case body", Comments: one(base + `,"Body":"other","anchor":{"quote":"q"}`)},
		{Name: "long s in anchor key", Comments: one(base + `,"anchor":{"quote":"q","\u017fuffix":"x"}`)},
		{Name: "dotless i in key", Comments: one(base + `,"\u0131d":"b","anchor":{"quote":"q"}`)},
		{Name: "dotted capital i in anchor key", Comments: one(base + `,"anchor":{"quote":"q","paragraph_\u0130ndex":2}`)},
		{Name: "kelvin sign in key", Comments: `{"\u212aomments":[],"comments":[]}`},
		{Name: "upper case comments", Comments: `{"comments":[],"Comments":[]}`},
		{Name: "upper case format", Manifest: `{"format":"textanchor-review","version":1,"FORMAT":"textanchor-review"}`, Comments: `{"comments":[]}`},
		{Name: "slash and combining mark", Comments: `{"comments":[]}`, Entries: []string{"a/\u0301/../manifest.json", "x"}},
		{Name: "names in two normal forms", Comments: `{"comments":[]}`, Entries: []string{"\u00e9.png", "x", "e\u0301.png", "y"}},
		{Name: "dot dot name", Comments: `{"comments":[]}`, Entries: []string{"a/../manifest.json", "x"}},
		{Name: "upper case name", Comments: `{"comments":[]}`, Entries: []string{"Document.MD", "x"}},
		{Name: "invalid utf8 names", Comments: `{"comments":[]}`, Entries: []string{"a\xe2\x82", "x", "a\xe2", "y"}},
	}
	for i := range cases {
		c := &cases[i]
		m := c.Manifest
		if m == "" {
			m = manifest
		}
		data := zipOf(append([]string{bundle.ManifestName, m, bundle.DocumentName, doc, bundle.CommentsName, c.Comments}, c.Entries...)...)
		b, err := bundle.Read(bytes.NewReader(data), int64(len(data)))
		if err != nil {
			c.Error = err.Error()
			continue
		}
		c.Result = summary(b)
	}
	writeJSON("json-cases.json", cases)
}

type relocation struct {
	Name     string   `json:"name"`
	Document string   `json:"document"`
	Quotes   []string `json:"quotes"`
	Edited   string   `json:"edited"`
	// For each quote: whether it was re-anchored, and the anchor after.
	Reanchored []bool    `json:"reanchored"`
	Orphaned   []bool    `json:"orphaned"`
	After      []comment `json:"after"`
}

// writeRelocations records which anchors Go rewrites after an edit.
func writeRelocations() {
	cases := []relocation{
		{Name: "context and rewording", Document: doc, Quotes: []string{"supports every platform", "Anchors may drift.", "## Risks"},
			Edited: strings.NewReplacer("The library supports", "Today the library supports", "Anchors may drift.", "Anchors might drift a bit.", "## Risks", "## Dangers").Replace(doc)},
		{Name: "small change", Document: "# A\n\nThe quick brown fox jumps over the lazy dog every single morning.\n",
			Quotes: []string{"The quick brown fox jumps over the lazy dog every single morning."},
			Edited: "# A\n\nThe quick brown fox jumps over the lazy dog every single mornings.\n"},
		{Name: "moved paragraph", Document: "# A\n\nFirst part here.\n\nSecond part there.\n",
			Quotes: []string{"Second part"},
			Edited: "# A\n\nSecond part there.\n\nFirst part here.\n"},
		{Name: "unicode", Document: "# Ünïcode\n\nÉmoji 🙂 here, and naïve text.\n",
			Quotes: []string{"🙂 here"},
			Edited: "# Ünïcode\n\nNew line.\n\nÉmoji 🙂 here, and naïve text.\n"},
	}
	for i := range cases {
		c := &cases[i]
		b := bundle.New(c.Document)
		for _, q := range c.Quotes {
			j := strings.Index(b.Document, q)
			_, err := b.AddComment(j, j+len(q), "Ada", q)
			check(err)
		}
		for _, r := range b.SetDocument(c.Edited) {
			c.Reanchored = append(c.Reanchored, r.Reanchored)
			c.Orphaned = append(c.Orphaned, r.Result.Orphaned)
		}
		c.After = summary(b)
	}
	writeJSON("relocations.json", cases)
}

// readSwiftBundle reads the bundle that the Swift tests wrote, and checks
// that Go sees what Swift wrote.
func readSwiftBundle() {
	path := filepath.Join(out, "swift.mdreview")
	b, err := bundle.Open(path)
	if os.IsNotExist(err) {
		fmt.Println("no swift.mdreview yet; run the Swift tests with WRITE_FIXTURES=1")
		return
	}
	check(err)
	want, err := os.ReadFile(filepath.Join(out, "swift.json"))
	check(err)
	got, err := json.MarshalIndent(map[string]any{"document": b.Document, "comments": summary(b)}, "", "  ")
	check(err)
	var a, c any
	check(json.Unmarshal(want, &a))
	check(json.Unmarshal(got, &c))
	wa, _ := json.Marshal(a)
	wc, _ := json.Marshal(c)
	if !bytes.Equal(wa, wc) {
		fmt.Printf("Go reads swift.mdreview differently:\nwant %s\ngot  %s\n", wa, wc)
		os.Exit(1)
	}
	// Each anchor the Swift package made resolves in Go to its quote.
	for _, cm := range b.Threads() {
		r := textanchor.Resolve(b.Document, *cm.Anchor, nil)
		if r.Orphaned || b.Document[r.Range.Start:r.Range.End] != cm.Anchor.Quote {
			fmt.Printf("Go cannot resolve Swift anchor %q: %+v\n", cm.Anchor.Quote, r)
			os.Exit(1)
		}
	}
	fmt.Println("Go reads swift.mdreview as Swift wrote it")
}
